package main

import (
	"bytes"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"syscall"
	"unicode"
	"unicode/utf8"
)

// Mount rules are global to fullscreen guests and native PortMaster. No raw
// source path or block device is ever accepted from a settings client.
type mountRule struct {
	ID     string `json:"cardId"`
	Folder string `json:"folder"`
	Target string `json:"target"`
}
type mountSettings struct {
	Version int         `json:"version"`
	Rules   []mountRule `json:"rules"`
}
type mountCard struct {
	ambiguous          bool
	ID                 string `json:"cardId"`
	Type               string `json:"type"`
	Label              string `json:"label"`
	Available          bool   `json:"available"`
	Selectable         bool   `json:"selectable"`
	ReadOnly           bool   `json:"readOnly"`
	Capacity           int64  `json:"capacity"`
	path, disk, device string
	part               int
	mount              uint64
	main               bool
}
type mountView struct {
	mountRule
	Row       int    `json:"row"`
	Automatic bool   `json:"automatic"`
	Alias     string `json:"alias,omitempty"`
	card      mountCard
	source    mountIdentity
}
type mountIssue struct {
	mountRule
	Row    int    `json:"row"`
	Reason string `json:"reason"`
}
type mountReply struct {
	Version  int          `json:"version"`
	Token    string       `json:"token"`
	Status   string       `json:"status"`
	Revision string       `json:"revision"`
	Rules    []mountRule  `json:"rules"`
	Cards    []mountCard  `json:"cards"`
	Views    []mountView  `json:"resolved"`
	Issues   []mountIssue `json:"issues"`
	Last     *mountIssue  `json:"lastFailure,omitempty"`
	Folders  []string     `json:"folders"`
}

func (r *mountReply) issue(v mountView, reason string) {
	r.Status = "invalid"
	r.Issues = append(r.Issues, mountIssue{v.mountRule, v.Row, reason})
}

const mountLimit = 65536

var transientVolume = regexp.MustCompile("^public:[0-9]+,[0-9]+$")
var mountUUID = regexp.MustCompile("^[A-Za-z0-9][A-Za-z0-9_.:-]{0,95}$")
var mountMMC = regexp.MustCompile("^(mmcblk[0-9]+)(p([0-9]+))?$")
var mountPublic = regexp.MustCompile("^/dev/block/vold/public:([0-9]+),([0-9]+)$")
var mountNumbered = regexp.MustCompile("^roms([2-9]|[1-9][0-9])?$")

func mountPathOK(path string) bool {
	if path == "" {
		return true
	}
	if !utf8.ValidString(path) || len(path) > 512 || strings.Contains(path, "\\") || strings.IndexFunc(path, unicode.IsControl) >= 0 {
		return false
	}
	for _, part := range strings.Split(path, "/") {
		if part == "" || part == "." || part == ".." || len(part) > 255 {
			return false
		}
	}
	return true
}
func mountTargetOK(path string) bool {
	if !strings.HasPrefix(path, "/") || len(path) > 512 || !mountPathOK(path[1:]) {
		return false
	}
	root, sub, _ := strings.Cut(path[1:], "/")
	name, _, _ := strings.Cut(strings.ToLower(sub), "/")
	if strings.HasPrefix(name, ".andr36oid-") {
		return false
	}
	if mountNumbered.MatchString(root) {
		switch name {
		case "bgmusic", "themes", "tools", "launchimages", "shutdownimages", "backup", "ports", "alg", "wolf", "scummvm", "pico-8", "android":
			return false
		}
		return true
	}
	if (root != "mnt" && root != "storage" && root != "media") || name == "" {
		return false
	}
	switch name {
	case "sdcard", "usbdrive", "runtime", "media_rw", "user", "installer", "pass_through", "expand", "asec", "secure", "obb", "vendor", "product", "androidwritable", "appfuse", "android", "emulated", "self", "shell", "usb", "data", "system", "firmware":
		return false
	}
	return !strings.HasPrefix(name, "andr36oid-")
}
func mountRoot(path string) bool {
	return strings.HasPrefix(path, "/") && mountNumbered.MatchString(path[1:])
}
func mountUnder(path, base string) bool { return path == base || strings.HasPrefix(path, base+"/") }

// A single filesystem walk. Refuse even a bind of the same device crossing
// the walk. Holding the final descriptor pins the verified directory.
type mountIdentity struct{ Mount, Dev, Ino uint64 }

func mountIdent(f *os.File) (mountIdentity, error) {
	var s syscall.Stat_t
	if err := syscall.Fstat(int(f.Fd()), &s); err != nil {
		return mountIdentity{}, err
	}
	b, err := os.ReadFile(fmt.Sprintf("/proc/self/fdinfo/%d", f.Fd()))
	if err == nil {
		for _, line := range strings.Split(string(b), "\n") {
			if strings.HasPrefix(line, "mnt_id:") {
				id, e := strconv.ParseUint(strings.TrimSpace(line[7:]), 10, 64)
				if e == nil && id != 0 {
					return mountIdentity{id, uint64(s.Dev), s.Ino}, nil
				}
			}
		}
	}
	return mountIdentity{}, syscall.ESTALE
}

const mountDirFlags = syscall.O_NOFOLLOW | syscall.O_CLOEXEC | syscall.O_RDONLY | syscall.O_DIRECTORY

func mountOpen(base, rel string, want uint64, create bool) (*os.File, mountIdentity, error) {
	var zero mountIdentity
	if !mountPathOK(rel) {
		return nil, zero, syscall.EINVAL
	}
	f, e := os.OpenFile(base, mountDirFlags, 0)
	if e != nil {
		return nil, zero, e
	}
	ident, e := mountIdent(f)
	if e != nil || want != 0 && ident.Mount != want {
		f.Close()
		return nil, zero, syscall.ESTALE
	}
	start := ident.Mount
	if rel != "" {
		for _, name := range strings.Split(rel, "/") {
			fd, err := syscall.Openat(int(f.Fd()), name, mountDirFlags, 0)
			if err == syscall.ENOENT && create {
				err = syscall.Mkdirat(int(f.Fd()), name, 0755)
				if err == nil || err == syscall.EEXIST {
					fd, err = syscall.Openat(int(f.Fd()), name, mountDirFlags, 0)
				}
			}
			f.Close()
			if err != nil {
				return nil, zero, err
			}
			f = os.NewFile(uintptr(fd), name)
			ident, e = mountIdent(f)
			if e != nil || ident.Mount != start {
				f.Close()
				return nil, zero, syscall.EXDEV
			}
		}
	}
	return f, ident, nil
}
func mountInspect(c mountCard, rel string) (mountIdentity, error) {
	f, id, e := mountOpen(c.path, rel, c.mount, false)
	if f != nil {
		f.Close()
	}
	return id, e
}
func mountDecode(data []byte, out any) error {
	if !utf8.Valid(data) || len(data) > mountLimit {
		return syscall.EINVAL
	}
	dec := json.NewDecoder(bytes.NewReader(data))
	dec.DisallowUnknownFields()
	if e := dec.Decode(out); e != nil {
		return e
	}
	if dec.Decode(new(any)) != io.EOF {
		return syscall.EINVAL
	}
	return nil
}
func mountRead(path string, uid uint32) ([]byte, error) {
	f, e := os.OpenFile(path, os.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0)
	if e != nil {
		return nil, e
	}
	defer f.Close()
	s, e := f.Stat()
	if e != nil {
		return nil, e
	}
	st := s.Sys().(*syscall.Stat_t)
	if !s.Mode().IsRegular() || st.Nlink != 1 || st.Uid != uid || s.Size() > mountLimit || s.Mode().Perm()&0022 != 0 {
		return nil, syscall.EPERM
	}
	return io.ReadAll(io.LimitReader(f, mountLimit+1))
}
func mountWrite(path string, data []byte, uid int) error {
	parent := filepath.Dir(path)
	dir, e := os.OpenFile(parent, mountDirFlags, 0)
	if e != nil {
		return e
	}
	defer dir.Close()
	f, e := os.CreateTemp(parent, ".mounts-*")
	if e != nil {
		return e
	}
	defer os.Remove(f.Name())
	if uid >= 0 {
		e = f.Chown(uid, uid)
	}
	if e == nil {
		_, e = f.Write(data)
	}
	if e == nil {
		e = f.Sync()
	}
	if err := f.Close(); e == nil {
		e = err
	}
	if e != nil {
		return e
	}
	if e = os.Rename(f.Name(), path); e != nil {
		return e
	}
	// Rename is the commit point. Do not report the old revision as active
	// after commit, even if flushing the directory fails.
	if e = dir.Sync(); e != nil {
		fmt.Fprintln(os.Stderr, "mounts directory flush:", e)
	}
	return nil
}
func mountConfig(path string) (mountSettings, string, error) {
	s := mountSettings{1, []mountRule{}}
	b, e := mountRead(path, 0)
	if errors.Is(e, os.ErrNotExist) {
		b, _ = json.Marshal(s)
	} else if e != nil {
		return s, "", e
	}
	var stored mountSettings
	canonicalError := mountDecode(b, &stored)
	canonical, _ := json.Marshal(stored)
	if canonicalError != nil || stored.Version != 1 || stored.Rules == nil || len(stored.Rules) > 32 || !bytes.Equal(b, canonical) {
		return s, "", syscall.EINVAL
	}
	return stored, fmt.Sprintf("%x", sha256.Sum256(b)), nil
}

// Use actual public mounts, not the contents of media_rw. The kernel mount
// ID detects removal/reinsertion even where the UUID and device are reused.
func mountInventory(table []byte, sys, easy, direct string) []mountCard {
	var cards []mountCard
	seen := map[string]bool{}
	volumes := map[string]string{}
	duplicate := map[string]bool{}
	covered := ""
	add := func(c mountCard) {
		if seen[c.device] {
			return
		}
		id, e := mountInspect(c, "")
		if e != nil {
			if c.main {
				covered = c.path
			}
			return
		}
		c.mount = id.Mount
		c.Available = true
		c.Label = c.ID
		var s syscall.Statfs_t
		if syscall.Statfs(c.path, &s) == nil {
			c.Capacity = int64(s.Blocks) * int64(s.Bsize)
			c.ReadOnly = s.Flags&1 != 0
		}
		cards = append(cards, c)
		seen[c.device] = true
	}
	add(mountCard{ID: "internal", Type: "internal", path: "/data/media/0", device: "internal", main: easy == "", Selectable: true})
	for _, line := range strings.Split(string(table), "\n") {
		before, after, ok := strings.Cut(line, " - ")
		if !ok {
			continue
		}
		f, z := strings.Fields(before), strings.Fields(after)
		if len(f) < 6 || len(z) < 2 || f[3] != "/" {
			continue
		}
		c := mountCard{path: f[4], device: f[2], Type: "other"}
		c.ID = filepath.Base(c.path)
		if !mountUUID.MatchString(c.ID) && !transientVolume.MatchString(c.ID) || strings.EqualFold(c.ID, "internal") {
			continue
		}
		if direct != "" && c.path == direct && strings.HasPrefix(z[1], "/dev/block/mmcblk") {
			c.main = true
		} else {
			match := mountPublic.FindStringSubmatch(z[1])
			if filepath.Dir(c.path) != "/mnt/media_rw" || match == nil {
				continue
			}
			// A userspace NTFS mount has an anonymous major:minor. Check
			// the block node named by the mount, never a guessed slot.
			dev := match[1] + ":" + match[2]
			if dev != f[2] {
				var st syscall.Stat_t
				if z[0] != "fuseblk" || syscall.Stat(z[1], &st) != nil || st.Mode&syscall.S_IFMT != syscall.S_IFBLK {
					continue
				}
				n := uint64(st.Rdev)
				if fmt.Sprintf("%d:%d", (n>>8)&4095, (n&255)|((n>>12)&0xfffff00)) != dev {
					continue
				}
				c.device = dev
			}
			c.main = z[1] == "/dev/block/vold/"+easy
		}
		id, e := strconv.ParseUint(f[0], 10, 64)
		if e != nil || id == 0 {
			continue
		}
		key := strings.ToLower(c.ID)
		if old := volumes[key]; old != "" && old != c.device {
			duplicate[key] = true
		}
		volumes[key] = c.device
		c.mount = id
		c.Selectable = !strings.HasPrefix(c.ID, "public:")
		link, _ := os.Readlink(filepath.Join(sys, "dev/block", c.device))
		if bits := mountMMC.FindStringSubmatch(filepath.Base(link)); bits != nil {
			c.disk = bits[1]
			c.part, _ = strconv.Atoi(bits[3])
			typ, _ := os.ReadFile(filepath.Join(sys, "block", c.disk, "device/type"))
			if strings.TrimSpace(string(typ)) == "SD" {
				c.Type = "sd"
			}
		} else if strings.Contains(link, "/usb") {
			c.Type = "usb"
		}
		add(c)
	}
	for i, c := range cards {
		if duplicate[strings.ToLower(c.ID)] {
			cards[i].ambiguous = true
			cards[i].Selectable = false
			// A 1:1 copy mounted over the games card takes its place, as for every Android app.
			cards[i].main = c.main || c.path == covered
		}
	}
	sort.Slice(cards, func(i, j int) bool { return cards[i].ID < cards[j].ID })
	return cards
}

func mountLookup(cards []mountCard, id string) (mountCard, string) {
	if !mountUUID.MatchString(id) {
		return mountCard{}, "invalid_card"
	}
	var found mountCard
	for _, c := range cards {
		if !c.Available || !strings.EqualFold(id, c.ID) {
			continue
		}
		if c.ambiguous || found.Available {
			return mountCard{}, "ambiguous_card"
		}
		found = c
	}
	if !found.Available {
		return found, "missing_card"
	}
	if !found.Selectable {
		return found, "invalid_card"
	}
	return found, ""
}

// The rules for one run of a native port: the card that holds the port is its /roms, unless the main one has it too or
// the user has set /roms.
func mountPortRules(cards []mountCard, rules []mountRule, port string) []mountRule {
	if port == "" || strings.ContainsAny(port, "/\\\x00") || usedExplicit(rules, "/roms") {
		return rules
	}
	r := mountPlan(cards, rules)
	if r.Status != "ok" {
		return rules
	}
	for i, v := range r.Views {
		if !mountRoot(v.Target) {
			continue
		}
		s, err := os.Stat(filepath.Join(v.card.path, v.Folder, "ports", port+".sh"))
		if err != nil || !s.Mode().IsRegular() {
			continue
		}
		if i == 0 {
			return rules
		}
		roms := mountRule{ID: v.ID, Folder: v.Folder, Target: "/roms"}
		if all := append(append([]mountRule{}, rules...), roms); mountPlan(cards, all).Status == "ok" {
			return all
		}
		// a folder of this same card inside /roms would be a mount into itself: not in this run
		rest := []mountRule{}
		for _, row := range rules {
			if !strings.EqualFold(row.ID, v.ID) || !mountUnder(row.Target, "/roms") {
				rest = append(rest, row)
			}
		}
		if rest = append(rest, roms); mountPlan(cards, rest).Status == "ok" {
			return rest
		}
		return []mountRule{roms}
	}
	return rules
}

func mountPlan(cards []mountCard, rules []mountRule) mountReply {
	r := mountReply{Version: 1, Status: "ok", Cards: append([]mountCard{}, cards...), Rules: rules, Views: []mountView{}, Issues: []mountIssue{}, Folders: []string{}}
	if len(rules) > 32 {
		r.issue(mountView{}, "too_many")
		return r
	}
	for i, c := range cards {
		if _, why := mountLookup(cards, c.ID); why != "" {
			r.Cards[i].Selectable = false
		}
	}
	var roots, children []mountView
	used := map[string]bool{}
	explicit := map[string]bool{}
	for i, row := range rules {
		v := mountView{mountRule: row, Row: i + 1}
		key := strings.ToLower(row.Target)
		if !mountTargetOK(row.Target) {
			r.issue(v, "unsafe_target")
			continue
		}
		if used[key] {
			r.issue(v, "duplicate_target")
			continue
		}
		clash := false
		for old := range used {
			if mountUnder(key, old) && !mountRoot(old) || mountUnder(old, key) && !mountRoot(key) {
				clash = true
			}
		}
		if clash {
			r.issue(v, "overlap")
			continue
		}
		used[key] = true
		if !mountPathOK(row.Folder) {
			r.issue(v, "invalid_folder")
			continue
		}
		c, why := mountLookup(cards, row.ID)
		if why != "" {
			if why == "missing_card" {
				missing := true
				for _, cur := range r.Cards {
					if strings.EqualFold(cur.ID, row.ID) {
						missing = false
					}
				}
				if missing {
					r.Cards = append(r.Cards, mountCard{ID: row.ID, Label: row.ID, Type: "other"})
				}
			}
			r.issue(v, why)
			continue
		}
		v.card = c
		if mountRoot(row.Target) {
			roots = append(roots, v)
			explicit[c.device] = true
		} else {
			children = append(children, v)
		}
	}
	var primary, second mountCard
	for _, c := range cards {
		if c.main {
			primary = c
		}
	}
	for _, c := range cards {
		if c.Type != "sd" || c.main || c.disk == primary.disk {
			continue
		}
		if !second.Available || c.disk < second.disk || c.disk == second.disk && mountBetter(c, second) {
			second = c
		}
	}
	add := func(c mountCard, target string) {
		folder := ""
		if !c.main {
			folder = mountGames(c)
		}
		roots = append(roots, mountView{mountRule: mountRule{ID: c.ID, Folder: folder, Target: target}, card: c, Automatic: true})
		used[target] = true
	}
	if !used["/roms"] {
		if !primary.Available {
			r.issue(mountView{mountRule: mountRule{Target: "/roms"}}, "storage_unavailable")
		} else {
			add(primary, "/roms")
		}
	}
	if !used["/roms2"] && second.Available {
		add(second, "/roms2")
	}
	n := 3
	for _, c := range cards {
		if c.ID == "internal" || c.main && !usedExplicit(rules, "/roms") || explicit[c.device] || c.device == second.device && !usedExplicit(rules, "/roms2") {
			continue
		}
		for n <= 99 && used["/roms"+strconv.Itoa(n)] {
			n++
		}
		if n > 99 {
			break
		}
		add(c, "/roms"+strconv.Itoa(n))
	}
	sort.SliceStable(roots, func(i, j int) bool {
		a, b := roots[i].Target, roots[j].Target
		if len(a) != len(b) {
			return len(a) < len(b)
		}
		return a < b
	})
	parents := map[string]mountView{}
	for _, v := range append(roots, children...) {
		ident, e := mountInspect(v.card, v.Folder)
		if e != nil {
			r.issue(v, "missing_folder")
			continue
		}
		v.source = ident
		base, child, _ := strings.Cut(v.Target[1:], "/")
		if mountRoot(v.Target) {
			parents[v.Target] = v
		} else if mountNumbered.MatchString(base) {
			parent, ok := parents["/"+base]
			if !ok {
				r.issue(v, "missing_parent")
				continue
			}
			rel := filepath.Join(parent.Folder, child)
			dest, err := mountInspect(parent.card, rel)
			if err != nil {
				r.issue(v, "missing_target")
				continue
			}
			if dest == ident || parent.card.device == v.card.device && (v.Folder == "" || mountUnder(strings.ToLower(rel), strings.ToLower(v.Folder)) || mountUnder(strings.ToLower(v.Folder), strings.ToLower(rel))) {
				r.issue(v, "recursive_bind")
				continue
			}
		}
		if v.Target == "/roms2" {
			v.Alias = "/mnt/sdcard/ROMS"
		}
		if v.Target == "/roms" {
			v.Alias = "/mnt/sdcard/ROMS"
			if used["/roms2"] {
				v.Alias = "/userdata/ROMS/andr36oid"
			}
		}
		r.Views = append(r.Views, v)
	}
	return r
}

// A card that ran another system has its boot partition first: /roms2 is the partition with the games, so the largest
// that isn't that system itself.
func mountBetter(c, than mountCard) bool {
	if a, b := mountIsSystem(c), mountIsSystem(than); a != b {
		return b
	}
	if c.Capacity != than.Capacity {
		return c.Capacity > than.Capacity
	}
	return c.part < than.part
}
func mountIsSystem(c mountCard) bool {
	_, etc := mountInspect(c, "etc")
	_, bin := mountInspect(c, "usr/bin")
	return etc == nil && bin == nil
}

// ROCKNIX keeps the systems' folders in "roms". Used only when none of the usual ones is at the top of the card.
func mountGames(c mountCard) string {
	f, _, e := mountOpen(c.path, "", c.mount, false)
	if e != nil || mountIsSystem(c) {
		return ""
	}
	defer f.Close()
	names, _ := f.Readdirnames(-1)
	sort.Strings(names)
	found := ""
	for _, name := range names {
		switch strings.ToLower(name) {
		case "gb", "gbc", "gba", "nes", "snes", "n64", "nds", "psx", "psp", "genesis", "megadrive", "mastersystem", "arcade", "mame", "fbneo":
			return ""
		case "roms":
			if _, e := mountInspect(c, name); e == nil && found == "" {
				found = name
			}
		}
	}
	return found
}
func usedExplicit(rows []mountRule, path string) bool {
	for _, row := range rows {
		if row.Target == path {
			return true
		}
	}
	return false
}

func (r *mountReply) folders(id, path string) {
	v := mountView{mountRule: mountRule{ID: id, Folder: path}}
	c, why := mountLookup(r.Cards, id)
	if why != "" {
		r.issue(v, why)
		return
	}
	if !mountPathOK(path) {
		r.issue(v, "invalid_folder")
		return
	}
	f, _, err := mountOpen(c.path, path, c.mount, false)
	if err != nil {
		r.issue(v, "missing_folder")
		return
	}
	defer f.Close()
	names, e := f.Readdirnames(-1)
	if e != nil {
		r.issue(v, "io")
		return
	}
	for _, name := range names {
		if !mountPathOK(name) {
			continue
		}
		if _, e := mountInspect(c, filepath.Join(path, name)); e == nil {
			r.Folders = append(r.Folders, name)
		}
	}
	sort.Strings(r.Folders)
}
