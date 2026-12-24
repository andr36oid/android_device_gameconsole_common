package main

import (
	"bytes"
	"encoding/xml"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"unicode"
)

const (
	collectionCardPrefix = "card:"
	collectionESPrefix   = "es:"
)

func collectionMountPrefix(s string) bool {
	if s == "/roms" {
		return true
	}
	n, ok := strings.CutPrefix(s, "/roms")
	i, err := strconv.Atoi(n)
	return ok && err == nil && i >= 2 && strconv.Itoa(i) == n
}

// Keep the card as collection owner even if the guest sees only a
// subdirectory. Save the relative prefix alongside each guest mapping.
func collectionRootFolder(path string) (string, string) {
	if mountUnder(path, "/data/media/0") {
		return "/data/media/0", strings.TrimPrefix(strings.TrimPrefix(path, "/data/media/0"), "/")
	}
	for _, base := range []string{"/mnt/media_rw/", "/mnt/andr36oid-direct/"} {
		if rest, ok := strings.CutPrefix(path, base); ok {
			id, rel, _ := strings.Cut(rest, "/")
			return base + id, rel
		}
	}
	return path, ""
}
func collectionCardID(path string) string {
	path, _ = collectionRootFolder(path)
	switch {
	case path == "/data/media/0":
		return collectionCardPrefix + "internal"
	case strings.HasPrefix(path, "/mnt/media_rw/"), strings.HasPrefix(path, "/mnt/andr36oid-direct/"):
		return collectionCardPrefix + "volume/" + filepath.Base(path)
	default:
		return collectionCardPrefix + path
	}
}

func collectionSplitGame(key string) (string, string) {
	card, rel, _ := strings.Cut(key, "\t")
	return card, rel
}

// ES variants can use literal Linux paths or ROM-root tokens. Keep the card
// identity separate from /romsN, which the broker can assign differently.
func collectionGuestPath(path string) (prefix, rel string) {
	path = strings.ReplaceAll(path, `\`, "/")
	path = strings.TrimPrefix(path, "./")
	first, rest, ok := strings.Cut(path, "/")
	if ok && len(first) >= 2 && strings.HasPrefix(first, "%") && strings.HasSuffix(first, "%") {
		token := strings.ToUpper(first[1 : len(first)-1])
		number, ok := strings.CutPrefix(token, "ROMPATH")
		if !ok {
			number, ok = strings.CutPrefix(token, "ROM_PATH")
		}
		if ok {
			root := "/roms" + number
			if number == "1" {
				root = "/roms"
			}
			if number == "" {
				component, tail, _ := strings.Cut(strings.TrimPrefix(rest, "/"), "/")
				if collectionMountPrefix("/" + component) {
					return "/" + component, tail
				}
			}
			if collectionMountPrefix(root) {
				return root, strings.TrimPrefix(rest, "/")
			}
		}
	}
	absolute := "/" + strings.TrimPrefix(path, "/")
	root, rest, _ := strings.Cut(absolute[1:], "/")
	if collectionMountPrefix("/" + root) {
		return "/" + root, rest
	}
	return "", ""
}

var collectionComment = regexp.MustCompile(`(?s)<!--.*?-->`)

type collectionSystem struct {
	Root       string
	Extensions map[string]bool
}

func collectionSystems(home *os.File, view string) ([]collectionSystem, error) {
	raw, err := collectionRead(collectionAt(home, "es_systems.cfg"), listMax)
	if err == nil && raw == nil {
		raw, err = collectionRead(filepath.Join(view, "etc/emulationstation/es_systems.cfg"), listMax)
	}
	if err != nil || raw == nil {
		return nil, err
	}
	var doc node
	// EmulationStation itself also takes "--" in a comment and a bare &
	d := xml.NewDecoder(bytes.NewReader(collectionComment.ReplaceAll(raw, nil)))
	d.Strict = false
	if err = d.Decode(&doc); err != nil {
		return nil, err
	}
	if doc.XMLName.Local != "systemList" {
		return nil, fmt.Errorf("invalid ES systems root %q", doc.XMLName.Local)
	}
	systems := make([]collectionSystem, 0)
	split := func(value string) []string {
		return strings.FieldsFunc(value, func(r rune) bool { return r == ',' || unicode.IsSpace(r) })
	}
	for _, system := range doc.Children {
		path := contentChild(&system, "path")
		if path == nil {
			continue
		}
		if platform := contentChild(&system, "platform"); platform != nil {
			ignored := false
			for _, p := range split(platform.Text) {
				ignored = ignored || p == "ignore"
			}
			if ignored {
				continue
			}
		}
		prefix, rel := collectionGuestPath(strings.TrimRight(strings.TrimSpace(path.Text), "/"))
		if prefix == "" || rel != "" && !contentSafe(rel) {
			continue
		}
		root := prefix
		if rel != "" {
			root += "/" + rel
		}
		spec := collectionSystem{Root: root}
		if extensions := contentChild(&system, "extension"); extensions != nil {
			spec.Extensions = map[string]bool{}
			for _, ext := range split(extensions.Text) {
				spec.Extensions[strings.ToLower(ext)] = true
			}
		}
		systems = append(systems, spec)
	}
	return systems, nil
}

type collectionDisk struct {
	path  string
	files map[string]bool
}

type collectionStorage struct {
	disks   map[string]*collectionDisk
	mapping map[string]string
	primary string
}

func (s *settler) collectionStorage() collectionStorage {
	store := collectionStorage{disks: map[string]*collectionDisk{}, mapping: map[string]string{}}
	mounted := map[string]bool{}
	var external []string
	if s.mounts == "/proc/mounts" {
		raw, _ := os.ReadFile(s.mounts)
		for _, line := range strings.Split(string(raw), "\n") {
			fields := strings.Fields(line)
			if len(fields) < 3 {
				continue
			}
			path := fields[1]
			if strings.HasPrefix(path, "/mnt/media_rw/") {
				mounted[path] = true
				external = append(external, path)
				if s.easyROMs != "" && fields[0] == "/dev/block/vold/"+s.easyROMs {
					store.primary = collectionCardID(path)
				}
			} else if strings.HasPrefix(path, "/mnt/andr36oid-direct/") {
				mounted[path] = true
			}
		}
	}
	add := func(path string) string {
		id := collectionCardID(path)
		if !filepath.IsAbs(path) || strings.ContainsAny(path, "\t\r\n") {
			return ""
		}
		if s.mounts == "/proc/mounts" && strings.HasPrefix(id, collectionCardPrefix+"volume/") && !mounted[path] {
			return id
		}
		if _, ok := store.disks[id]; !ok {
			if st, err := os.Lstat(path); err == nil && st.IsDir() {
				store.disks[id] = &collectionDisk{path: path, files: map[string]bool{}}
			}
		}
		return id
	}
	for prefix, path := range s.roms {
		root, _, _ := strings.Cut(strings.TrimPrefix(prefix, "/"), "/")
		if collectionMountPrefix("/" + root) {
			disk, folder := collectionRootFolder(path)
			store.mapping[prefix] = add(disk)
			if folder != "" {
				store.mapping["@"+prefix] = folder
			}
		}
	}
	for _, path := range external {
		add(path)
	}
	if s.mounts == "/proc/mounts" {
		internal := add("/data/media/0")
		if store.primary == "" && s.easyROMs == "" {
			store.primary = internal
		}
	}
	if _, ok := store.disks[store.mapping["/roms"]]; ok {
		store.primary = store.mapping["/roms"]
	}
	if store.mapping["/roms"] == "" && store.primary != "" {
		store.mapping["/roms"] = store.primary
		// A missing session record cannot identify SD2. Never guess based
		// on the enumeration order of USB/public mounts.
	}
	if store.disks[store.primary] == nil {
		store.primary = ""
	}
	return store
}

func (p *collectionPeer) guestGame(key string, store collectionStorage) string {
	card, rel := collectionSplitGame(key)
	disk := store.disks[card]
	if p.isCard || disk == nil {
		return ""
	}
	for _, system := range p.systems {
		prefix, _, _ := strings.Cut(strings.TrimPrefix(system.Root, "/"), "/")
		prefix = "/" + prefix
		game := p.projectCardPath(card, rel, system.Root)
		if !strings.HasPrefix(game, system.Root+"/") || system.Extensions != nil && !system.Extensions[strings.ToLower(filepath.Ext(rel))] {
			continue
		}
		if _, checked := disk.files[rel]; !checked {
			st, err := os.Stat(filepath.Join(disk.path, rel))
			// a folder with a system's extension is a game too (dArkOS: Doom.pc)
			disk.files[rel] = err == nil && (st.Mode().IsRegular() || st.IsDir() && filepath.Ext(rel) != "")
		}
		if disk.files[rel] && (prefix != "/roms" || p.inCollectionContentView(strings.TrimPrefix(game, "/roms/"))) {
			return game
		}
	}
	return ""
}

func (p *collectionPeer) inCollectionContentView(rel string) bool {
	for folder, view := range privateGamelistViews {
		if suffix, ok := strings.CutPrefix(rel, folder+"/"); ok {
			private := filepath.Join(p.content, view)
			if st, err := os.Stat(private); err == nil && st.IsDir() {
				_, err := os.Lstat(filepath.Join(private, suffix))
				return err == nil
			}
			break
		}
	}
	return true
}

// Translate using the longest guest prefix. '@' entries represent physical
// subdirectories and never name sources themselves.
func collectionTranslate(mapping map[string]string, game string) (string, string) {
	best := ""
	for prefix := range mapping {
		if strings.HasPrefix(prefix, "/") && len(prefix) > len(best) && strings.HasPrefix(game, prefix+"/") {
			best = prefix
		}
	}
	if best == "" {
		return "", ""
	}
	tail := strings.TrimPrefix(game, best+"/")
	if folder := mapping["@"+best]; folder != "" {
		tail = folder + "/" + tail
	}
	return mapping[best], tail
}
func (p *collectionPeer) projectCardPath(card, rel, system string) string {
	best := ""
	for prefix, id := range p.mapping {
		if !strings.HasPrefix(prefix, "/") || id != card {
			continue
		}
		tail := rel
		if folder := p.mapping["@"+prefix]; folder != "" {
			if !strings.HasPrefix(rel, folder+"/") {
				continue
			}
			tail = strings.TrimPrefix(rel, folder+"/")
		}
		candidate := prefix + "/" + tail
		if !strings.HasPrefix(candidate, system+"/") {
			continue
		}
		// A nested override can hide a file in its parent's original source.
		if got, rest := collectionTranslate(p.mapping, candidate); got != card || rest != rel {
			continue
		}
		if best == "" || candidate < best {
			best = candidate
		}
	}
	return best
}
