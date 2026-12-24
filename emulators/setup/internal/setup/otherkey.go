package setup

import (
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"syscall"

	"andr36oid/gcsetup/internal/fsx"
	"andr36oid/gcsetup/internal/sys"
)

// Owner 2026-12-14: a bundled app installed with another signing key (a store or sideloaded
// build of the same package) is replaced automatically, and its own files come along:
// settings, saves and configs (Flycast's emu.cfg and memory cards, PPSSPP's ini files).
// Apps on the system partition are never touched.

func otherKey(out string) bool { return strings.Contains(out, "INSTALL_FAILED_UPDATE_INCOMPATIBLE") }

func (s *Setup) replacementPending(pkg string) string {
	return s.state("otherkey/" + pkg + "/pending")
}

// Keep the backup and its original ownership until restoration succeeds. One that isn't
// complete goes at once: the app still has its files, and the storage is probably full.
func (s *Setup) replaceOtherKey(t install, args []string) bool {
	pkg := t.marker
	where, _ := s.R.Run("pm", "path", pkg)
	if !strings.Contains(where, "package:/data/") {
		s.Log("%s is installed with another key but not as a user app (%s), left alone", pkg, strings.TrimSpace(where))
		return false
	}
	keep := s.state("otherkey/" + pkg)
	if !sys.Exists(s.replacementPending(pkg)) {
		if err := os.RemoveAll(keep); err != nil {
			return false
		}
		if err := os.MkdirAll(keep, 0700); err != nil {
			return false
		}
		data := filepath.Join(s.AppData, pkg)
		media := filepath.Join(s.Media, "Android", "data", pkg)
		oldUID, oldGID := owner(data)
		if err := copyTree(data, filepath.Join(keep, "data")); err != nil {
			s.Log("could not copy %s's data aside (%v), not replacing it", pkg, err)
			_ = os.RemoveAll(keep)
			return false
		}
		if err := copyTree(media, filepath.Join(keep, "media")); err != nil {
			s.Log("could not copy %s's files aside (%v), not replacing it", pkg, err)
			_ = os.RemoveAll(keep)
			return false
		}

		if err := fsx.WriteFileAtomic(s.replacementPending(pkg), []byte(fmt.Sprintf("%d %d\n", oldUID, oldGID))); err != nil {
			s.Log("cannot record replacement of %s: %v", pkg, err)
			_ = os.RemoveAll(keep)
			return false
		}
	}
	s.Log("%s is installed with another key: its files are kept in %s, replacing it with ours", pkg, keep)
	if out, err := s.R.Run("pm", "uninstall", "--user", "0", pkg); err != nil {
		s.Log("uninstalling the other %s failed: %s", pkg, out)
		return false
	}
	if out, err := s.R.Run("pm", args...); err != nil {
		s.Log("installing ours after removing the other %s failed: %s (its files stay in %s)", pkg, out, keep)
		return false
	}
	return true
}

func (s *Setup) finishReplacement(pkg string) bool {
	keep := s.state("otherkey/" + pkg)
	data := filepath.Join(s.AppData, pkg)
	media := filepath.Join(s.Media, "Android", "data", pkg)
	var oldUID, oldGID int
	if _, err := fmt.Sscan(fsx.ReadTrim(s.replacementPending(pkg)), &oldUID, &oldGID); err != nil {
		s.Log("cannot read original owner for %s: %v", pkg, err)
		return false
	}
	newUID, newGID := owner(data)
	if newUID < 0 {
		s.Log("waiting for %s data directory", pkg)
		return false
	}
	mapID := func(uid, gid int) (int, int) {
		if oldUID >= 0 && uid == oldUID {
			uid = newUID
		}
		if oldGID >= 0 && gid == oldGID {
			gid = newGID
		}
		// the app's cache group follows its user id (10000+n -> 20000+n)
		if oldUID >= 10000 && newUID >= 10000 && gid == oldUID+10000 {
			gid = newUID + 10000
		}
		return uid, gid
	}
	if err := restoreTree(filepath.Join(keep, "data"), data, mapID); err != nil {
		s.Log("putting %s's data back failed: %v (kept in %s)", pkg, err, keep)
		return false
	}
	if err := restoreTree(filepath.Join(keep, "media"), media, mapID); err != nil {
		s.Log("putting %s's files back failed: %v (kept in %s)", pkg, err, keep)
		return false
	}
	_, _ = s.R.Run("restorecon", "-RF", data)
	_, _ = s.R.Run("restorecon", "-RF", media)
	if err := os.Remove(s.replacementPending(pkg)); err != nil {
		return false
	}
	// Everything is back: the copy set aside goes, an emulator's files can be gigabytes.
	if err := os.RemoveAll(keep); err != nil {
		s.Log("could not remove the copy of %s's files in %s: %v", pkg, keep, err)
	}
	s.Log("replaced %s with ours, its settings and saves carried across", pkg)
	return true
}

func owner(path string) (int, int) {
	st, err := os.Stat(path)
	if err != nil {
		return -1, -1
	}
	if sys, ok := st.Sys().(*syscall.Stat_t); ok {
		return int(sys.Uid), int(sys.Gid)
	}
	return -1, -1
}

// copyTree copies src into dst with modes and owners; a missing src copies nothing.
func copyTree(src, dst string) error {
	if _, err := os.Lstat(src); os.IsNotExist(err) {
		return nil
	}
	return filepath.Walk(src, func(p string, info os.FileInfo, err error) error {
		if err != nil {
			return err
		}
		rel, _ := filepath.Rel(src, p)
		// a cache is rebuilt by the app; skip it
		if info.IsDir() && (rel == "cache" || rel == "code_cache") {
			return filepath.SkipDir
		}
		uid, gid := -1, -1
		if sys, ok := info.Sys().(*syscall.Stat_t); ok {
			uid, gid = int(sys.Uid), int(sys.Gid)
		}
		return copyOne(p, filepath.Join(dst, rel), info, uid, gid)
	})
}

// restoreTree copies a kept tree back, mapping the old app's owner to the new one.
func restoreTree(src, dst string, mapID func(int, int) (int, int)) error {
	if _, err := os.Lstat(src); os.IsNotExist(err) {
		return nil
	}
	return filepath.Walk(src, func(p string, info os.FileInfo, err error) error {
		if err != nil {
			return err
		}
		rel, _ := filepath.Rel(src, p)
		uid, gid := -1, -1
		if sys, ok := info.Sys().(*syscall.Stat_t); ok {
			uid, gid = mapID(int(sys.Uid), int(sys.Gid))
		}
		return copyOne(p, filepath.Join(dst, rel), info, uid, gid)
	})
}

func copyOne(src, dst string, info os.FileInfo, uid, gid int) error {
	switch {
	case info.IsDir():
		if err := os.MkdirAll(dst, info.Mode().Perm()); err != nil {
			return err
		}
	case info.Mode()&os.ModeSymlink != 0:
		target, err := os.Readlink(src)
		if err != nil {
			return err
		}
		_ = os.Remove(dst)
		if err := os.Symlink(target, dst); err != nil {
			return err
		}
	case info.Mode().IsRegular():
		in, err := os.Open(src)
		if err != nil {
			return err
		}
		defer in.Close()
		out, err := os.OpenFile(dst, os.O_CREATE|os.O_TRUNC|os.O_WRONLY, info.Mode().Perm())
		if err != nil {
			return err
		}
		if _, err := io.Copy(out, in); err != nil {
			out.Close()
			return err
		}
		if err := out.Close(); err != nil {
			return err
		}
	default:
		return nil
	}
	if uid >= 0 && os.Geteuid() == 0 {
		if err := os.Lchown(dst, uid, gid); err != nil {
			return err
		}
	}
	if info.IsDir() || info.Mode().IsRegular() {
		return os.Chmod(dst, info.Mode().Perm())
	}
	return nil
}
