package djsync

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"syscall"
)

type fileMeta struct {
	UID     int         `json:"uid"`
	GID     int         `json:"gid"`
	Mode    os.FileMode `json:"mode"`
	Context []byte      `json:"context,omitempty"`
	SHA256  string      `json:"sha256"`
}

func regular(path string) (os.FileInfo, error) {
	st, err := os.Lstat(path)
	if err != nil {
		return nil, err
	}
	if !st.Mode().IsRegular() {
		return nil, fmt.Errorf("not a regular file: %s", path)
	}
	return st, nil
}

func directoryIdentity(path string) (int, int, []byte, error) {
	st, err := os.Lstat(path)
	if err != nil || !st.IsDir() || st.Mode()&os.ModeSymlink != 0 {
		return 0, 0, nil, errors.New("invalid app directory")
	}
	stat := st.Sys().(*syscall.Stat_t)
	var context []byte
	n, e := syscall.Getxattr(path, "security.selinux", nil)
	if e != nil && e != syscall.ENODATA && e != syscall.ENOTSUP {
		return 0, 0, nil, e
	}
	if e == nil && n > 0 {
		context = make([]byte, n)
		if _, e = syscall.Getxattr(path, "security.selinux", context); e != nil {
			return 0, 0, nil, e
		}
	}
	return int(stat.Uid), int(stat.Gid), context, nil
}

func readPlain(path string, limit int64) ([]byte, error) {
	fd, err := syscall.Open(path, syscall.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_CLOEXEC, 0)
	if err != nil {
		return nil, err
	}
	f := os.NewFile(uintptr(fd), path)
	defer f.Close()
	st, err := f.Stat()
	if err != nil {
		return nil, err
	}
	if !st.Mode().IsRegular() || st.Size() > limit {
		return nil, fmt.Errorf("invalid file size/type: %s", path)
	}
	data, err := io.ReadAll(io.LimitReader(f, limit+1))
	if int64(len(data)) > limit {
		return nil, errors.New("file exceeds limit")
	}
	return data, err
}

func metadata(path string) (fileMeta, error) {
	st, err := regular(path)
	if err != nil {
		return fileMeta{}, err
	}
	stat := st.Sys().(*syscall.Stat_t)
	m := fileMeta{UID: int(stat.Uid), GID: int(stat.Gid), Mode: st.Mode() & (os.ModePerm | os.ModeSetuid | os.ModeSetgid | os.ModeSticky)}
	n, e := syscall.Getxattr(path, "security.selinux", nil)
	if e != nil && e != syscall.ENODATA && e != syscall.ENOTSUP {
		return m, e
	}
	if e == nil && n > 0 {
		m.Context = make([]byte, n)
		if _, e = syscall.Getxattr(path, "security.selinux", m.Context); e != nil {
			return m, e
		}
	}
	f, e := os.OpenFile(path, os.O_RDONLY|syscall.O_NOFOLLOW, 0)
	if e != nil {
		return m, e
	}
	defer f.Close()
	h := sha256.New()
	if _, e = io.Copy(h, f); e != nil {
		return m, e
	}
	m.SHA256 = hex.EncodeToString(h.Sum(nil))
	return m, nil
}

func applyMeta(path string, m fileMeta) error {
	if err := os.Lchown(path, m.UID, m.GID); err != nil {
		return err
	}
	if err := os.Chmod(path, m.Mode); err != nil {
		return err
	}
	if len(m.Context) > 0 {
		return syscall.Setxattr(path, "security.selinux", m.Context, 0)
	}
	return nil
}

func flushDir(path string) error {
	f, e := os.Open(path)
	if e != nil {
		return e
	}
	defer f.Close()
	return f.Sync()
}

func writeAtomic(path string, data []byte, m fileMeta) error {
	// The parent is broker-owned; the app only writes its separate requests directory.
	temp, err := os.CreateTemp(filepath.Dir(path), ".sync-")
	if err != nil {
		return err
	}
	name := temp.Name()
	defer os.Remove(name)
	if _, err = temp.Write(data); err == nil {
		err = applyMeta(name, m)
	}
	if err == nil {
		err = temp.Sync()
	}
	closeErr := temp.Close()
	if err == nil {
		err = closeErr
	}
	if err != nil {
		return err
	}
	if err = os.Rename(name, path); err != nil {
		return err
	}
	return flushDir(filepath.Dir(path))
}

func copyFile(from, to string, keep bool) error {
	in, err := os.OpenFile(from, os.O_RDONLY|syscall.O_NOFOLLOW, 0)
	if err != nil {
		return err
	}
	defer in.Close()
	st, err := in.Stat()
	if err != nil {
		return err
	}
	if !st.Mode().IsRegular() || st.Size() > 512<<20 {
		return errors.New("invalid source file")
	}
	out, err := os.OpenFile(to, os.O_WRONLY|os.O_CREATE|os.O_EXCL|syscall.O_NOFOLLOW, 0600)
	if err != nil {
		return err
	}
	_, err = io.Copy(out, in)
	if err == nil {
		err = out.Sync()
	}
	e := out.Close()
	if err == nil {
		err = e
	}
	if err == nil && keep {
		var m fileMeta
		m, err = metadata(from)
		if err == nil {
			err = applyMeta(to, m)
		}
	}
	return err
}

func putJSON(path string, value any, m fileMeta) error {
	data, err := json.Marshal(value)
	if err != nil {
		return err
	}
	return writeAtomic(path, append(data, '\n'), m)
}

func secureDir(path string, uid, gid int, mode os.FileMode, context []byte) error {
	st, err := os.Lstat(path)
	if os.IsNotExist(err) {
		if err = os.Mkdir(path, 0700); err != nil {
			return err
		}
	} else if err != nil {
		return err
	} else if !st.IsDir() || st.Mode()&os.ModeSymlink != 0 {
		return errors.New("unsafe directory")
	}
	return applyMeta(path, fileMeta{UID: uid, GID: gid, Mode: mode, Context: context})
}
