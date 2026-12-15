package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"maps"
	"os"
	"path/filepath"
	"slices"
	"sort"
	"strings"
	"syscall"
	"unicode"
	"unicode/utf8"
)

// The canonical membership and the actual projection last observed by each
// peer are separate. A missing game in an ES projection can mean it is hidden
// from that guest by its systems, extension filters or current card mapping.
type collectionVersion struct {
	Revision string   `json:",omitempty"`
	Games    []string `json:",omitempty"`
	Opaque   []string `json:",omitempty"`
}

type collectionBase struct {
	Games  map[string]bool `json:",omitempty"`
	Anchor string          `json:",omitempty"`
}

type collectionPeerBase struct {
	Files      map[string]collectionVersion `json:",omitempty"`
	Mapping    map[string]string            `json:",omitempty"`
	Disabled   map[string]bool              `json:",omitempty"`
	LowerFiles map[string]bool              `json:",omitempty"`
	Systems    []collectionSystem           `json:",omitempty"`
	Enabled    map[string]bool              `json:",omitempty"`
	Observed   bool                         `json:",omitempty"`
	// Before contains only files with an outstanding publication. The intent
	// is durable before any file is published. A retry accepts either revision
	// as its baseline, so a partially published update supplies no false edits.
	Before        map[string]collectionVersion `json:",omitempty"`
	BeforeMapping map[string]string            `json:",omitempty"`
}

type collectionState struct {
	Format      int
	Collections map[string]collectionBase
	Peers       map[string]collectionPeerBase
}

// In a guest's .emulationstation: its collections were synced before.
const collectionSeen = ".andr36oid-collections"

type collectionFile struct {
	raw       []byte
	version   collectionVersion
	canonical bool
}

type collectionPeer struct {
	id                   string
	isCard               bool
	baseDir, content     string
	parts                []string
	dir, home            *os.File
	mounted              bool
	upperHome, lowerHome string
	settings             collectionSettings
	systems              []collectionSystem
	mapping              map[string]string
	readNewMapping       bool
	base                 collectionPeerBase
	seen                 []byte
	files                map[string]collectionFile
	whiteouts            map[string]bool
	emptyCreated         map[string]bool
}

func (p *collectionPeer) filename(name string) string {
	if p.isCard {
		return name + ".cfg"
	}
	return "custom-" + name + ".cfg"
}

func collectionSetKeys(set map[string]bool) []string {
	keys := make([]string, 0, len(set))
	for k := range set {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	return keys
}

func parseCollectionFile(raw []byte, p *collectionPeer, mapping map[string]string) (collectionFile, error) {
	f := collectionFile{raw: raw, version: collectionVersion{Revision: collectionRevision(raw)}, canonical: true}
	if !utf8.Valid(raw) {
		return f, errors.New("collection is not UTF-8")
	}
	games, opaque := map[string]bool{}, map[string]bool{}
	for _, line := range strings.Split(strings.TrimPrefix(string(raw), "\uFEFF"), "\n") {
		line = strings.TrimSuffix(line, "\r")
		if line == "" {
			continue
		}
		if strings.IndexFunc(line, unicode.IsControl) >= 0 {
			return f, errors.New("control character in collection entry")
		}
		if p.isCard {
			if !collectionGameOK(line) {
				return f, fmt.Errorf("invalid card-relative collection entry %q", line)
			}
			games[p.id+"\t"+line] = true
			continue
		}
		prefix, rel := collectionGuestPath(line)
		if card := mapping[prefix]; card != "" && collectionGameOK(rel) {
			games[card+"\t"+rel] = true
			f.canonical = f.canonical && line == prefix+"/"+rel
		} else {
			// Non-card guest paths cannot travel to another system. Keep their exact
			// spelling in this ES file and count real changes as collection edits.
			opaque[line] = true
		}
	}
	f.version.Games = collectionSetKeys(games)
	f.version.Opaque = collectionSetKeys(opaque)
	return f, nil
}

func collectionPrior(p *collectionPeer, name string) collectionVersion {
	now := p.files[name].version
	if before, ok := p.base.Before[name]; ok && now.Revision != p.base.Files[name].Revision {
		return before
	}
	return p.base.Files[name]
}

func collectionDelta(now, prior []string, fn func(string)) {
	for _, key := range now {
		if _, ok := slices.BinarySearch(prior, key); !ok {
			fn(key)
		}
	}
}

func mergeCollection(name string, prior collectionBase, existed bool, peers []*collectionPeer, store collectionStorage) (collectionBase, bool) {
	next := collectionBase{Games: map[string]bool{}, Anchor: prior.Anchor}
	for key := range prior.Games {
		next.Games[key] = true
	}
	added, removed := map[string]bool{}, map[string]bool{}
	deleted, changed := false, false
	for _, p := range peers {
		old, now := collectionPrior(p, name), p.files[name].version
		if now.Revision == "" {
			deleted = deleted || old.Revision != ""
			changed = changed || p.emptyCreated[name]
			continue
		}
		edited := old.Revision == "" || !slices.Equal(now.Opaque, old.Opaque)
		collectionDelta(now.Games, old.Games, func(key string) { added[key] = true; edited = true })
		collectionDelta(old.Games, now.Games, func(key string) {
			if p.isCard || p.guestGame(key, store) != "" {
				removed[key] = true
				edited = true
			}
		})
		changed = changed || edited
		if p.isCard && next.Anchor == "" {
			next.Anchor = p.id
		}
	}
	if deleted && !changed || !existed && !changed {
		return collectionBase{}, false
	}
	if next.Anchor == "" {
		next.Anchor = store.primary
	}
	// A deletion only competes at collection level. If an opposing edit keeps
	// the collection alive, its per-game edits apply against the same baseline.
	for key := range removed {
		delete(next.Games, key)
	}
	for key := range added {
		next.Games[key] = true
	}
	return next, true
}

func (p *collectionPeer) projection(name string, base collectionBase, present bool, store collectionStorage) ([]byte, collectionVersion) {
	now := p.files[name]
	if !present {
		return nil, collectionVersion{}
	}
	var lines []string
	var games []string
	for key := range base.Games {
		card, rel := collectionSplitGame(key)
		if p.isCard {
			if card != p.id {
				continue
			}
			lines = append(lines, rel)
		} else {
			line := p.guestGame(key, store)
			if line == "" && store.disks[card] == nil && slices.Contains(now.version.Games, key) {
				// its card isn't here (copied to another, or out): what this list says about it stays
				line = p.cardLine(card, rel)
			}
			if line == "" {
				continue
			}
			lines = append(lines, line)
		}
		games = append(games, key)
	}
	if p.isCard && len(lines) == 0 && now.raw == nil && base.Anchor != p.id {
		return nil, collectionVersion{}
	}
	sort.Strings(games)
	if now.raw != nil && now.canonical && slices.Equal(now.version.Games, games) {
		return now.raw, now.version
	}
	lines = append(lines, now.version.Opaque...)
	sort.Strings(lines)
	var data = []byte{}
	if len(lines) > 0 {
		data = []byte(strings.Join(lines, "\n") + "\n")
	}
	return data, collectionVersion{Revision: collectionRevision(data), Games: games, Opaque: now.version.Opaque}
}

// cardLine is how this game system names a game on that card, from the mapping its list was read with.
func (p *collectionPeer) cardLine(card, rel string) string {
	for prefix, id := range p.mapping {
		if id == card && prefix == "/roms" {
			return prefix + "/" + rel
		}
	}
	for prefix, id := range p.mapping {
		if id == card {
			return prefix + "/" + rel
		}
	}
	return ""
}

func collectionFold(name string) string {
	// SimpleFold also catches e.g. the Kelvin sign and ASCII K on case-folding media.
	return strings.Map(func(r rune) rune {
		lowest := r
		for next := unicode.SimpleFold(r); next != r; next = unicode.SimpleFold(next) {
			if next < lowest {
				lowest = next
			}
		}
		return lowest
	}, name)
}

func (p *collectionPeer) scan(blocked map[string]bool, names map[string]bool, log func(string, ...any)) error {
	p.files = map[string]collectionFile{}
	p.whiteouts = map[string]bool{}
	if !p.isCard && p.base.Observed {
		p.emptyCreated = map[string]bool{}
		for _, name := range p.settings.values {
			// ES saves the enabled list as soon as the user creates a
			// collection. It saves the .cfg when membership is edited.
			if collectionNameOK(name) && !p.base.Enabled[name] &&
				p.base.Files[name].Revision == "" && p.base.Before[name].Revision == "" {
				names[name] = true
				p.emptyCreated[name] = true
			}
		}
	}
	if p.dir == nil {
		if p.isCard {
			// the whole hidden folder is gone (formatted, copied without it): nobody deletes
			// collections that way
			p.base = collectionPeerBase{}
		}
		return nil
	}
	prefix := "custom-"
	if p.isCard {
		prefix = ""
	}
	entries, err := p.dir.ReadDir(-1)
	if err != nil {
		return err
	}
	for _, entry := range entries {
		leaf := entry.Name()
		if !strings.HasPrefix(leaf, prefix) || !strings.EqualFold(filepath.Ext(leaf), ".cfg") {
			continue
		}
		name := leaf[len(prefix) : len(leaf)-4]
		if !collectionNameOK(name) {
			continue
		}
		names[name] = true
		if !strings.HasSuffix(leaf, ".cfg") {
			blocked[name] = true
			continue
		}
		path := collectionAt(p.dir, leaf)
		if !p.isCard && !p.mounted && collectionWhiteout(path) {
			p.whiteouts[name] = true
			continue
		}
		raw, err := collectionRead(path, listMax)
		if err == nil && raw == nil {
			return fmt.Errorf("%s changed while reading collections", name)
		}
		readMapping := p.base.Mapping
		if readMapping == nil || p.readNewMapping && collectionRevision(raw) != p.base.Files[name].Revision {
			readMapping = p.mapping
		}
		if _, ok := p.base.Before[name]; ok {
			if collectionRevision(raw) == p.base.Files[name].Revision {
				readMapping = p.base.Mapping
			} else if p.base.BeforeMapping != nil {
				readMapping = p.base.BeforeMapping
			}
		}
		if err == nil {
			var f collectionFile
			f, err = parseCollectionFile(raw, p, readMapping)
			if err == nil {
				p.files[name] = f
			}
		}
		if err != nil {
			blocked[name] = true
			log("%s/%s: %v", p.id, leaf, err)
		}
	}
	return nil
}

func collectionWhiteout(path string) bool {
	st, err := os.Lstat(path)
	if err != nil {
		return false
	}
	if st.Mode()&os.ModeCharDevice != 0 {
		sys, ok := st.Sys().(*syscall.Stat_t)
		return ok && sys.Rdev == 0
	}
	if st.Mode().IsRegular() && st.Size() == 0 {
		for _, attr := range []string{"trusted.overlay.whiteout", "user.overlay.whiteout"} {
			if _, err := syscall.Getxattr(path, attr, nil); err == nil {
				return true
			}
		}
	}
	return false
}

type collectionWrite struct {
	peer      *collectionPeer
	name      string
	old, data []byte
	backup    bool
	settings  bool
}

func (w collectionWrite) publish() error {
	dir := w.peer.dir
	if w.settings {
		dir = w.peer.home
	}
	if dir == nil {
		var err error
		dir, err = collectionDir(w.peer.baseDir, true, w.peer.parts...)
		if err != nil {
			return err
		}
		w.peer.dir = dir
	}
	if err := collectionPublish(dir, w.name, w.old, w.data, w.backup, listMax); err != nil {
		return fmt.Errorf("%s/%s: %w", w.peer.id, w.name, err)
	}
	return nil
}

func collectionEnabled(s collectionSettings) map[string]bool {
	result := map[string]bool{}
	for _, name := range s.values {
		result[name] = true
	}
	return result
}

func collectionNewSettings(s collectionSettings, want map[string]bool) []byte {
	values := make([]string, 0, len(want))
	for _, name := range s.values {
		if want[name] {
			values = append(values, name)
		}
	}
	for _, name := range s.values {
		delete(want, name)
	}
	values = append(values, collectionSetKeys(want)...)
	return s.withValues(values)
}

func collectionPromote(path string, raw []byte) bool {
	if raw == nil || path == "" {
		return false
	}
	_, err := os.Lstat(path)
	return os.IsNotExist(err)
}

func collectionPlan(peers []*collectionPeer, state collectionState, names []string, blocked map[string]bool, store collectionStorage) ([]collectionWrite, collectionState) {
	var settings, writes []collectionWrite
	next := collectionState{Format: 1, Collections: map[string]collectionBase{}, Peers: map[string]collectionPeerBase{}}
	for id, prior := range state.Peers {
		next.Peers[id] = prior
	}
	for _, name := range names {
		prior, existed := state.Collections[name]
		if blocked[name] {
			if existed {
				next.Collections[name] = prior
			}
			continue
		}
		if base, present := mergeCollection(name, prior, existed, peers, store); present {
			next.Collections[name] = base
		}
	}
	for _, p := range peers {
		base := collectionPeerBase{
			Mapping: p.mapping, Systems: p.systems, Observed: !p.isCard,
			Files: map[string]collectionVersion{}, Before: map[string]collectionVersion{},
			Disabled: map[string]bool{}, LowerFiles: map[string]bool{},
		}
		enabled := collectionEnabled(p.settings)
		for _, name := range names {
			old := p.files[name]
			if blocked[name] {
				if f, ok := p.base.Files[name]; ok {
					base.Files[name] = f
				}
				if b, ok := p.base.Before[name]; ok {
					base.Before[name] = b
				}
				if p.base.Disabled[name] {
					base.Disabled[name] = true
				}
				if p.base.LowerFiles[name] {
					base.LowerFiles[name] = true
				}
				continue
			}
			if !p.isCard {
				lower := p.base.LowerFiles[name]
				if p.lowerHome != "" {
					st, err := os.Lstat(filepath.Join(p.lowerHome, "collections", p.filename(name)))
					lower = err == nil && st.Mode().IsRegular()
				}
				if lower {
					base.LowerFiles[name] = true
				}
				priorDisabled := p.base.Disabled[name]
				if old.raw != nil {
					// A prepublication settings update may already have removed this name.
					// Keep its prior enable preference until its pending deletion lands.
					_, pending := p.base.Before[name]
					if !pending || p.base.Files[name].Revision != "" {
						priorDisabled = !enabled[name]
					}
				}
				if priorDisabled {
					base.Disabled[name] = true
				}
			}
			merged, present := next.Collections[name]
			if !present {
				delete(base.Disabled, name)
			}
			if p.whiteouts[name] {
				if !present {
					delete(enabled, name)
				}
				continue
			}
			data, version := p.projection(name, merged, present, store)
			if !p.isCard && data == nil && old.raw != nil && !p.mounted && base.LowerFiles[name] {
				// Deleting straight from an unmounted upper would expose the original
				// lower file. Leave the observed base until overlayfs can make a whiteout.
				base.Files[name] = old.version
				continue
			}
			if version.Revision != "" {
				base.Files[name] = version
			}
			if version.Revision != old.version.Revision {
				base.Before[name] = old.version
				writes = append(writes, collectionWrite{peer: p, name: p.filename(name), old: old.raw, data: data, backup: true})
				if !p.isCard && data != nil && old.raw == nil && !base.Disabled[name] {
					enabled[name] = true
				}
			} else if p.mounted && collectionPromote(filepath.Join(p.upperHome, "collections", p.filename(name)), old.raw) {
				writes = append(writes, collectionWrite{peer: p, name: p.filename(name), old: old.raw, data: old.raw})
			}
			if !p.isCard && !present {
				delete(enabled, name)
			}
		}
		if len(base.Before) > 0 {
			base.BeforeMapping = p.base.Mapping
			if base.BeforeMapping == nil {
				base.BeforeMapping = p.mapping
			}
		}
		if !p.isCard {
			base.Enabled = maps.Clone(enabled)
			data := collectionNewSettings(p.settings, enabled)
			if !bytes.Equal(data, p.settings.raw) || p.mounted && collectionPromote(filepath.Join(p.upperHome, "es_settings.cfg"), p.settings.raw) {
				settings = append(settings, collectionWrite{peer: p, name: "es_settings.cfg", old: p.settings.raw, data: data, backup: !bytes.Equal(data, p.settings.raw), settings: true})
			}
		}
		next.Peers[p.id] = base
	}
	return append(settings, writes...), next
}

func (s *settler) collectionPeers(store collectionStorage, state collectionState) ([]*collectionPeer, error) {
	var peers []*collectionPeer
	var first error
	report := func(id string, err error) {
		s.log("%s: %v", id, err)
		if first == nil {
			first = err
		}
	}
	for id, disk := range store.disks {
		parts := []string{".andr36oid", "collections"}
		dir, err := collectionDir(disk.path, false, parts...)
		if err != nil && !os.IsNotExist(err) {
			report(id, err)
			continue
		}
		peers = append(peers, &collectionPeer{id: id, isCard: true, baseDir: disk.path, dir: dir, parts: parts, base: state.Peers[id]})
	}
	containers, _ := filepath.Glob(filepath.Join(s.state, "images", "*", "*", "native1"))
	mountData, _ := os.ReadFile(s.mounts)
	mountedLowers := map[string]string{}
	for _, line := range strings.Split(string(mountData), "\n") {
		fields := strings.Fields(line)
		if len(fields) < 4 || fields[2] != "overlay" {
			continue
		}
		for _, opt := range strings.Split(fields[3], ",") {
			if lower, ok := strings.CutPrefix(opt, "lowerdir="); ok && !strings.Contains(lower, ":") {
				mountedLowers[fields[1]] = lower
			}
		}
	}
	for _, c := range containers {
		parent := filepath.Dir(c)
		family, generation := filepath.Base(filepath.Dir(parent)), filepath.Base(parent)
		if family == "mustardos" {
			continue
		}
		upper := filepath.Join(c, "upper")
		view := s.upperView(upper)
		mounted := view != upper
		upperRoot := upper
		if target, err := os.Readlink(upper); err == nil {
			if target != filepath.Join(s.state, "upper") {
				continue
			}
			upperRoot = target
		}
		if !mounted && upperRoot != upper {
			view = s.upperView(upperRoot)
			mounted = view != upperRoot
		}
		if !mounted {
			view = upperRoot
		}
		homes, _ := filepath.Glob(filepath.Join(view, "home", "*", ".emulationstation"))
		for _, homePath := range homes {
			user := filepath.Base(filepath.Dir(homePath))
			id := collectionESPrefix + family + "/" + generation + "/" + user
			home, err := collectionDir(view, false, "home", user, ".emulationstation")
			if err != nil {
				report(id, err)
				continue
			}
			dir, err := collectionDir(collectionAt(home, "."), false, "collections")
			if err == nil || os.IsNotExist(err) {
				var settings collectionSettings
				var systems []collectionSystem
				var raw []byte
				raw, err = collectionRead(collectionAt(home, "es_settings.cfg"), listMax)
				if err == nil {
					settings, err = parseCollectionSettings(raw)
				}
				if err == nil {
					systems, err = collectionSystems(home, view)
				}
				if err == nil {
					base := state.Peers[id]
					seen, _ := collectionRead(collectionAt(home, collectionSeen), 64)
					if seen == nil {
						// a fresh home (the system was installed again): what it lacks was not deleted
						base = collectionPeerBase{Systems: base.Systems}
					}
					if systems == nil {
						systems = base.Systems
					}
					mapping := base.Mapping
					active := mounted && s.collectionRoot == view
					if mapping == nil || mounted && (s.collectionRoot == view || s.collectionRoot == "") {
						mapping = store.mapping
					}
					// The native "SD2" tool exposes the primary games
					// volume at /roms2 in the guest's private namespace.
					if active && mapping["/roms"] != "" {
						choice, _ := collectionRead(filepath.Join(view, "etc/emulationstation/.andr36oid-storage-choice"), 32)
						if string(choice) == "sd2\n" {
							mapping = maps.Clone(mapping)
							mapping["/roms2"] = mapping["/roms"]
						}
					}
					p := &collectionPeer{id: id, baseDir: collectionAt(home, "."), parts: []string{"collections"}, content: filepath.Join(c, "content"), dir: dir, home: home,
						base: base, seen: seen, mapping: mapping, readNewMapping: active && s.collectionPhase == "return",
						settings: settings, systems: systems, mounted: mounted, upperHome: filepath.Join(upperRoot, "home", user, ".emulationstation")}
					if lower := mountedLowers[view]; lower != "" {
						p.lowerHome = filepath.Join(lower, "home", user, ".emulationstation")
					}
					peers = append(peers, p)
					continue
				}
			}
			home.Close()
			if dir != nil {
				dir.Close()
			}
			report(id, err)
		}
	}
	sort.Slice(peers, func(i, j int) bool { return peers[i].id < peers[j].id })
	return peers, first
}

func collectionLoad(dir *os.File) (collectionState, []byte, error) {
	ledger, err := collectionRead(collectionAt(dir, "collections.json"), collectionLedgerLimit)
	state := collectionState{Format: 1}
	if err == nil && ledger != nil {
		err = json.Unmarshal(ledger, &state)
		if err == nil && state.Format != 1 {
			err = errors.New("unsupported collections ledger format")
		}
	}
	return state, ledger, err
}

func saveCollectionState(dir *os.File, raw []byte, state collectionState) ([]byte, error) {
	next, err := json.Marshal(state)
	if err == nil && !bytes.Equal(raw, next) {
		err = collectionPublish(dir, "collections.json", raw, next, false, collectionLedgerLimit)
	}
	return next, err
}

// collectionRecased: somewhere the collection old was renamed to now, which differs only in case.
func collectionRecased(old, now string, state collectionState, peers []*collectionPeer) bool {
	if _, known := state.Collections[old]; !known {
		return false
	}
	if _, known := state.Collections[now]; known {
		return false
	}
	renamed := false
	for _, p := range peers {
		_, hasOld := p.files[old]
		_, hasNow := p.files[now]
		if hasOld && hasNow {
			return false
		}
		renamed = renamed || hasNow && p.base.Files[old].Revision != ""
	}
	return renamed
}

// collectionAdopt: games that were copied to a new card are in their collections there too,
// as long as the old card is not in.
func collectionAdopt(state *collectionState, peers []*collectionPeer, store collectionStorage) {
	for _, p := range peers {
		disk := store.disks[p.id]
		if !p.isCard || disk == nil {
			continue
		}
		for name, base := range state.Collections {
			if p.files[name].raw != nil || p.base.Files[name].Revision != "" {
				continue
			}
			var copied []string
			for key := range base.Games {
				if card, rel := collectionSplitGame(key); store.disks[card] == nil && collectionGameOK(rel) {
					if _, err := os.Stat(filepath.Join(disk.path, rel)); err == nil {
						copied = append(copied, p.id+"\t"+rel)
					}
				}
			}
			for _, key := range copied {
				base.Games[key] = true
			}
		}
	}
}

func (s *settler) syncCollections() (result error) {
	store := s.collectionStorage()
	if len(store.disks) == 0 {
		return nil
	}
	if err := os.MkdirAll(s.control, 0755); err != nil {
		return err
	}
	control, err := collectionDir(s.control, false)
	if err != nil {
		return err
	}
	defer control.Close()
	state, raw, err := collectionLoad(control)
	if err != nil {
		return err
	}
	peers, peerErr := s.collectionPeers(store, state)
	var ready []*collectionPeer
	names, blocked := map[string]bool{}, map[string]bool{}
	for name := range state.Collections {
		names[name] = true
	}
	for _, base := range state.Peers {
		for name := range base.Files {
			names[name] = true
		}
	}
	for _, p := range peers {
		defer func() {
			if p.dir != nil {
				p.dir.Close()
			}
			if p.home != nil {
				p.home.Close()
			}
		}()
		if err := p.scan(blocked, names, s.log); err != nil {
			s.log("%s: %v", p.id, err)
			if peerErr == nil {
				peerErr = err
			}
		} else {
			ready = append(ready, p)
		}
	}
	folded := map[string]string{}
	for name := range names {
		if !collectionNameOK(name) {
			return errors.New("unsafe name in collections ledger")
		}
		key := collectionFold(name)
		if previous := folded[key]; previous != "" && previous != name &&
			!collectionRecased(previous, name, state, ready) && !collectionRecased(name, previous, state, ready) {
			blocked[name], blocked[previous] = true, true
		}
		folded[key] = name
	}
	collectionAdopt(&state, ready, store)
	writes, next := collectionPlan(ready, state, collectionSetKeys(names), blocked, store)
	raw, err = saveCollectionState(control, raw, next)
	if err != nil {
		return err
	}
	defer func() {
		for _, p := range ready {
			if !p.isCard && p.seen == nil && result == nil {
				if e := collectionPublish(p.home, collectionSeen, nil, []byte("1\n"), false, 64); e != nil {
					s.log("%s: %v", p.id, e)
				}
			}
		}
	}()
	if len(writes) == 0 {
		return peerErr
	}
	// rpg.cfg goes before RPG.cfg comes: a card takes them for the same file
	sort.SliceStable(writes, func(i, j int) bool {
		rank := func(w collectionWrite) int {
			switch {
			case w.settings:
				return 0
			case w.data == nil:
				return 1
			}
			return 2
		}
		return rank(writes[i]) < rank(writes[j])
	})
	for _, w := range writes {
		if err = w.publish(); err != nil {
			return err
		}
	}
	// Keep pending entries for skipped peers/blocked files. These were never
	// rewritten here, so their two possible baselines are still needed.
	for _, w := range writes {
		if w.settings {
			continue
		}
		base := next.Peers[w.peer.id]
		name := strings.TrimSuffix(w.name, ".cfg")
		if !w.peer.isCard {
			name = strings.TrimPrefix(name, "custom-")
		}
		delete(base.Before, name)
		if len(base.Before) == 0 {
			base.BeforeMapping = nil
		}
		next.Peers[w.peer.id] = base
	}
	_, err = saveCollectionState(control, raw, next)
	if err != nil {
		return err
	}
	return peerErr
}
