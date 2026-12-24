package main

import (
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
)

func mustMount(t *testing.T, e error) {
	t.Helper()
	if e != nil {
		t.Fatal(e)
	}
}
func mountTestFixture(t *testing.T) (string, []mountCard) {
	t.Helper()
	base, e := os.MkdirTemp(os.Getenv("MOUNT_TEST_DIR"), "plan.")
	mustMount(t, e)
	cards := []mountCard{
		{ID: "A-USB", Type: "usb", device: "8:1"},
		{ID: "B-SD", Type: "sd", disk: "mmcblk1", part: 3, device: "179:35"},
		{ID: "D-MAIN", Type: "sd", disk: "mmcblk0", part: 7, main: true, device: "179:7"},
		{ID: "E-OTHER", Type: "sd", disk: "mmcblk0", part: 1, device: "179:1"},
		{ID: "Z-SD", Type: "sd", disk: "mmcblk1", part: 1, device: "179:33", ReadOnly: true},
	}
	for i := range cards {
		c := &cards[i]
		c.path = base + "/" + c.ID
		c.Available = true
		c.Selectable = true
		for _, dir := range []string{"Games Here/gba", "RPG", "other", "ports"} {
			mustMount(t, os.MkdirAll(c.path+"/"+dir, 0755))
		}
		mustMount(t, os.Symlink("other", c.path+"/link"))
		mustMount(t, os.WriteFile(c.path+"/RPG/title", []byte(c.ID), 0644))
		id, e := mountInspect(*c, "")
		mustMount(t, e)
		c.mount = id.Mount
	}
	return base, cards
}
func TestMountPlan(t *testing.T) {
	_, cards := mountTestFixture(t)
	r := mountPlan(cards, nil)
	if r.Status != "ok" || r.Views[0].ID != "D-MAIN" || r.Views[1].ID != "Z-SD" || r.Views[2].ID != "A-USB" {
		t.Fatal(r)
	}
	if !r.Views[1].card.ReadOnly {
		t.Fatal("read-only")
	}
	only := []mountCard{cards[0], cards[2], cards[3]}
	r = mountPlan(only, nil)
	if r.Views[1].Target != "/roms3" || r.Views[0].Alias != "/mnt/sdcard/ROMS" {
		t.Fatal(r)
	}
	primary := mountRule{"Z-SD", "Games Here", "/roms"}
	r = mountPlan(cards, []mountRule{primary})
	if r.Status != "ok" || r.Views[1].Target != "/roms2" || r.Views[1].ID != "Z-SD" {
		t.Fatal(r)
	}
	r = mountPlan(cards, []mountRule{primary, {"A-USB", "", "/roms2"}, {"D-MAIN", "RPG", "/roms/gba"}, {"D-MAIN", "other", "/mnt/Shared Game"}})
	if r.Status != "ok" || r.Views[1].ID != "A-USB" {
		t.Fatal(r)
	}
	for _, s := range []string{"/", "/etc", "/proc", "/opt/system", "/home/ark/a", "/roms1", "/roms0", "/roms100", "/roms01", "/mnt", "/storage", "/mnt/sdcard/ROMS", "/mnt/usbdrive", "/roms/themes", "/roms/.andr36oid-content", "/roms/TOOLS", "/roms/ports/pm", "/mnt//a", "/roms/a/..", "/mnt/a\tb", "/storage/emulated/0", "/mnt/abc/", "/romsXYZ", "/roms/pico-8/carts"} {
		if mountTargetOK(s) {
			t.Fatal(s)
		}
	}
	for _, s := range []string{"/roms99", "/roms/gba", "/mnt/Arcade", "/storage/別", "/media/Game Files"} {
		if !mountTargetOK(s) {
			t.Fatal(s)
		}
	}
	bad := func(reason string, rows ...mountRule) {
		t.Helper()
		r := mountPlan(cards, rows)
		if r.Status != "invalid" || r.Issues[0].Reason != reason || r.Issues[0].Row != len(rows) {
			t.Fatal(reason, r.Issues)
		}
	}
	bad("missing_card", mountRule{"absent", "", "/roms"})
	bad("invalid_folder", mountRule{"Z-SD", "../b", "/roms"})
	bad("missing_folder", mountRule{"Z-SD", "link", "/roms"})
	bad("duplicate_target", primary, primary)
	bad("overlap", mountRule{"Z-SD", "", "/mnt/a"}, mountRule{"Z-SD", "", "/mnt/a/b"})
	bad("missing_parent", mountRule{"Z-SD", "", "/roms93/gba"})
	bad("missing_target", mountRule{"Z-SD", "", "/roms/nonexistent"})
	bad("recursive_bind", primary, mountRule{"Z-SD", "Games Here", "/roms/gba"})
	cards[0].ID = "z-sd"
	bad("ambiguous_card", primary)
	cards[0].ID = "usb"
	cards[4].ID = "reformatted"
	bad("missing_card", primary)
	cards[4].ID = "Z-SD"
	cards[4].disk = "mmcblk0"
	if got := mountPlan(cards, []mountRule{primary}); got.Views[0].ID != "Z-SD" {
		t.Fatal("slot-dependent")
	}
}

// The R36XX's second card is an old ArkOS card (2026-12-21): its 110 MB BOOT partition became /roms2 and the games /roms3.
func TestSecondCardIsItsGames(t *testing.T) {
	base, cards := mountTestFixture(t)
	boot := &cards[4]
	games := &cards[1]
	boot.Capacity, games.Capacity = 115<<20, 40<<30
	system := mountCard{ID: "C-ROOT", Type: "sd", disk: "mmcblk1", part: 2, device: "179:34", path: base + "/C-ROOT", Available: true, Selectable: true, Capacity: 60 << 30}
	mustMount(t, os.MkdirAll(system.path+"/usr/bin", 0755))
	mustMount(t, os.MkdirAll(system.path+"/etc", 0755))
	id, e := mountInspect(system, "")
	mustMount(t, e)
	system.mount = id.Mount
	cards = append(cards, system)
	second := func() mountView {
		t.Helper()
		r := mountPlan(cards, nil)
		if r.Status != "ok" || r.Views[1].Target != "/roms2" {
			t.Fatal(r)
		}
		return r.Views[1]
	}
	if v := second(); v.ID != "B-SD" || v.Folder != "" {
		t.Fatal("the games partition, not BOOT or the old system", v)
	}
	// ROCKNIX keeps the systems in a "roms" folder (Discussion 32)
	games = &cards[1]
	mustMount(t, os.MkdirAll(games.path+"/ROMS/gba", 0755))
	if v := second(); v.Folder != "ROMS" {
		t.Fatal("systems in a roms folder", v)
	}
	mustMount(t, os.MkdirAll(games.path+"/snes", 0755))
	if v := second(); v.Folder != "" {
		t.Fatal("systems at the top come first", v)
	}
}

// The boot partition of a second card mounts first; the games follow after their check.
// Native PortMaster has one games card per run: the one the chosen port is on (R36XX, 2026-12-21: a port on the second card
// gave a black screen and nothing else).
func TestPortPicksItsCard(t *testing.T) {
	_, cards := mountTestFixture(t)
	put := func(i int, name string) {
		mustMount(t, os.WriteFile(cards[i].path+"/ports/"+name+".sh", nil, 0644))
	}
	games := func(rules []mountRule, port string) string {
		r := mountPlan(cards, mountPortRules(cards, rules, port))
		if r.Status != "ok" {
			t.Fatal(port, r.Issues)
		}
		return r.Views[0].ID
	}
	put(4, "Second")
	put(2, "Both")
	put(4, "Both")
	for port, want := range map[string]string{"Second": "Z-SD", "Both": "D-MAIN", "Nowhere": "D-MAIN", "PM": "D-MAIN", "": "D-MAIN", "../ports/Second": "D-MAIN"} {
		if got := games(nil, port); got != want {
			t.Fatal(port, got)
		}
	}
	// the main card is still there, and what the user set for /roms stays
	r := mountPlan(cards, mountPortRules(cards, nil, "Second"))
	found := false
	for _, v := range r.Views {
		found = found || v.ID == "D-MAIN"
	}
	if !found {
		t.Fatal(r.Views)
	}
	// a folder of that same card inside /roms would be a mount into itself: left out for the run, others stay
	for _, dir := range []string{cards[2].path + "/gba", cards[2].path + "/snes", cards[4].path + "/gba", cards[4].path + "/snes"} {
		mustMount(t, os.MkdirAll(dir, 0755))
	}
	own := []mountRule{{"Z-SD", "gba", "/roms/gba"}, {"A-USB", "RPG", "/roms/snes"}}
	if got := games(own, "Second"); got != "Z-SD" {
		t.Fatal(got)
	}
	if got := mountPortRules(cards, own, "Second"); len(got) != 2 || got[0].Target != "/roms/snes" {
		t.Fatal(got)
	}
	if got := games([]mountRule{{"A-USB", "", "/roms"}}, "Second"); got != "A-USB" {
		t.Fatal(got)
	}
}
func TestSecondCardIsAwaited(t *testing.T) {
	sys := t.TempDir()
	for part, size := range map[string]string{"1": "229376", "2": "20971520", "3": "83886080"} {
		mustMount(t, os.MkdirAll(sys+"/block/mmcblk1/mmcblk1p"+part, 0755))
		mustMount(t, os.WriteFile(sys+"/block/mmcblk1/mmcblk1p"+part+"/size", []byte(size+"\n"), 0644))
	}
	cards := []mountCard{{Type: "sd", disk: "mmcblk0", part: 7, main: true}}
	if mountSecondReady(cards, sys) {
		t.Fatal("no second card yet")
	}
	cards = append(cards, mountCard{Type: "sd", disk: "mmcblk1", part: 1})
	if mountSecondReady(cards, sys) {
		t.Fatal("only its boot partition is in")
	}
	cards = append(cards, mountCard{Type: "sd", disk: "mmcblk1", part: 3})
	if !mountSecondReady(cards, sys) {
		t.Fatal("its largest partition is in")
	}
	whole := []mountCard{cards[0], {Type: "sd", disk: "mmcblk2"}}
	if !mountSecondReady(whole, sys) {
		t.Fatal("a card without partitions")
	}
}
func TestMountAPI(t *testing.T) {
	base, cards := mountTestFixture(t)
	token := strings.Repeat("a", 32)
	name := base + "/mounts-" + token
	row := mountRule{"B-SD", "Games Here", "/roms"}
	call := func(req mountRequest, status string) mountReply {
		t.Helper()
		req.Token = token
		req.Version = 1
		data, _ := json.Marshal(req)
		mustMount(t, mountWrite(name+".request", data, 1000))
		mustMount(t, mountAPI(base, base, token, "check", cards))
		if _, e := os.Stat(name + ".reply"); e != nil {
			mustMount(t, mountAPI(base, base, token, fmt.Sprintf("%x", sha256.Sum256(data)), cards))
		}
		b, e := os.ReadFile(name + ".reply")
		mustMount(t, e)
		mustMount(t, os.Remove(name+".reply"))
		var r mountReply
		mustMount(t, json.Unmarshal(b, &r))
		if r.Status != status || r.Token != token {
			t.Fatalf("%s wanted %s", b, status)
		}
		return r
	}
	r := call(mountRequest{Action: "read"}, "ok")
	if len(r.Views) != 5 || r.Rules == nil {
		t.Fatal(r)
	}
	list := call(mountRequest{Action: "list", ID: "A-USB"}, "ok")
	if strings.Join(list.Folders, ",") != "Games Here,RPG,other,ports" {
		t.Fatal(list)
	}
	q := mountRequest{Action: "preview", Revision: r.Revision, Rules: []mountRule{row}}
	call(q, "ok")
	q.Action = "replace"
	changed := call(q, "saved")
	call(q, "stale")
	q.Revision = changed.Revision
	q.Rules[0].Folder = "bad"
	call(q, "invalid")
	if call(mountRequest{Action: "read"}, "ok").Revision != changed.Revision {
		t.Fatal("partial save")
	}
	cards = cards[2:]
	if call(mountRequest{Action: "read"}, "invalid").Issues[0].Reason != "missing_card" {
		t.Fatal("missing")
	}
	q.Rules = []mountRule{}
	if call(q, "saved").Revision != r.Revision {
		t.Fatal("reset")
	}
	mustMount(t, mountAPI(base, base, token, "busy", cards))
	raw, _ := os.ReadFile(name + ".reply")
	if !strings.Contains(string(raw), "busy") {
		t.Fatal(string(raw))
	}
	if _, e := mountRead(name+".request", 0); e == nil {
		t.Fatal("owner")
	}
	mustMount(t, os.Symlink(name+".request", base+"/sym"))
	if _, e := mountRead(base+"/sym", 1000); e == nil {
		t.Fatal("symlink")
	}
	mustMount(t, os.Link(name+".request", base+"/hard"))
	if _, e := mountRead(base+"/hard", 1000); e == nil {
		t.Fatal("nlink")
	}
}
func TestMountBind(t *testing.T) {
	if os.Getenv("MOUNT_TEST_PRIVATE") != "yes" {
		t.Skip("requires private mount namespace")
	}
	base, cards := mountTestFixture(t)
	root := base + "/root"
	mustMount(t, os.Mkdir(root, 0755))
	mustMount(t, os.WriteFile(base+"/session.mounts", nil, 0600))
	rows := []mountRule{{"Z-SD", "Games Here", "/roms"}, {"D-MAIN", "RPG", "/roms/gba"}, {"B-SD", "RPG", "/media/My View"}}
	r := mountPlan(cards, rows)
	if r.Status != "ok" {
		t.Fatal(r.Issues)
	}
	mustMount(t, r.bind(root, base, false))
	check := func(s, id string) {
		t.Helper()
		b, e := os.ReadFile(root + s + "/title")
		mustMount(t, e)
		if string(b) != id {
			t.Fatal(s, string(b))
		}
	}
	mustMount(t, mountOwned(root, base))
	mustMount(t, syscall.Mount(cards[1].path, root+"/roms/gba", "", syscall.MS_BIND, ""))
	if mountOwned(root, base) == nil {
		t.Fatal("unowned replacement")
	}
	mustMount(t, syscall.Unmount(root+"/roms/gba", 0))
	check("/roms/gba", "D-MAIN")
	check("/media/My View", "B-SD")
	var prev mountRecord
	data, e := os.ReadFile(base + "/roms-plan.json")
	mustMount(t, e)
	mustMount(t, json.Unmarshal(data, &prev))
	if !r.record(false).matches(prev, root) {
		t.Fatal("warm mismatch")
	}
	changed := r.record(false)
	changed.Views[0].Source.Ino++
	if changed.matches(prev, root) {
		t.Fatal("replaced folder")
	}
	if _, _, e := mountOpen(root, "roms/gba", 0, false); e == nil {
		t.Fatal("crossed a mount")
	}
	unmount := func() {
		t.Helper()
		lines, e := os.ReadFile(base + "/session.mounts")
		mustMount(t, e)
		for _, s := range strings.Split(strings.TrimSpace(string(lines)), "\n") {
			if s != "" {
				if !strings.HasPrefix(s, base+"/") {
					t.Fatal(s)
				}
				mustMount(t, syscall.Unmount(s, 0))
			}
		}
		mustMount(t, os.WriteFile(base+"/session.mounts", nil, 0600))
	}
	unmount()
	bad := mountPlan(cards, append(rows, mountRule{"A-USB", "", "/mnt/link"}))
	mustMount(t, os.Mkdir(root+"/mnt", 0755))
	mustMount(t, os.Symlink(base, root+"/mnt/link"))
	if bad.bind(root, base, false) == nil {
		t.Fatal("followed target link")
	}
	unmount()
	f, e := os.ReadFile(base + "/session.mounts")
	mustMount(t, e)
	mustMount(t, mountWrite(base+"/games.plan", r.record(true).bytes(), -1))
	mustMount(t, r.bind(root, base, true))
	check("/roms/gba", "D-MAIN")
	if x, _ := os.ReadFile(base + "/session.mounts"); string(x) != string(f) {
		t.Fatal("PMN polluted broker journal")
	}
	for j := len(r.Views) - 1; j >= 0; j-- {
		mustMount(t, syscall.Unmount(root+r.Views[j].Target, 0))
	}
	if _, e := os.Lstat(filepath.Join(root, "roms/gba")); !os.IsNotExist(e) {
		t.Fatal(e)
	}
}

func TestMountLists(t *testing.T) {
	base, cards := mountTestFixture(t)
	s := settler{roms: map[string]string{"/roms": cards[2].path + "/Games Here", "/roms/gba": cards[0].path + "/RPG"}}
	if s.cardFolder("/roms/gba") != cards[0].path+"/RPG" {
		t.Fatal("hidden parent")
	}
	if listRelative("/roms3/gba/title.zip", "/roms3/gba") != "title.zip" || listRelative("/roms3/gba/title.zip", "/roms2/gba") != "" {
		t.Fatal("numbered root")
	}
	if collectionCardID("/mnt/media_rw/C-1/Games Here") != "card:volume/C-1" {
		t.Fatal("folder instead of card ID")
	}
	m := map[string]string{"/roms": "card:volume/D", "@/roms": "Games Here", "/roms/gba": "card:volume/A", "@/roms/gba": "RPG"}
	p := collectionPeer{mapping: m}
	for _, test := range [][3]string{{"/roms/gba/a.gba", "card:volume/A", "RPG/a.gba"}, {"/roms/nes/a.nes", "card:volume/D", "Games Here/nes/a.nes"}} {
		card, rel := collectionTranslate(m, test[0])
		if card != test[1] || rel != test[2] || p.cardLine(card, rel) != test[0] {
			t.Fatal(base, card, rel)
		}
	}
	if p.cardLine("card:volume/D", "Games Here/gba/a.gba") != "" {
		t.Fatal("shadowed game")
	}
}

func TestMountHolders(t *testing.T) {
	base, cards := mountTestFixture(t)
	proc := base + "/proc"
	put := func(path, s string) {
		mustMount(t, os.MkdirAll(filepath.Dir(proc+path), 0755))
		mustMount(t, os.WriteFile(proc+path, []byte(s), 0600))
	}
	put("/self/mountinfo", "123 1 8:1 / /data/local/tmp/darkfull/roms2 rw - fake dev rw\n")
	put("/200/fdinfo/8", "pos:  1\nmnt_id:\t123\n")
	put("/200/fdinfo/3", "mnt_id:\t1\n")
	put("/201/mountinfo", "913 1 8:1 / /roms2 rw - fake dev rw\n")
	mustMount(t, os.MkdirAll(proc+"/201/ns", 0755))
	mustMount(t, os.Symlink("mnt:[9]", proc+"/201/ns/mnt"))
	original := os.Stdout
	rd, wr, e := os.Pipe()
	mustMount(t, e)
	os.Stdout = wr
	e = mountHolders(proc, "mnt:[9]", cards[0].path)
	os.Stdout = original
	mustMount(t, e)
	mustMount(t, wr.Close())
	data, e := io.ReadAll(rd)
	mustMount(t, e)
	rd.Close()
	for _, match := range []string{"mount id=123", "pid=200 mount_id=123", "pid=201 namespace=mnt:[9]", "mount id=913"} {
		if !strings.Contains(string(data), match) {
			t.Fatal(match, string(data))
		}
	}
}
