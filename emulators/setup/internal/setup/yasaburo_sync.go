package setup

import (
	"context"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"

	"andr36oid/gcsetup/internal/djsync"
)

const yasaburoSyncStage = "/data/misc/yasaburo-sync"

// Physical-data access is held until the owner explicitly reviews this feature.
const yasaburoSyncReviewed = false

var errSyncReview = errors.New("library sync is disabled outside test VMs pending review")

func (s *Setup) yasaburoSyncAllowed() bool {
	return yasaburoSyncReviewed || s.Props.Get("ro.boot.andr36oid_vm") == "1"
}

func (s *Setup) yasaburoBroker() (*djsync.Broker, error) {
	if !s.yasaburoSyncAllowed() {
		return nil, errSyncReview
	}
	sqlite := s.sqlite()
	if !filepath.IsAbs(sqlite) {
		var err error
		sqlite, err = exec.LookPath(sqlite)
		if err != nil {
			return nil, err
		}
	}
	return djsync.New(djsync.Config{AppData: s.AppData, State: s.state("yasaburo-sync"), Stage: yasaburoSyncStage, SQLite: sqlite,
		PrepareWrite: s.yasaburoPrepareWrite, StillStopped: func() bool { running, err := s.yasaburoDJRunning(); return err == nil && !running }, Log: s.Log, Now: s.Now})
}

func (s *Setup) SyncYasaburo() {
	b, err := s.yasaburoBroker()
	if err != nil {
		s.Log("frontend sync helper is unavailable")
		return
	}
	if err = b.Handle(); err != nil {
		s.Log("frontend sync could not finish")
		_ = b.Publish(djsync.Reply{Status: "error", Detail: "Library sync could not finish"})
	}
}

// Recovery is a single stat on ordinary boots and precedes system_server/HOME.
func (s *Setup) RecoverYasaburoSync() {
	if _, err := os.Lstat(s.state("yasaburo-sync/pending.json")); os.IsNotExist(err) {
		return
	}
	b, err := s.yasaburoBroker()
	if err == nil {
		err = b.Recover()
	}
	if err != nil {
		s.Log("frontend sync recovery is held")
	}
}

// The app cannot request this. It is an explicit root-only restore-last job.
func (s *Setup) RestoreYasaburoSync() {
	b, err := s.yasaburoBroker()
	if err != nil {
		s.Log("frontend restore is unavailable")
		return
	}
	data, err := os.ReadFile(s.state("yasaburo-sync/last-applied.json"))
	if err != nil {
		s.Log("frontend restore is unavailable")
		return
	}
	var last djsync.Reply
	if err = json.Unmarshal(data, &last); err == nil {
		err = b.RestoreBackup(last.Backup)
	}
	if err != nil {
		s.Log("frontend restore is held")
	} else {
		s.Log("frontend backup restored: %s", last.Backup)
	}
}

// Include colon-suffixed and isolated children, rather than pidof's main name only.
func djProcesses(proc string, uid uint32) (bool, error) {
	entries, err := os.ReadDir(proc)
	if err != nil {
		return false, err
	}
	for _, entry := range entries {
		if _, err = strconv.Atoi(entry.Name()); err != nil {
			continue
		}
		base := filepath.Join(proc, entry.Name())
		status, e := os.ReadFile(base + "/status")
		if os.IsNotExist(e) {
			continue
		}
		if e != nil {
			return false, e
		}
		for _, line := range strings.Split(string(status), "\n") {
			if !strings.HasPrefix(line, "Uid:") {
				continue
			}
			for _, field := range strings.Fields(line)[1:] {
				v, _ := strconv.ParseUint(field, 10, 32)
				if uint32(v) == uid {
					return true, nil
				}
			}
		}
		command, e := os.ReadFile(base + "/cmdline")
		if os.IsNotExist(e) {
			continue
		}
		if e != nil {
			return false, e
		}
		name := strings.SplitN(string(command), "\x00", 2)[0]
		if name == djPkg || strings.HasPrefix(name, djPkg+":") {
			return true, nil
		}
	}
	return false, nil
}

func (s *Setup) yasaburoDJRunning() (bool, error) {
	st, err := os.Lstat(s.djData())
	if err != nil {
		return false, err
	}
	if !st.IsDir() || st.Mode()&os.ModeSymlink != 0 {
		return false, fmt.Errorf("unsafe launcher data directory")
	}
	return djProcesses("/proc", st.Sys().(*syscall.Stat_t).Uid)
}

func resolvedPackage(out string) string {
	for _, line := range strings.Split(out, "\n") {
		fields := strings.Fields(strings.TrimSpace(line))
		if len(fields) == 1 && strings.Contains(fields[0], "/") {
			return strings.SplitN(fields[0], "/", 2)[0]
		}
	}
	return ""
}

func resumedPackage(out string) string {
	for _, line := range strings.Split(out, "\n") {
		if !strings.Contains(line, "mResumedActivity") && !strings.Contains(line, "topResumedActivity") && !strings.Contains(line, "mFocusedActivity") {
			continue
		}
		for _, field := range strings.Fields(line) {
			if strings.Contains(field, "/") {
				field = strings.Trim(field, "{},")
				return strings.SplitN(field, "/", 2)[0]
			}
		}
	}
	return ""
}

func mayStopDJ(home, front string) bool {
	return home != "" && front != "" && home != "android" && home != djPkg && front != djPkg
}

func (s *Setup) yasaburoPrepareWrite() (bool, error) {
	running, err := s.yasaburoDJRunning()
	if err != nil {
		return false, err
	}
	if !running {
		return true, nil
	}
	home, err := s.R.Run("/system/bin/cmd", "package", "resolve-activity", "--brief", "--user", "0", "-a", "android.intent.action.MAIN", "-c", "android.intent.category.HOME")
	if err != nil {
		return false, err
	}
	front, err := s.R.Run("/system/bin/dumpsys", "activity", "activities")
	if err != nil {
		return false, err
	}
	if !mayStopDJ(resolvedPackage(home), resumedPackage(front)) {
		return false, nil
	}
	// Only a non-HOME app in the background may be stopped. Never navigate HOME.
	if _, err = s.R.Run("/system/bin/am", "force-stop", "--user", "0", djPkg); err != nil {
		return false, err
	}
	running, err = s.yasaburoDJRunning()
	return !running, err
}

// Notifications only enqueue the existing serialized setup worker. Database work
// never runs on this watch loop. The timer is used only for queued retries or
// directory replacement, not a repeated library scan while idle.
func (s *Setup) WatchYasaburoSync(ctx context.Context, request func()) {
	if !s.yasaburoSyncAllowed() {
		s.Log("Library sync is disabled pending review")
		return
	}
	fd, err := syscall.InotifyInit1(syscall.IN_CLOEXEC | syscall.IN_NONBLOCK)
	if err != nil {
		s.Log("frontend notifications: %v", err)
		return
	}
	file := os.NewFile(uintptr(fd), "frontend-sync-notifications")
	defer file.Close()
	events := make(chan []byte, 8)
	go func() {
		buf := make([]byte, 16384)
		for {
			n, e := file.Read(buf)
			if e != nil {
				return
			}
			event := append([]byte(nil), buf[:n]...)
			select {
			case events <- event:
			case <-ctx.Done():
				return
			}
		}
	}()
	type watchIdentity struct {
		wd       int
		dev, ino uint64
	}
	watches := map[string]watchIdentity{}
	enabled := func() bool {
		data, e := os.ReadFile(filepath.Join(yasaburoSyncStage, "requests/request.json"))
		if e != nil {
			return false
		}
		var r struct {
			Mode string `json:"mode"`
		}
		return json.Unmarshal(data, &r) == nil && (r.Mode == "read" || r.Mode == "both")
	}
	provision := func() {
		if _, e := os.Lstat(filepath.Join(yasaburoSyncStage, "requests")); e == nil {
			return
		}
		if b, e := s.yasaburoBroker(); e == nil {
			_ = b.Publish(djsync.Reply{Status: "off"})
		}
	}
	refresh := func() bool {
		changed := false
		paths := []string{filepath.Join(yasaburoSyncStage, "requests")}
		if enabled() {
			paths = append(paths, filepath.Join(s.djData(), "databases"), filepath.Join(s.djData(), "shared_prefs"))
		}
		wanted := map[string]bool{}
		for _, path := range paths {
			wanted[path] = true
		}
		for path, old := range watches {
			if !wanted[path] {
				_, _ = syscall.InotifyRmWatch(fd, uint32(old.wd))
				delete(watches, path)
			}
		}
		for _, path := range paths {
			st, e := os.Lstat(path)
			if e != nil {
				continue
			}
			if !st.IsDir() || st.Mode()&os.ModeSymlink != 0 {
				continue
			}
			stat := st.Sys().(*syscall.Stat_t)
			if old, ok := watches[path]; ok {
				if old.dev == stat.Dev && old.ino == stat.Ino {
					continue
				}
				_, _ = syscall.InotifyRmWatch(fd, uint32(old.wd))
				delete(watches, path)
			}
			// Room keeps WAL files open; waiting only for CLOSE_WRITE misses live edits.
			wd, e := syscall.InotifyAddWatch(fd, path, syscall.IN_MODIFY|syscall.IN_CLOSE_WRITE|syscall.IN_MOVED_TO|syscall.IN_CREATE|syscall.IN_DELETE|syscall.IN_MOVE_SELF|syscall.IN_DELETE_SELF)
			if e == nil {
				watches[path] = watchIdentity{wd, stat.Dev, stat.Ino}
				changed = true
			}
		}
		return changed
	}
	provision()
	refresh()
	poll := time.NewTicker(15 * time.Second)
	defer poll.Stop()
	var timer *time.Timer
	var due <-chan time.Time
	schedule := func() {
		if timer == nil {
			timer = time.NewTimer(700 * time.Millisecond)
		} else {
			if !timer.Stop() {
				select {
				case <-timer.C:
				default:
				}
			}
			timer.Reset(700 * time.Millisecond)
		}
		due = timer.C
	}
	defer func() {
		if timer != nil {
			timer.Stop()
		}
	}()
	for {
		select {
		case <-ctx.Done():
			return
		case batch := <-events:
			relevant := false
			for len(batch) >= 16 {
				wd := int(int32(binary.LittleEndian.Uint32(batch[0:4])))
				mask := binary.LittleEndian.Uint32(batch[4:8])
				length := int(binary.LittleEndian.Uint32(batch[12:16]))
				if length > len(batch)-16 {
					break
				}
				name := strings.TrimRight(string(batch[16:16+length]), "\x00")
				if mask&(syscall.IN_IGNORED|syscall.IN_DELETE_SELF|syscall.IN_MOVE_SELF) != 0 {
					for path, watch := range watches {
						if watch.wd == wd {
							delete(watches, path)
						}
					}
					relevant = true
				}
				if mask&syscall.IN_Q_OVERFLOW != 0 || syncFileEvent(name) {
					relevant = true
				}
				batch = batch[16+length:]
			}
			if relevant {
				schedule()
			}
		case <-due:
			due = nil
			request()
		case <-poll.C:
			provision()
			if refresh() && enabled() {
				schedule()
			}
			if !enabled() {
				continue
			}
			data, e := os.ReadFile(filepath.Join(yasaburoSyncStage, "state.json"))
			if e == nil {
				var reply djsync.Reply
				if json.Unmarshal(data, &reply) == nil && (reply.Status == "queued" || reply.Status == "queued_recovery" || reply.Status == "error") {
					schedule()
				}
			}
		}
	}
}

func syncFileEvent(name string) bool {
	if name == "request.json" || name == djPkg+"_preferences.xml" {
		return true
	}
	for _, base := range []string{"Daijishou.db", "Widget.db"} {
		if name == base || name == base+"-wal" || name == base+"-journal" {
			return true
		}
	}
	return false
}
