package main

import (
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"time"
)

// Legacy raw-log snapshots are bounded and best effort. Structured attempts
// remain separately fsynced. Never follow a log or slot symlink or open a FIFO.
func historyBegin(state string) error {
	h := filepath.Join(state, "log-history")
	if s, e := os.Lstat(h); e == nil {
		if !s.IsDir() {
			return errors.New("unsafe history directory")
		}
	} else if !os.IsNotExist(e) {
		return e
	}
	if e := os.MkdirAll(h, 0755); e != nil {
		return e
	}
	if e := os.Chmod(state, 0755); e != nil {
		return e
	}
	if e := os.Chmod(h, 0755); e != nil {
		return e
	}
	for _, n := range []string{"1", "2", "3", ".pending"} {
		if s, e := os.Lstat(filepath.Join(h, n)); e == nil {
			if !s.IsDir() {
				return errors.New("unsafe history slot")
			}
		} else if !os.IsNotExist(e) {
			return e
		}
	}
	pending := filepath.Join(h, ".pending")
	if e := os.RemoveAll(pending); e != nil {
		return e
	}
	if e := os.Mkdir(pending, 0755); e != nil {
		return e
	}
	if e := os.Chmod(pending, 0755); e != nil {
		return e
	}
	defer os.RemoveAll(pending)
	prior := false
	for _, name := range []string{"subsystem.log", "boot.log", "session.out", "session.history"} {
		path := filepath.Join(state, name)
		s, e := os.Lstat(path)
		if os.IsNotExist(e) {
			continue
		}
		if e != nil {
			return e
		}
		if !s.Mode().IsRegular() {
			continue
		}
		prior = true
		fd, e := syscall.Open(path, syscall.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0)
		if e != nil {
			return e
		}
		f := os.NewFile(uintptr(fd), path)
		st, e := f.Stat()
		if e != nil || !st.Mode().IsRegular() {
			f.Close()
			return errors.New("unsafe history log")
		}
		limit := int64(65536)
		out := name
		if name == "session.history" {
			limit = 512
			out = "session.info"
		}
		start := st.Size() - limit
		if start < 0 {
			start = 0
		}
		data, e := io.ReadAll(io.NewSectionReader(f, start, limit))
		f.Close()
		if e != nil {
			return e
		}
		if e = os.WriteFile(filepath.Join(pending, out), data, 0644); e != nil {
			return e
		}
		if e = os.Chmod(filepath.Join(pending, out), 0644); e != nil {
			return e
		}
	}
	if prior {
		if _, e := os.Lstat(filepath.Join(pending, "session.info")); os.IsNotExist(e) {
			if e = os.WriteFile(filepath.Join(pending, "session.info"), []byte("start=unknown\nend=unknown\nresult=interrupted-or-legacy\n"), 0644); e != nil {
				return e
			}
			if e = os.Chmod(filepath.Join(pending, "session.info"), 0644); e != nil {
				return e
			}
		}
		if e := os.RemoveAll(filepath.Join(h, "3")); e != nil {
			return e
		}
		for _, pair := range [][2]string{{"2", "3"}, {"1", "2"}, {".pending", "1"}} {
			if e := os.Rename(filepath.Join(h, pair[0]), filepath.Join(h, pair[1])); e != nil && !os.IsNotExist(e) {
				return e
			}
		}
	}
	var index strings.Builder
	index.WriteString("version=1\ncurrent session.history subsystem.log boot.log session.out\n")
	for _, slot := range []string{"1", "2", "3"} {
		if s, e := os.Lstat(filepath.Join(h, slot)); e != nil || !s.IsDir() {
			continue
		}
		fmt.Fprintf(&index, "previous %s %s/session.info %s/subsystem.log %s/boot.log %s/session.out\n", slot, slot, slot, slot, slot)
		// Slot contents were copied by us. Still reject a replaced info symlink.
		info := filepath.Join(h, slot, "session.info")
		fd, e := syscall.Open(info, syscall.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0)
		if e == nil {
			f := os.NewFile(uintptr(fd), info)
			s, e := f.Stat()
			if e == nil && s.Mode().IsRegular() {
				b, _ := io.ReadAll(io.NewSectionReader(f, 0, 512))
				index.Write(b)
			}
			f.Close()
		}
		index.WriteByte('\n')
	}
	if e := historyPublish(filepath.Join(h, "index.txt"), index.String()); e != nil {
		return e
	}
	now := time.Now().UTC().Format("2006-01-02T15:04:05Z")
	if e := historyPublish(filepath.Join(state, "session.history"), "start="+now+"\nend=unknown\nresult=interrupted\n"); e != nil {
		return e
	}
	fmt.Println(now)
	return nil
}
func historyPublish(path, text string) error {
	f, e := os.CreateTemp(filepath.Dir(path), ".history-")
	if e != nil {
		return e
	}
	defer os.Remove(f.Name())
	if e = f.Chmod(0644); e == nil {
		_, e = f.WriteString(text)
	}
	closeErr := f.Close()
	if e == nil {
		e = closeErr
	}
	if e != nil {
		return e
	}
	return os.Rename(f.Name(), path)
}
