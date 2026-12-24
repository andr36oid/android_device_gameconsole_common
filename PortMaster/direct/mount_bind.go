package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"
)

type mountedView struct {
	mountRule
	Path      string
	Source    mountIdentity
	Bound     uint64
	Automatic bool
}
type mountRecord struct {
	Revision string
	Views    []mountedView
}

func (r mountReply) record(private bool) mountRecord {
	out := mountRecord{Revision: r.Revision}
	for _, v := range r.Views {
		id := v.source
		if private {
			id.Mount = 0
		} // unshare gives the same filesystem a new mount ID
		out.Views = append(out.Views, mountedView{v.mountRule, filepath.Join(v.card.path, v.Folder), id, 0, v.Automatic})
	}
	return out
}
func (r mountRecord) bytes() []byte { b, _ := json.Marshal(r); return b }
func (r mountRecord) matches(prev mountRecord, root string) bool {
	if len(prev.Views) != len(r.Views) || r.Revision != prev.Revision {
		return false
	}
	for i, saved := range prev.Views {
		key := saved
		key.Bound = 0
		if key != r.Views[i] {
			return false
		}
		if root != "" {
			id, err := mountInspect(mountCard{path: root + saved.Target, mount: saved.Bound}, "")
			if saved.Bound == 0 || err != nil || id.Dev != saved.Source.Dev || id.Ino != saved.Source.Ino {
				return false
			}
		}
	}
	return true
}

// again finds the view's card and folder as they are mounted now, "" when they are out. The games card has to be there.
func (v mountedView) again(cards []mountCard) (string, error) {
	games := v.Target == "/roms"
	for _, c := range cards {
		if !strings.EqualFold(c.ID, v.ID) || games && v.Automatic && !c.main {
			continue
		}
		id, err := mountInspect(c, v.Folder)
		if err != nil {
			break
		}
		// Never a look-alike. Of two cards with the same volume number the slot in the plan tells. Without a number only
		// the main one is known: it is on the disk this plan is on.
		if c.ambiguous && id.Dev != v.Source.Dev || !c.Selectable && !c.main && id != v.Source {
			return "", syscall.ESTALE
		}
		return filepath.Join(c.path, v.Folder), nil
	}
	if games {
		return "", syscall.ESTALE
	}
	return "", nil
}

func mountFD(f *os.File) string { return fmt.Sprintf("/proc/self/fd/%d", f.Fd()) }

func mountBindOne(root string, v mountView, bound map[string]uint64, journal func(string) error) (uint64, error) {
	src, s, err := mountOpen(v.card.path, v.Folder, v.card.mount, false)
	if err != nil {
		return 0, err
	}
	defer src.Close()
	if s != v.source {
		return 0, syscall.ESTALE
	}
	base, sub, _ := strings.Cut(v.Target[1:], "/")
	var dst *os.File
	var d mountIdentity
	if mountNumbered.MatchString(base) && sub != "" {
		parent := "/" + base
		if bound[parent] == 0 {
			return 0, syscall.ESTALE
		}
		dst, d, err = mountOpen(root+parent, sub, bound[parent], false)
	} else {
		dst, d, err = mountOpen(root, v.Target[1:], 0, true)
	}
	if err != nil {
		return 0, err
	}
	defer dst.Close()
	if d.Dev == s.Dev && d.Ino == s.Ino {
		return 0, syscall.ELOOP
	}
	path := root + v.Target
	if err = journal(path); err != nil {
		return 0, err
	}
	if err = syscall.Mount(mountFD(src), mountFD(dst), "", syscall.MS_BIND, ""); err != nil {
		return 0, err
	}
	// Reopen the new mount, not the covered directory. Do not propagate a
	// subsequent child bind back into a public Android mount.
	view, id, err := mountOpen(path, "", 0, false)
	if err != nil {
		return 0, err
	}
	defer view.Close()
	if id.Dev != s.Dev || id.Ino != s.Ino || id.Mount == d.Mount {
		return 0, syscall.ESTALE
	}
	if err = syscall.Mount("", mountFD(view), "", syscall.MS_PRIVATE, ""); err != nil {
		return 0, err
	}
	flags := uintptr(syscall.MS_BIND | syscall.MS_REMOUNT | syscall.MS_NOSUID | syscall.MS_NODEV)
	var stat syscall.Statfs_t
	if err = syscall.Fstatfs(int(src.Fd()), &stat); err != nil {
		return 0, err
	}
	flags |= uintptr(stat.Flags) & (syscall.MS_RDONLY | syscall.MS_NOATIME | syscall.MS_NODIRATIME | syscall.MS_RELATIME | syscall.MS_SYNCHRONOUS)
	if err = syscall.Mount("", mountFD(view), "", flags, ""); err != nil {
		return 0, err
	}
	return id.Mount, nil
}
func mountPrepend(path string) func(string) error {
	return func(target string) error {
		old, err := os.ReadFile(path)
		if err != nil {
			return err
		}
		return mountWrite(path, append([]byte(target+"\n"), old...), -1)
	}
}
func (r *mountReply) bind(root, state string, private bool) error {
	record := r.record(private)
	journal := mountPrepend(filepath.Join(state, "session.mounts"))
	if private {
		previous, err := os.ReadFile(filepath.Join(state, "games.plan"))
		if err != nil || !bytes.Equal(record.bytes(), previous) {
			return syscall.ESTALE
		}
		journal = func(string) error { return nil }
	}
	if !private {
		// Record source identities before the first possible bind. Each
		// destination also enters the reverse-order shell journal before
		// its syscall. A partial batch can thus be reconciled after a crash.
		if err := mountWrite(filepath.Join(state, "roms-plan.json"), record.bytes(), -1); err != nil {
			return err
		}
	}
	bound := map[string]uint64{}
	var lines strings.Builder
	for i, v := range r.Views {
		id, err := mountBindOne(root, v, bound, journal)
		if err != nil {
			r.issue(v, "mount_failed")
			return err
		}
		bound[v.Target] = id
		record.Views[i].Bound = id
		fmt.Fprintf(&lines, "%s\t%s\n", record.Views[i].Path, v.Target)
	}
	if !private {
		if err := mountWrite(filepath.Join(state, "roms-plan.json"), record.bytes(), -1); err != nil {
			return err
		}
		if err := mountWrite(filepath.Join(state, "roms-map"), []byte(lines.String()), -1); err != nil {
			return err
		}
	}
	return nil
}

// Do not unmount an unrelated replacement during recovery. Missing paths
// are expected after a partial release, or between the journal and bind.
func mountOwned(root, state string) error {
	var plan mountRecord
	b, e := os.ReadFile(filepath.Join(state, "roms-plan.json"))
	if e != nil {
		return e
	}
	if json.Unmarshal(b, &plan) != nil {
		return syscall.EINVAL
	}
	table, e := os.ReadFile("/proc/self/mountinfo")
	if e != nil {
		return e
	}
	journal, e := os.ReadFile(filepath.Join(state, "session.mounts"))
	if e != nil {
		return e
	}
	paths := map[string]bool{}
	for _, line := range strings.Split(string(table), "\n") {
		fields := strings.Fields(line)
		if len(fields) > 5 {
			paths[strings.ReplaceAll(fields[4], `\040`, " ")] = true
		}
	}
	recorded := map[string]bool{}
	for _, line := range strings.Split(string(journal), "\n") {
		recorded[line] = true
	}
	for _, v := range plan.Views {
		if !mountTargetOK(v.Target) {
			return syscall.EINVAL
		}
		path := root + v.Target
		if !recorded[path] || !paths[path] {
			continue
		}
		id, err := mountInspect(mountCard{path: path, mount: v.Bound}, "")
		if err != nil || id.Dev != v.Source.Dev || id.Ino != v.Source.Ino {
			return syscall.ESTALE
		}
	}
	return nil
}

func mountCommand(args []string) error {
	if len(args) == 0 {
		return syscall.EINVAL
	}
	cmd := args[0]
	if cmd == "holders" && len(args) == 3 {
		return mountHolders("/proc", args[1], args[2])
	}
	if cmd == "owned" && len(args) == 3 {
		return mountOwned(args[1], args[2])
	}
	var direct string
	if len(args) == 4 {
		direct = args[3]
	}
	easy := prop("sys.andr36oid.easyroms.id")
	if easy == "" && prop("sys.andr36oid.easyroms.ready") != "1" {
		if _, e := os.Stat("/sys/block/mmcblk0/mmcblk0p7"); e == nil {
			easy = "public:179,7"
		}
	}
	data, err := os.ReadFile("/proc/self/mountinfo")
	if err != nil {
		return err
	}
	cards := mountInventory(data, "/sys", easy, direct)
	if cmd == "api" && len(args) == 3 {
		return mountAPI(mountControl, mountClients, args[1], args[2], cards)
	}
	settings, rev, e := mountConfig(filepath.Join(mountControl, mountFile))
	if cmd == "early" {
		if e != nil {
			return e
		}
		for _, row := range settings.Rules {
			if row.ID != "internal" && !strings.EqualFold(row.ID, filepath.Base(direct)) {
				return syscall.ENODEV
			}
		}
		return nil
	}
	rules := settings.Rules
	if e == nil && len(args) == 3 {
		// native PortMaster: "primary" gets the port instead of a root, "private" repeats that choice
		port := filepath.Join(args[2], "games.port")
		switch cmd {
		case "primary":
			if err = mountWrite(port, []byte(args[1]), -1); err != nil {
				return err
			}
			rules = mountPortRules(cards, rules, args[1])
		case "private":
			if name, err := os.ReadFile(port); err == nil {
				rules = mountPortRules(cards, rules, string(name))
			}
		}
	}
	r := mountPlan(cards, rules)
	r.Revision = rev
	if e != nil {
		r.issue(mountView{}, "invalid_settings")
	}
	if cmd == "ready" {
		for _, issue := range r.Issues {
			if issue.Reason == "missing_card" || issue.Reason == "storage_unavailable" {
				return syscall.EAGAIN
			}
		}
		if len(args) > 1 && args[1] == "sd2" {
			// args[2] is the tries so far, a second and some work each: a card Android can't mount must not cost the full
			// wait, but one that it still checks is waited for
			waited := 0
			if len(args) > 2 {
				waited, _ = strconv.Atoi(args[2])
			}
			if !mountSecondReady(cards, "/sys") && (waited < 8 || mountChecking("/proc")) {
				return syscall.EAGAIN
			}
		}
		return nil
	}
	if cmd == "verify" && len(args) == 3 {
		var saved mountRecord
		raw, e := os.ReadFile(filepath.Join(args[2], "roms-plan.json"))
		if e != nil || json.Unmarshal(raw, &saved) != nil || r.Status != "ok" || !r.record(false).matches(saved, args[1]) {
			return syscall.ESTALE
		}
		return nil
	}
	if len(args) < 3 {
		return syscall.EINVAL
	}
	root, state := args[1], args[2]
	if r.Status == "ok" {
		switch cmd {
		case "primary":
			err = mountWrite(filepath.Join(state, "games.plan"), r.record(true).bytes(), -1)
			if err == nil {
				fmt.Println(r.record(true).Views[0].Path)
			}
		case "bind", "private":
			err = r.bind(root, state, cmd == "private")
		default:
			return syscall.EINVAL
		}
		if err == nil {
			_ = os.Remove(filepath.Join(mountControl, mountLast))
			return nil
		}
	}
	if len(r.Issues) == 0 {
		r.issue(mountView{}, "mount_failed")
	}
	issue := r.Issues[0]
	b, _ := json.Marshal(issue)
	_ = mountWrite(filepath.Join(mountControl, mountLast), b, -1)
	msg := fmt.Sprintf("Mount row %d: %s (%s/%s -> %s)", issue.Row, issue.Reason, issue.ID, issue.Folder, issue.Target)
	fmt.Fprintln(os.Stderr, msg)
	fmt.Printf("Mount row %d: %s %.40s\n", issue.Row, issue.Reason, issue.ID)
	return syscall.EINVAL
}

// The second card counts once its largest partition is in: the boot partition of an old system card mounts seconds
// before the games.
func mountSecondReady(cards []mountCard, sys string) bool {
	var main string
	in := map[string]map[int]bool{}
	for _, c := range cards {
		if c.main {
			main = c.disk
			if c.ambiguous {
				return true // the second card is a copy of it
			}
		}
	}
	for _, c := range cards {
		if !c.main && c.Type == "sd" && c.disk != main {
			if in[c.disk] == nil {
				in[c.disk] = map[int]bool{}
			}
			in[c.disk][c.part] = true
		}
	}
	for disk, parts := range in {
		largest, size := 0, int64(0)
		dirs, _ := filepath.Glob(filepath.Join(sys, "block", disk, disk+"p*"))
		for _, dir := range dirs {
			data, _ := os.ReadFile(filepath.Join(dir, "size"))
			n, _ := strconv.ParseInt(strings.TrimSpace(string(data)), 10, 64)
			part, _ := strconv.Atoi(strings.TrimPrefix(filepath.Base(dir), disk+"p"))
			if n > size {
				largest, size = part, n
			}
		}
		if largest == 0 || parts[largest] {
			return true
		}
	}
	return false
}

// mountChecking: vold checks a card right now. It takes one after the other, so the pause between two must not look
// like the end.
func mountChecking(proc string) bool {
	for try := 0; try < 4; try++ {
		if try > 0 {
			time.Sleep(500 * time.Millisecond)
		}
		running, _ := filepath.Glob(filepath.Join(proc, "[0-9]*", "comm"))
		for _, path := range running {
			name, _ := os.ReadFile(path)
			switch strings.TrimSpace(string(name)) {
			case "fsck.exfat", "fsck_msdos", "fsck.ntfs", "fsck.f2fs", "e2fsck":
				return true
			}
		}
	}
	return false
}

// Best effort, bounded by the restore script. Record PIDs and mount targets,
// never titles, command lines or the names of individual open game files.
func mountHolders(proc, guest, root string) error {
	entries, err := os.ReadDir(proc)
	if err != nil {
		return err
	}
	watch := func(path string) bool {
		return mountUnder(path, root) || mountUnder(path, "/data/local/tmp/darkfull") || mountUnder(path, "/data/local/tmp/portmaster-native/lower")
	}
	printMounts := func(pid string, private bool) map[string]bool {
		watched := map[string]bool{}
		data, _ := os.ReadFile(filepath.Join(proc, pid, "mountinfo"))
		for _, line := range strings.Split(string(data), "\n") {
			f := strings.Fields(line)
			if len(f) < 6 {
				continue
			}
			if watch(f[4]) || private && strings.HasPrefix(f[4], "/roms") {
				fmt.Printf("storage mount id=%s dev=%s target=%s ns_pid=%s\n", f[0], f[2], f[4], pid)
				watched[f[0]] = true
			}
		}
		return watched
	}
	watched := printMounts("self", false)
	printed := false
	for _, entry := range entries {
		pid := entry.Name()
		if pid == "" || strings.Trim(pid, "0123456789") != "" {
			continue
		}
		path := filepath.Join(proc, pid)
		ns, _ := os.Readlink(path + "/ns/mnt")
		if guest != "" && ns == guest {
			fmt.Printf("storage holder pid=%s namespace=%s\n", pid, ns)
			if !printed {
				printMounts(pid, true)
				printed = true
			}
			continue
		}
		for _, link := range []string{"root", "cwd"} {
			if s, e := os.Readlink(path + "/" + link); e == nil && watch(s) {
				fmt.Printf("storage holder pid=%s via=%s\n", pid, link)
			}
		}
		if len(watched) == 0 {
			continue
		}
		fds, _ := os.ReadDir(path + "/fdinfo")
		for _, fd := range fds {
			data, e := os.ReadFile(path + "/fdinfo/" + fd.Name())
			if e != nil {
				continue
			}
			_, tail, ok := strings.Cut(string(data), "mnt_id:")
			if !ok {
				continue
			}
			line, _, _ := strings.Cut(tail, "\n")
			id := strings.TrimSpace(line)
			if watched[id] {
				fmt.Printf("storage holder pid=%s mount_id=%s\n", pid, id)
				break
			}
		}
	}
	return nil
}
