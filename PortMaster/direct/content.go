package main

import (
	"bufio"
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"encoding/xml"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strings"
	"syscall"
)

// All shipped programs live on the container's Linux filesystem. Only links
// and directory mounts lead to user games; no reconciliation writes to a card.
type contentConfig struct {
	ViewFormat                                 int
	InventoryKey                               string
	Format                                     int
	Content, Card, Control, Family, Generation string
	Commands                                   map[string]string
	Folders                                    map[string]string
}
type contentPort struct {
	Entry, Directory string
	Data             []string
}

var contentPorts = []contentPort{
	{"Bully - Anniversary Edition.sh", "bully", []string{"assets", "savegames", "userdata"}},
	{"Halo - Combat Evolved.sh", "halo", []string{"maps", "save"}},
	{"McpeLauncher.sh", "mcpe_launcher", []string{"Setup Apk", "Import Skins", "versions", "home", ".mesa_cache", "mcpelauncher/mcpelauncher"}},
	{"Super Mario Galaxy.sh", "smg", []string{"gamefiles", "gamedata", "embedded", "saves", "shadercache"}},
}

func contentAtomic(path string, data []byte, mode fs.FileMode) error {
	if st, e := os.Lstat(path); e == nil && st.Mode().IsRegular() {
		if old, e := os.ReadFile(path); e == nil && bytes.Equal(old, data) {
			if st.Mode().Perm() != mode.Perm() {
				return os.Chmod(path, mode)
			}
			return nil
		}
	}
	if e := os.MkdirAll(filepath.Dir(path), 0755); e != nil {
		return e
	}
	f, e := os.CreateTemp(filepath.Dir(path), ".content-")
	if e != nil {
		return e
	}
	defer os.Remove(f.Name())
	if e = f.Chmod(mode); e == nil {
		_, e = f.Write(data)
	}
	if e == nil {
		e = f.Sync()
	}
	ce := f.Close()
	if e == nil {
		e = ce
	}
	if e != nil {
		return e
	}
	return os.Rename(f.Name(), path)
}
func contentSafe(s string) bool {
	return s != "" && s != "." && !filepath.IsAbs(s) && filepath.Clean(s) == s && s != ".." && !strings.HasPrefix(s, "../") && !strings.ContainsAny(s, "\x00\r\n")
}
func contentHash(path string) string {
	f, e := os.Open(path)
	if e != nil {
		return ""
	}
	defer f.Close()
	h := sha256.New()
	if _, e = io.Copy(h, f); e != nil {
		return ""
	}
	return hex.EncodeToString(h.Sum(nil))
}
func contentRead(path string) (contentConfig, error) {
	var c contentConfig
	b, e := os.ReadFile(filepath.Join(path, "mixed.json"))
	if e == nil {
		e = json.Unmarshal(b, &c)
	}
	return c, e
}
func contentSave(c contentConfig) error {
	b, e := json.Marshal(c)
	if e != nil {
		return e
	}
	return contentAtomic(filepath.Join(c.Content, "mixed.json"), b, 0644)
}
func contentFree(path string, bytes int64) error {
	var s syscall.Statfs_t
	if e := syscall.Statfs(path, &s); e != nil {
		return e
	}
	if bytes < 0 || uint64(bytes)+(64<<20) > s.Bavail*uint64(s.Bsize) {
		return errors.New("not enough space for private system content (64 MiB reserve required)")
	}
	return nil
}
func contentCopy(src, dst string) error {
	st, e := os.Lstat(src)
	if e != nil {
		return e
	}
	if st.Mode()&os.ModeSymlink != 0 {
		link, e := os.Readlink(src)
		if e != nil {
			return e
		}
		if e = os.MkdirAll(filepath.Dir(dst), 0755); e != nil {
			return e
		}
		os.Remove(dst)
		return os.Symlink(link, dst)
	}
	if !st.Mode().IsRegular() {
		return nil
	}
	if e = contentFree(filepath.Dir(dst), st.Size()); os.IsNotExist(e) {
		if e = os.MkdirAll(filepath.Dir(dst), 0755); e == nil {
			e = contentFree(filepath.Dir(dst), st.Size())
		}
	}
	if e != nil {
		return e
	}
	f, e := os.Open(src)
	if e != nil {
		return e
	}
	defer f.Close()
	out, e := os.CreateTemp(filepath.Dir(dst), ".copy-")
	if e != nil {
		return e
	}
	defer os.Remove(out.Name())
	if e = out.Chmod(st.Mode().Perm()); e == nil {
		_, e = io.Copy(out, f)
	}
	if e == nil {
		e = out.Sync()
	}
	ce := out.Close()
	if e == nil {
		e = ce
	}
	if e != nil {
		return e
	}
	return os.Rename(out.Name(), dst)
}
func contentSeed(src, dst string) error {
	return filepath.WalkDir(src, func(path string, d fs.DirEntry, e error) error {
		if os.IsNotExist(e) {
			return nil
		}
		if e != nil {
			return e
		}
		rel, _ := filepath.Rel(src, path)
		to := filepath.Join(dst, rel)
		if d.IsDir() {
			return os.MkdirAll(to, 0755)
		}
		if _, e = os.Lstat(to); e == nil {
			return nil
		}
		if e = os.MkdirAll(filepath.Dir(to), 0755); e != nil {
			return e
		}
		if e = os.Link(path, to); e == nil {
			return nil
		}
		return contentCopy(path, to)
	})
}
func contentIndexes(control string) map[string]map[string]bool {
	out := map[string]map[string]bool{}
	files, _ := filepath.Glob(filepath.Join(control, "content-inventories", "*.tsv"))
	for _, file := range files {
		f, e := os.Open(file)
		if e != nil {
			continue
		}
		s := bufio.NewScanner(f)
		for s.Scan() {
			v := strings.Split(s.Text(), "\t")
			if len(v) != 4 || v[0] != "f" {
				continue
			}
			p, e := hex.DecodeString(v[1])
			if e != nil {
				continue
			}
			name := strings.TrimPrefix(string(p), "roms/")
			if !contentSafe(name) {
				continue
			}
			if out[name] == nil {
				out[name] = map[string]bool{}
			}
			out[name][v[3]] = true
		}
		f.Close()
	}
	return out
}
func contentLegacy(c contentConfig) error {
	marker := filepath.Join(c.Content, "legacy-extras-v2.json")
	if _, e := os.Stat(marker); e == nil {
		return nil
	}
	owner, _ := os.ReadFile(filepath.Join(c.Control, "legacy-content-owner"))
	if strings.TrimSpace(string(owner)) != c.Family {
		return nil
	}
	indexes := contentIndexes(c.Control)
	copied := int64(0)
	count := 0
	for _, folder := range []string{"bgmusic", "themes", "tools", "launchimages", "shutdownimages", "backup"} {
		src := filepath.Join(c.Card, folder)
		e := filepath.WalkDir(src, func(path string, d fs.DirEntry, e error) error {
			if os.IsNotExist(e) {
				return nil
			}
			if e != nil {
				return e
			}
			if d.IsDir() {
				return nil
			}
			if d.Type()&os.ModeSymlink != 0 {
				return nil
			}
			st, e := d.Info()
			if e != nil || !st.Mode().IsRegular() {
				return e
			}
			rel, _ := filepath.Rel(c.Card, path)
			hash := contentHash(path)
			if hash == "" {
				return errors.New("cannot read legacy content")
			}
			if indexes[rel][hash] {
				return nil
			}
			dst := filepath.Join(c.Content, "roms", rel)
			if _, e = os.Stat(dst); e == nil {
				current := contentHash(dst)
				if !indexes[rel][current] {
					return nil
				}
			}
			if e = contentCopy(path, dst); e != nil {
				return e
			}
			copied += st.Size()
			count++
			return nil
		})
		if e != nil {
			return e
		}
	}
	b, _ := json.Marshal(map[string]interface{}{"owner": c.Family, "files": count, "bytes": copied, "card_unchanged": true})
	return contentAtomic(marker, b, 0644)
}
func contentPortFor(rel string) (contentPort, bool) {
	for _, p := range contentPorts {
		if rel == p.Entry || rel == p.Directory || strings.HasPrefix(rel, p.Directory+"/") {
			return p, true
		}
	}
	return contentPort{}, false
}
func contentPortData(rel string, p contentPort) bool {
	for _, s := range p.Data {
		prefix := p.Directory + "/" + s
		if rel == prefix || strings.HasPrefix(rel, prefix+"/") {
			return true
		}
	}
	ext := strings.ToLower(filepath.Ext(rel))
	return ext == ".iso" || ext == ".xiso" || ext == ".apk" || ext == ".obb" || ext == ".log" || filepath.Base(rel) == "libBully.so"
}
func contentSnapshot(c contentConfig) (map[string]string, error) {
	out := map[string]string{}
	root := filepath.Join(c.Card, "ports")
	e := filepath.WalkDir(root, func(path string, d fs.DirEntry, e error) error {
		if os.IsNotExist(e) {
			return nil
		}
		if e != nil {
			return e
		}
		rel, _ := filepath.Rel(root, path)
		if rel == "." {
			return nil
		}
		p, ok := contentPortFor(rel)
		if !ok {
			if d.IsDir() {
				return filepath.SkipDir
			}
			return nil
		}
		if contentPortData(rel, p) {
			if d.IsDir() {
				return filepath.SkipDir
			}
			return nil
		}
		if d.IsDir() {
			return nil
		}
		st, e := d.Info()
		if e != nil {
			return e
		}
		if !st.Mode().IsRegular() {
			return nil
		}
		out[rel] = fmt.Sprintf("%d:%d:%s", st.Size(), st.ModTime().UnixNano(), contentHash(path))
		return nil
	})
	return out, e
}
func contentAdopt(c contentConfig) error {
	path := filepath.Join(c.Content, "pm-pending.json")
	b, e := os.ReadFile(path)
	if os.IsNotExist(e) {
		return nil
	}
	if e != nil {
		return e
	}
	var before map[string]string
	if e = json.Unmarshal(b, &before); e != nil {
		return e
	}
	after, e := contentSnapshot(c)
	if e != nil {
		return e
	}
	changed := map[string]bool{}
	for rel := range before {
		if _, ok := after[rel]; !ok {
			p, _ := contentPortFor(rel)
			changed[p.Directory] = true
		}
	}
	for rel, value := range after {
		if before[rel] != value {
			p, _ := contentPortFor(rel)
			changed[p.Directory] = true
		}
	}
	for rel := range after {
		p, _ := contentPortFor(rel)
		if changed[p.Directory] {
			if e = contentCopy(filepath.Join(c.Card, "ports", rel), filepath.Join(c.Content, "ports-view", rel)); e != nil {
				return e
			}
		}
	}
	disabled := map[string]bool{}
	disabledPath := filepath.Join(c.Content, "disabled-ports.json")
	if data, e := os.ReadFile(disabledPath); e == nil {
		if e = json.Unmarshal(data, &disabled); e != nil {
			return e
		}
	}
	for _, port := range contentPorts {
		if changed[port.Directory] {
			_, installed := after[port.Entry]
			disabled[port.Entry] = !installed
		}
	}
	data, _ := json.Marshal(disabled)
	if e = contentAtomic(disabledPath, data, 0644); e != nil {
		return e
	}
	return os.Remove(path)
}
func contentLink(dst, source string) error {
	if st, e := os.Lstat(dst); e == nil {
		if st.Mode()&os.ModeSymlink == 0 {
			return nil
		}
		s, _ := os.Readlink(dst)
		if s == source {
			return nil
		}
		if e = os.Remove(dst); e != nil {
			return e
		}
	}
	if e := os.MkdirAll(filepath.Dir(dst), 0755); e != nil {
		return e
	}
	return os.Symlink(source, dst)
}
func contentRefresh(c contentConfig, guest bool) error {
	if e := contentAdopt(c); e != nil {
		return e
	}
	view := filepath.Join(c.Content, "ports-view")
	if guest {
		view = "/roms/ports"
	}
	disabled := map[string]bool{}
	if b, e := os.ReadFile(filepath.Join(c.Content, "disabled-ports.json")); e == nil {
		if e = json.Unmarshal(b, &disabled); e != nil {
			return e
		}
	}
	for _, p := range contentPorts {
		if disabled[p.Entry] {
			if e := os.Remove(filepath.Join(view, p.Entry)); e != nil && !os.IsNotExist(e) {
				return e
			}
		}
	}
	contentPruneLinks(view, filepath.Join(c.Card, "ports"), "/run/andr36oid-shared-roms/ports/")
	items, _ := os.ReadDir(filepath.Join(c.Card, "ports"))
	for _, d := range items {
		name := d.Name()
		if name == "images" || name == "videos" || listSupportFile(name) {
			continue
		}
		if _, native := contentPortFor(name); native {
			continue
		}
		to := filepath.Join(view, name)
		source := "/run/andr36oid-shared-roms/ports/" + name
		if d.IsDir() {
			if e := os.MkdirAll(to, 0755); e != nil {
				return e
			}
			if guest {
				if e := contentBind(source, to); e != nil {
					return e
				}
			}
		} else {
			if e := contentLink(to, source); e != nil {
				return e
			}
		}
	}
	for _, p := range contentPorts {
		native := filepath.Join(view, p.Directory)
		if _, e := os.Stat(filepath.Join(view, p.Entry)); e != nil {
			continue
		}
		for _, rel := range p.Data {
			to := filepath.Join(native, rel)
			from := filepath.Join(c.Card, "ports", p.Directory, rel)
			if e := contentSharedDir(c.Card, from); e != nil {
				return e
			}
			if e := os.MkdirAll(to, 0755); e != nil {
				return e
			}
			if guest {
				if e := contentBind("/run/andr36oid-shared-roms/ports/"+p.Directory+"/"+rel, to); e != nil {
					return e
				}
			}
		}
		if p.Directory == "halo" {
			entries, _ := os.ReadDir(filepath.Join(c.Card, "ports", "halo"))
			for _, d := range entries {
				ext := strings.ToLower(filepath.Ext(d.Name()))
				if ext == ".iso" || ext == ".xiso" {
					if e := contentLink(filepath.Join(native, d.Name()), "/run/andr36oid-shared-roms/ports/halo/"+d.Name()); e != nil {
						return e
					}
				}
			}
		}
	}
	indexes := map[string]map[string]bool{}
	saved, err := os.ReadFile(filepath.Join(c.Content, "owned-paths.json"))
	if err != nil {
		return err
	}
	if err = json.Unmarshal(saved, &indexes); err != nil || indexes == nil {
		return errors.New("native content ownership index is damaged")
	}
	ownedPaths := contentOwnedPaths(indexes)

	for _, folder := range []string{"alg", "wolf", "scummvm", "pico-8/carts"} {
		dir := filepath.Join(c.Content, "menu-view", folder)
		if guest {
			dir = "/roms/" + folder
		}
		if e := os.MkdirAll(dir, 0755); e != nil {
			return e
		}
		contentPruneLinks(dir, filepath.Join(c.Card, folder), "/roms/.andr36oid-shared/"+folder+"/")
		items, _ := os.ReadDir(filepath.Join(c.Card, folder))
		for _, d := range items {
			rel := folder + "/" + d.Name()
			if listSupportFile(d.Name()) || d.Name() == "images" || d.Name() == "videos" {
				continue
			}
			if ownedPaths[rel] {
				continue
			}
			target := filepath.Join(dir, d.Name())
			shared := "/roms/.andr36oid-shared/" + rel
			if d.IsDir() {
				if e := os.MkdirAll(target, 0755); e != nil {
					return e
				}
				if guest {
					if e := contentBind(shared, target); e != nil {
						return e
					}
				}
			} else {
				if e := contentLink(target, shared); e != nil {
					return e
				}
			}
		}
	}
	for _, folder := range []string{"ports", "alg", "wolf", "scummvm", "pico-8/carts"} {
		if e := contentGamelist(c, folder, ownedPaths, guest); e != nil {
			return e
		}
	}
	if e := contentWrapPM(c); e != nil {
		return e
	}
	if e := mcpePatch(c); e != nil {
		return e
	}
	if guest {
		if e := mcpeMountAll(c); e != nil {
			fmt.Fprintln(os.Stderr, e)
			if e = mcpeBlock(c); e != nil {
				return e
			}
		}
	}
	return nil
}
func contentBind(from, to string) error {
	var a, b syscall.Stat_t
	if syscall.Stat(from, &a) != nil {
		return errors.New("shared game directory missing")
	}
	if syscall.Stat(to, &b) == nil && a.Dev == b.Dev && a.Ino == b.Ino {
		return nil
	}
	return syscall.Mount(from, to, "", syscall.MS_BIND, "")
}
func contentWrapPM(c contentConfig) error {
	for _, rel := range []string{"tools/PortMaster.sh", "tools/PortMaster/PortMaster.sh"} {
		path := filepath.Join(c.Content, "roms", rel)
		b, e := os.ReadFile(path)
		if os.IsNotExist(e) {
			continue
		}
		if e != nil {
			return e
		}
		if strings.Contains(string(b), "# andr36oid-private-pm-v2") {
			continue
		}
		body := string(b)
		if strings.HasPrefix(body, "#!") {
			if at := strings.IndexByte(body, '\n'); at >= 0 {
				body = body[at+1:]
			}
		}
		wrapper := "#!/bin/bash\n# andr36oid-private-pm-v2\nexport HM_PORTS_DIR=/run/andr36oid-shared-roms/ports HM_SCRIPTS_DIR=/run/andr36oid-shared-roms/ports\n/run/andr36oid-content-helper content-pm-before /run/andr36oid-content || exit 1\n(\n" + body + "\n)\n_a36_status=$?\n/run/andr36oid-content-helper content-refresh /run/andr36oid-content || exit 1\nexit \"$_a36_status\"\n"
		if e = contentAtomic(path, []byte(wrapper), 0755); e != nil {
			return e
		}
	}
	return nil
}
func contentInventoryKey(control string) (string, error) {
	files, e := filepath.Glob(filepath.Join(control, "content-inventories", "*.tsv"))
	if e != nil {
		return "", e
	}
	h := sha256.New()
	for _, file := range files {
		st, e := os.Lstat(file)
		if e != nil {
			return "", e
		}
		if !st.Mode().IsRegular() {
			return "", errors.New("invalid native inventory file")
		}
		fmt.Fprintf(h, "%s\x00%d\x00%d\n", filepath.Base(file), st.Size(), st.ModTime().UnixNano())
	}
	return hex.EncodeToString(h.Sum(nil)), nil
}
func contentViewsReady(c contentConfig) bool {
	if c.ViewFormat != 1 {
		return false
	}
	for _, folder := range []string{"ports-view", "menu-view/alg", "menu-view/wolf", "menu-view/scummvm", "menu-view/pico-8/carts"} {
		st, e := os.Lstat(filepath.Join(c.Content, folder))
		if e != nil || !st.IsDir() {
			return false
		}
	}
	return true
}
func contentPrepare(args []string) error {
	if len(args) != 5 {
		return errors.New("content-prepare CONTENT CARD CONTROL FAMILY GENERATION")
	}
	c, err := contentRead(args[0])
	if err != nil {
		c = contentConfig{Commands: map[string]string{}, Folders: map[string]string{}}
	}
	warm := err == nil && c.Format == 2 && c.Family == args[3] && c.Generation == args[4] && c.Content == args[0] && contentViewsReady(c)
	c.Format = 2
	c.Content = args[0]
	c.Card = args[1]
	c.Control = args[2]
	c.Family = args[3]
	c.Generation = args[4]
	if c.Commands == nil {
		c.Commands = map[string]string{}
	}
	if c.Folders == nil {
		c.Folders = map[string]string{}
	}
	if e := contentFree(c.Content, 0); e != nil {
		return e
	}
	inventoryKey, e := contentInventoryKey(c.Control)
	if e != nil {
		return e
	}
	ownedFile := filepath.Join(c.Content, "owned-paths.json")
	owned, e := os.ReadFile(ownedFile)
	var ownedIndex map[string]map[string]bool
	validOwned := e == nil && json.Unmarshal(owned, &ownedIndex) == nil && ownedIndex != nil
	if c.InventoryKey != inventoryKey || !validOwned {
		ownedData, _ := json.Marshal(contentIndexes(c.Control))
		if e := contentAtomic(ownedFile, ownedData, 0644); e != nil {
			return e
		}
	}
	c.InventoryKey = inventoryKey
	if e := contentLegacy(c); e != nil {
		return e
	}
	if !warm {
		if e := contentSeed(filepath.Join(c.Content, "roms", "ports"), filepath.Join(c.Content, "ports-view")); e != nil {
			return e
		}
		for _, folder := range []string{"alg", "wolf", "scummvm", "pico-8/carts"} {
			if e := contentSeed(filepath.Join(c.Content, "roms", folder), filepath.Join(c.Content, "menu-view", folder)); e != nil {
				return e
			}
		}
	}
	if e := contentBully(c); e != nil {
		return e
	}
	if e := contentRefresh(c, false); e != nil {
		return e
	}
	// Baseline size is measured at preparation, not by walking thousands of
	// immutable native files on every launch. Native/user edits stay private.
	if !warm {
		if e := contentMeasure(c); e != nil {
			return e
		}
	}
	c.ViewFormat = 1
	return contentSave(c)
}
func contentChild(n *node, key string) *node {
	for i := range n.Children {
		if n.Children[i].XMLName.Local == key {
			return &n.Children[i]
		}
	}
	return nil
}
func contentConfigure(root, content string) error {
	c, e := contentRead(content)
	if e != nil {
		return e
	}
	path := filepath.Join(root, "run/andr36oid-es-systems.cfg")
	st, e := os.Stat(path)
	if os.IsNotExist(e) {
		return nil
	}
	if e != nil {
		return e
	}
	if !st.Mode().IsRegular() || st.Size() > 16<<20 {
		return errors.New("invalid ES systems file")
	}
	data, e := os.ReadFile(path)
	if e != nil {
		return e
	}
	systems, e := contentSystemSpans(data)
	if e != nil {
		return e
	}
	var patches []contentXMLPatch
	for _, system := range systems {
		name, named := system.fields["name"]
		p, pathed := system.fields["path"]
		command, commanded := system.fields["command"]
		if !named || !pathed || !commanded || strings.TrimSpace(name.text) == "" || strings.TrimSpace(command.text) == "" {
			continue
		}
		folder := strings.Trim(strings.TrimPrefix(strings.TrimSpace(p.text), "/roms/"), "/")
		if folder != "ports" && folder != "alg" && folder != "wolf" && folder != "scummvm" && folder != "pico-8/carts" {
			continue
		}
		if !strings.Contains(command.text, "/run/andr36oid-content-helper content-es ") {
			c.Commands[name.text] = command.text
		}
		c.Folders[name.text] = folder
		if folder != "ports" {
			patches = append(patches, contentXMLPatch{p.start, p.end, "/roms/" + folder})
		}
		patches = append(patches, contentXMLPatch{command.start, command.end,
			"/run/andr36oid-content-helper content-es " + name.text + " %ROM% e=%EMULATOR% c=%CORE% g=%GOVERNOR%"})
	}
	b, e := contentPatchXML(data, patches)
	if e != nil {
		return e
	}
	if e = contentSave(c); e != nil {
		return e
	}
	// Keep the existing inode: this file may already back the session's bind.
	return os.WriteFile(path, b, 0644)
}

func contentQuote(s string) string { return "'" + strings.ReplaceAll(s, "'", "'\\''") + "'" }
func contentES(args []string) error {
	if len(args) < 2 {
		return errors.New("content-es SYSTEM ROM [EMULATOR CORE GOVERNOR]")
	}
	c, e := contentRead("/run/andr36oid-content")
	if e != nil {
		return e
	}
	c.Content = "/run/andr36oid-content"
	c.Card = "/run/andr36oid-shared-roms"

	name, rom := args[0], args[1]
	if c.Folders[name] != "ports" {
		if p, e := filepath.EvalSymlinks(rom); e == nil {
			rom = p
		}
	}
	replacements := []string{"%ROM%", contentQuote(rom), "%ROM_RAW%", contentQuote(rom), "%BASENAME%", contentQuote(strings.TrimSuffix(filepath.Base(rom), filepath.Ext(rom)))}
	for i, key := range []string{"%EMULATOR%", "%CORE%", "%GOVERNOR%"} {
		value := ""
		if i+2 < len(args) {
			value = args[i+2]
			prefix := []string{"e=", "c=", "g="}[i]
			if strings.HasPrefix(value, prefix) {
				value = strings.TrimPrefix(value, prefix)
			} else {
				return errors.New("native command argument framing")
			}
		}
		replacements = append(replacements, key, contentQuote(value))
	}
	original := c.Commands[name]
	if original == "" {
		return errors.New("native command missing")
	}
	cmd := exec.Command("/bin/sh", "-c", strings.NewReplacer(replacements...).Replace(original))
	cmd.Env = os.Environ()
	cmd.Dir = "/roms/.andr36oid-shared/" + c.Folders[name]
	if c.Folders[name] == "ports" {
		cmd.Dir = "/roms/ports"
	}
	cmd.Stdin = os.Stdin
	cmd.Stdout = os.Stdout
	cmd.Stderr = os.Stderr
	runErr := cmd.Run()
	refreshErr := contentRefresh(c, true)
	if runErr != nil {
		return runErr
	}
	return refreshErr
}
func contentCommand(cmd string, args []string) error {
	switch cmd {
	case "content-prepare":
		return contentPrepare(args)
	case "content-configure":
		if len(args) != 2 {
			return errors.New("content-configure ROOT CONTENT")
		}
		return contentConfigure(args[0], args[1])
	case "content-es":
		return contentES(args)
	}
	want := 1
	if cmd == "content-mcpe-delete" || cmd == "content-mcpe-reset" {
		want = 2
	}
	if len(args) != want {
		return errors.New("content command has missing or extra arguments")
	}
	c, e := contentRead(args[0])
	if e != nil {
		return e
	}
	if strings.HasPrefix(args[0], "/run/") {
		c.Content = args[0]
		c.Card = "/run/andr36oid-shared-roms"
		c.Control = "/run/andr36oid-content-control"
	}
	switch cmd {
	case "content-mcpe-mount":
		return mcpeMountAll(c)
	case "content-mcpe-unmount":
		return mcpeUnmount(c)
	case "content-mcpe-delete":
		return mcpeDelete(c, args[1])
	case "content-mcpe-reset":
		return mcpeReset(c, args[1])
	case "content-refresh":
		return contentRefresh(c, true)
	case "content-pm-before":
		snapshot, e := contentSnapshot(c)
		if e != nil {
			return e
		}
		b, _ := json.Marshal(snapshot)
		return contentAtomic(filepath.Join(c.Content, "pm-pending.json"), b, 0644)
	}
	return errors.New("unknown content command")
}

// Stable inventories keep lookup work bounded to native program files.
func contentSortedKeys(m map[string]string) []string {
	keys := make([]string, 0, len(m))
	for k := range m {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	return keys
}

func indexesForContent(c contentConfig) map[string]map[string]bool {
	m := map[string]map[string]bool{}
	b, e := os.ReadFile(filepath.Join(c.Content, "owned-paths.json"))
	if e == nil {
		json.Unmarshal(b, &m)
	}
	return m
}

// A native file also owns each parent directory in the mixed content view.
func contentOwnedPaths(index map[string]map[string]bool) map[string]bool {
	owned := make(map[string]bool, len(index))
	for path := range index {
		for !owned[path] {
			owned[path] = true
			slash := strings.LastIndexByte(path, '/')
			if slash == -1 {
				break
			}
			path = path[:slash]
		}
	}
	return owned
}
func contentBully(c contentConfig) error {
	path := filepath.Join(c.Content, "ports-view", "Bully - Anniversary Edition.sh")
	b, e := os.ReadFile(path)
	if os.IsNotExist(e) {
		return nil
	}
	if e != nil {
		return e
	}
	s := string(b)
	if strings.Contains(s, "# andr36oid-shared-bully-data") {
		return nil
	}
	original := `GAMEDIR="$(cd "$(dirname "$0")/bully" && pwd)" || exit 1`
	if !strings.Contains(s, original) {
		return errors.New("bundled Bully launcher changed; cannot separate its program and shared data safely")
	}
	s = strings.Replace(s, original, "# andr36oid-shared-bully-data\nGAMEDIR=/run/andr36oid-shared-roms/ports/bully\nmkdir -p \"$GAMEDIR\" || exit 1", 1)
	s = strings.ReplaceAll(s, `pm_platform_helper "$GAMEDIR/bully"`, `pm_platform_helper /roms/ports/bully/bully`)
	s = strings.ReplaceAll(s, "[ ! -s bully ]", "[ ! -s /roms/ports/bully/bully ]")
	s = strings.ReplaceAll(s, "[ -x bully ] || chmod +x bully", "[ -x /roms/ports/bully/bully ] || chmod +x /roms/ports/bully/bully")
	s = strings.ReplaceAll(s, "./bully &", "/roms/ports/bully/bully &")
	return contentAtomic(path, []byte(s), 0755)
}
func contentGamelist(c contentConfig, folder string, ownedPaths map[string]bool, guest bool) error {
	view := filepath.Join(c.Content, "menu-view", folder)
	if folder == "ports" {
		view = filepath.Join(c.Content, "ports-view")
	}
	if guest {
		view = "/roms/" + folder
	}
	merged := map[string]node{}
	shared := map[string]listMark{}
	existingGames, existingNodes := 0, 0
	viewPath := filepath.Join(view, "gamelist.xml")
	nativeRoot := filepath.Join(c.Content, "roms", folder)
	for _, source := range []struct {
		path, media string
		native      bool
	}{
		{filepath.Join(c.Card, folder, "gamelist.xml"), "/run/andr36oid-shared-roms/" + folder, false},
		{filepath.Join(nativeRoot, "gamelist.xml"), "/run/andr36oid-content/roms/" + folder, true},
		{viewPath, "", true},
	} {
		doc, e := readXML(source.path)
		if os.IsNotExist(e) {
			continue
		}
		if e != nil {
			return e
		}
		if source.path == viewPath {
			existingNodes = len(doc.Children)
		}
		for _, entry := range doc.Children {
			p := contentChild(&entry, "path")
			if p == nil {
				continue
			}
			rel := listRelative(p.Text, folder)
			if rel == "" {
				continue
			}
			owned := ownedPaths[folder+"/"+rel]
			if owned {
				_, baselineErr := os.Lstat(filepath.Join(nativeRoot, rel))
				private, privateErr := os.Lstat(filepath.Join(view, rel))
				if privateErr != nil || private.Mode()&os.ModeSymlink != 0 {
					continue
				}
				if !source.native && baselineErr == nil {
					continue
				}
			}
			if !owned {
				if _, e := os.Lstat(filepath.Join(c.Card, folder, rel)); e != nil {
					continue
				}
			}
			if _, e := os.Lstat(filepath.Join(view, rel)); e != nil {
				continue
			}
			if source.path == viewPath && entry.XMLName.Local == "game" {
				existingGames++
			}
			if !source.native && !owned && entry.XMLName.Local == "game" {
				var mark listMark
				for _, field := range entry.Children {
					mark.readTag(field.XMLName.Local, field.Text, folder)
				}
				if e := linkCardPictures(&mark, filepath.Join(c.Card, folder), view, folder); e != nil {
					return e
				}
				shared[strings.ToLower(rel)] = mark
				fields := mark.textFields()
				children := entry.Children[:0]
				for _, child := range entry.Children {
					if listPictureTag(child.XMLName.Local) {
						i := 0
						for listTextTags[i] != child.XMLName.Local {
							i++
						}
						if !fields[i].Set {
							continue
						}
						child.Text = fields[i].Value
					}
					children = append(children, child)
				}
				entry.Children = children
			}
			for _, key := range []string{"image", "video", "marquee", "thumbnail"} {
				v := contentChild(&entry, key)
				if v != nil && source.media != "" && (source.native || key == "video") && !filepath.IsAbs(strings.TrimSpace(v.Text)) {
					v.Text = source.media + "/" + strings.TrimPrefix(strings.TrimSpace(v.Text), "./")
				}
			}
			merged[strings.ToLower(rel)] = entry
		}
	}
	if len(merged) == 0 {
		return nil
	}
	current, e := readList(viewPath, folder)
	if e != nil {
		return e
	}
	// A refresh with the same inventory edits only the shared values.
	// Keep the surrounding XML, folders and private fields verbatim.
	if guest && current != nil {
		for k := range current.games {
			delete(shared, k)
		}
	}
	if current != nil && existingNodes == len(merged) && existingGames == len(current.games) {
		sameInventory := true
		for k, entry := range merged {
			if entry.XMLName.Local == "game" && current.games[k] == nil {
				sameInventory = false
				break
			}
		}
		if sameInventory {
			return writeMarks(viewPath, folder, current, contentSharedMarks(current, shared), nil)
		}
	}
	doc := node{XMLName: xml.Name{Local: "gameList"}}
	keys := make([]string, 0, len(merged))
	for k := range merged {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	for _, k := range keys {
		doc.Children = append(doc.Children, merged[k])
	}
	b, e := xml.Marshal(doc)
	if e != nil {
		return e
	}
	rebuilt, e := parseList(append([]byte(xml.Header), b...), folder)
	if e != nil {
		return e
	}
	marks := contentSharedMarks(rebuilt, shared)
	data := rebuilt.edit(marks, nil)
	var old []byte
	if current != nil {
		old = current.raw
	}
	if bytes.Equal(data, old) {
		return nil
	}
	return saveList(viewPath, folder, old, data, rebuilt.count, marks)
}

func contentSharedMarks(view *gameList, shared map[string]listMark) map[string]listMark {
	out := map[string]listMark{}
	for k, card := range shared {
		g := view.games[k]
		if g == nil {
			continue
		}
		m := g.mark
		m.Fav = card.Fav
		m.Count, m.Last = max(card.Count, m.Count), max(card.Last, m.Last)
		if card.Hidden.Set {
			m.Hidden = card.Hidden
		}
		if card.GameTime.Set {
			m.GameTime = listHas(max(card.GameTime.Value, m.GameTime.Value))
		}
		for i, field := range card.textFields() {
			if field.Set {
				*m.textFields()[i] = *field
			}
		}
		out[k] = m
	}
	return out
}

func contentSharedDir(card, path string) error {
	rel, e := filepath.Rel(card, path)
	if e != nil || !contentSafe(rel) {
		return errors.New("invalid shared data directory")
	}
	current := card
	for _, part := range strings.Split(rel, string(filepath.Separator)) {
		current = filepath.Join(current, part)
		if st, e := os.Lstat(current); e == nil {
			if st.Mode()&os.ModeSymlink != 0 || !st.IsDir() {
				return errors.New("shared data directory is a link or file")
			}
		} else if os.IsNotExist(e) {
			if e = os.Mkdir(current, 0755); e != nil {
				return e
			}
		} else {
			return e
		}
	}
	return nil
}

func contentPruneLinks(view, card, prefix string) {
	items, _ := os.ReadDir(view)
	for _, d := range items {
		if d.Type()&os.ModeSymlink == 0 {
			continue
		}
		path := filepath.Join(view, d.Name())
		target, _ := os.Readlink(path)
		if target != prefix+d.Name() {
			continue
		}
		if _, e := os.Lstat(filepath.Join(card, d.Name())); os.IsNotExist(e) || listSupportFile(d.Name()) {
			os.Remove(path)
		}
	}
}
func contentMeasure(c contentConfig) error {
	seen := map[[2]uint64]bool{}
	var bytes int64
	e := filepath.WalkDir(c.Content, func(path string, d fs.DirEntry, e error) error {
		if e != nil {
			return e
		}
		if d.IsDir() && d.Name() == "merged" && strings.HasPrefix(path, filepath.Join(c.Content, "mcpe-overlays")+"/") {
			return filepath.SkipDir
		}
		info, e := d.Info()
		if e != nil {
			return e
		}
		st, ok := info.Sys().(*syscall.Stat_t)
		if !ok {
			return errors.New("cannot measure private content")
		}
		key := [2]uint64{uint64(st.Dev), uint64(st.Ino)}
		if !seen[key] {
			seen[key] = true
			bytes += st.Blocks * 512
		}
		return nil
	})
	if e != nil {
		return e
	}
	return contentAtomic(filepath.Join(c.Content, "size.bytes"), []byte(fmt.Sprintf("%d\n", bytes)), 0644)
}
