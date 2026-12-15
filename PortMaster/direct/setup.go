package main

import (
	"bytes"
	"errors"
	"io"
	"os"
	"path/filepath"
)

// Readiness belongs to a fully staged generation. Preserve the old publication
// order and fsync guarantees, but never rewrite unchanged warm-start records.
func setupPublish(args []string, input io.Reader) error {
	if len(args) != 5 || !descriptorID.MatchString(args[2]) || !descriptorID.MatchString(args[3]) {
		return errors.New("invalid setup publication")
	}
	version, e := io.ReadAll(io.LimitReader(input, 16385))
	if e != nil {
		return e
	}
	if len(version) > 16384 {
		return errors.New("setup version record too large")
	}
	state, control := args[0], args[1]
	key := args[2] + "-" + args[3] + "-native1"
	if e = setupWrite(filepath.Join(control, "ready", key), []byte(args[4]+"\n"), 0600); e != nil {
		return e
	}
	if e = setupWrite(filepath.Join(control, "versions", key), version, 0600); e != nil {
		return e
	}
	return setupWrite(filepath.Join(state, "version.txt"), version, 0644)
}
func setupWrite(path string, data []byte, mode os.FileMode) error {
	if s, e := os.Lstat(path); e == nil && s.Mode().IsRegular() && s.Size() == int64(len(data)) {
		if old, e := os.ReadFile(path); e == nil && bytes.Equal(old, data) {
			if s.Mode().Perm() != mode {
				return os.Chmod(path, mode)
			}
			return nil
		}
	}
	if e := os.MkdirAll(filepath.Dir(path), 0700); e != nil {
		return e
	}
	f, e := os.CreateTemp(filepath.Dir(path), ".setup-")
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
	c := f.Close()
	if e == nil {
		e = c
	}
	if e != nil {
		return e
	}
	if e = os.Rename(f.Name(), path); e != nil {
		return e
	}
	d, e := os.Open(filepath.Dir(path))
	if e != nil {
		return e
	}
	defer d.Close()
	return d.Sync()
}
