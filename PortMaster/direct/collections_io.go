package main

import (
	"bytes"
	"encoding/xml"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"strings"
	"syscall"
	"unicode"
	"unicode/utf8"
)

const collectionBackup = ".andr36oid-backup"
const collectionLedgerLimit = 64 << 20

func collectionNameOK(name string) bool {
	if !utf8.ValidString(name) || name == "" || len(name) > 224 || name != strings.TrimSpace(name) ||
		strings.HasSuffix(name, ".") || strings.ContainsAny(name, `<>:"/\|?*,`+"\uFFFE\uFFFF") ||
		strings.IndexFunc(name, unicode.IsControl) >= 0 {
		return false
	}
	switch strings.ToLower(strings.SplitN(name, ".", 2)[0]) {
	case "con", "prn", "aux", "nul", "com1", "com2", "com3", "com4", "com5", "com6", "com7", "com8", "com9", "lpt1", "lpt2", "lpt3", "lpt4", "lpt5", "lpt6", "lpt7", "lpt8", "lpt9", "":
		return false
	}
	switch strings.ToLower(name) {
	case "all", "favorites", "recent", "collections", "custom-collections",
		"2players", "4players", "neverplayed", "arcade",
		"zcps1", "zcps2", "zcps3", "zcave", "zneogeo", "zsega", "zirem", "zmidway",
		"zcapcom", "ztecmo", "zsnk", "znamco", "ztaito", "zkonami", "zjaleco",
		"zatari", "znintendo", "zsammy", "zacclaim", "zpsiko", "zkaneko", "zcoleco",
		"zatlus", "zbanpresto":
		return false
	}
	return true
}

func collectionGameOK(path string) bool {
	return utf8.ValidString(path) && contentSafe(path) && strings.Contains(path, "/") &&
		!strings.Contains(path, `\`) && strings.IndexFunc(path, unicode.IsControl) < 0 && !strings.HasPrefix(path, ".")
}

// Pin each directory component with O_NOFOLLOW. Publication uses the final
// directory descriptor, so swapping a directory for a link cannot redirect it.
func collectionDir(base string, makeDirs bool, parts ...string) (*os.File, error) {
	dir, err := os.OpenFile(base, os.O_RDONLY|syscall.O_DIRECTORY|syscall.O_NOFOLLOW, 0)
	if err != nil {
		return nil, err
	}
	for _, part := range parts {
		next, err := syscall.Openat(int(dir.Fd()), part, syscall.O_RDONLY|syscall.O_DIRECTORY|syscall.O_NOFOLLOW|syscall.O_CLOEXEC, 0)
		if makeDirs && errors.Is(err, syscall.ENOENT) {
			createErr := syscall.Mkdirat(int(dir.Fd()), part, 0755)
			if createErr != nil && !errors.Is(createErr, syscall.EEXIST) {
				dir.Close()
				return nil, createErr
			}
			next, err = syscall.Openat(int(dir.Fd()), part, syscall.O_RDONLY|syscall.O_DIRECTORY|syscall.O_NOFOLLOW|syscall.O_CLOEXEC, 0)
			if createErr == nil && err == nil {
				if st, e := dir.Stat(); e == nil {
					uid, gid := fileOwner(st)
					_ = syscall.Fchown(next, uid, gid)
				}
				if e := dir.Sync(); e != nil {
					syscall.Close(next)
					dir.Close()
					return nil, e
				}
			}
		}
		dir.Close()
		if err != nil {
			return nil, err
		}
		dir = os.NewFile(uintptr(next), part)
	}
	return dir, nil
}

func collectionAt(dir *os.File, name string) string {
	return fmt.Sprintf("/proc/self/fd/%d/%s", dir.Fd(), name)
}

func collectionRead(path string, limit int64) ([]byte, error) {
	data, err := readListBytes(path, limit)
	if os.IsNotExist(err) {
		return nil, nil
	}
	return data, err
}

// An empty file is a collection. A nil buffer means that the file is absent.
func collectionRevision(data []byte) string {
	if data == nil {
		return ""
	}
	return listDigest(data)
}

func collectionPublish(dir *os.File, name string, old, data []byte, backup bool, limit int64) error {
	path := collectionAt(dir, name)
	matches := func() error {
		now, err := collectionRead(path, limit)
		if err != nil {
			return err
		}
		if (old == nil) != (now == nil) || !bytes.Equal(old, now) {
			return errors.New("file changed during collection settle")
		}
		return nil
	}
	if err := matches(); err != nil {
		return err
	}
	if int64(len(data)) > limit {
		return errors.New("collection file exceeds size limit")
	}
	mode := fs.FileMode(0600)
	if backup {
		mode = 0664
	}
	st, err := os.Lstat(path)
	if os.IsNotExist(err) {
		st, err = dir.Stat()
	} else if err == nil {
		mode = st.Mode().Perm()
	}
	if err != nil {
		return err
	}
	uid, gid := fileOwner(st)
	if backup && old != nil {
		name := path + collectionBackup
		if st, err := os.Lstat(name); os.IsNotExist(err) {
			tmp, err := stageCollectionFile(dir, old, mode, uid, gid, limit)
			if err != nil {
				return err
			}
			defer os.Remove(tmp)
			if err = matches(); err != nil {
				return err
			}
			if err = os.Rename(tmp, name); err != nil {
				return err
			}
			if err = dir.Sync(); err != nil {
				return err
			}
		} else if err != nil {
			return err
		} else if !st.Mode().IsRegular() {
			return errors.New("collection backup path is not a regular file")
		}
	}
	if data == nil {
		if err := matches(); err != nil {
			return err
		}
		if err := syscall.Unlink(path); err != nil {
			return err
		}
	} else {
		tmp, err := stageCollectionFile(dir, data, mode, uid, gid, limit)
		if err != nil {
			return err
		}
		defer os.Remove(tmp)
		if err = matches(); err != nil {
			return err
		}
		if err = os.Rename(tmp, path); err != nil {
			return err
		}
	}
	if err := dir.Sync(); err != nil {
		return err
	}
	now, err := collectionRead(path, limit)
	if err == nil && ((data == nil) != (now == nil) || !bytes.Equal(data, now)) {
		err = errors.New("published collection file did not read back")
	}
	return err
}

func stageCollectionFile(dir *os.File, data []byte, mode fs.FileMode, uid, gid int, limit int64) (string, error) {
	// The game list staging follows the same ownership, fsync and read-back rules.
	// State can exceed the gamelist limit, so use a separate limit for its journal.
	f, err := os.CreateTemp(collectionAt(dir, ""), ".andr36oid-collection-")
	if err != nil {
		return "", err
	}
	name := f.Name()
	_ = f.Chown(uid, gid)
	err = f.Chmod(mode)
	if err == nil || errors.Is(err, fs.ErrPermission) || errors.Is(err, syscall.EOPNOTSUPP) {
		if _, err = f.Write(data); err == nil {
			err = f.Sync()
		}
	}
	if closeErr := f.Close(); err == nil {
		err = closeErr
	}
	if err == nil {
		got, e := collectionRead(name, limit)
		err = e
		if err == nil && !bytes.Equal(got, data) {
			err = errors.New("staged collection file did not read back")
		}
	}
	if err != nil {
		_ = os.Remove(name)
		return "", err
	}
	return name, nil
}

type collectionSettings struct {
	raw                []byte
	values             []string
	start, end, insert int
}

const enabledCollectionKey = "CollectionSystemsCustom"

// Each supported ES variant uses one of two layouts: top-level sibling
// settings, or settings inside <config>. Record offsets and keep other bytes.
func parseCollectionSettings(raw []byte) (collectionSettings, error) {
	s := collectionSettings{raw: raw, insert: len(raw), start: -1}
	d := xml.NewDecoder(bytes.NewReader(raw))
	depth, level := 0, 0
	foundRoot, foundSibling, foundSetting := false, false, false
	for {
		start := int(d.InputOffset())
		tok, err := d.Token()
		if err == io.EOF {
			break
		}
		if err != nil {
			return s, err
		}
		switch tok := tok.(type) {
		case xml.StartElement:
			if depth == 0 {
				if tok.Name.Local == "config" && !foundRoot && !foundSibling {
					foundRoot = true
					level = 1
				} else if foundRoot {
					return s, errors.New("unexpected element after ES config")
				} else {
					foundSibling = true
				}
			}
			if depth == level && tok.Name.Local == "string" {
				tag := node{Attr: tok.Attr}
				if tag.attr("name") == enabledCollectionKey {
					if foundSetting {
						return s, errors.New("duplicate ES custom collections setting")
					}
					foundSetting = true
					s.start = start
					if v := tag.attr("value"); v != "" {
						s.values = strings.Split(v, ",")
					}
				}
			}
			depth++
		case xml.EndElement:
			depth--
			if depth == 0 && foundRoot {
				s.insert = start
			}
			if depth == level && s.start >= 0 && s.end == 0 {
				s.end = int(d.InputOffset())
			}
		case xml.CharData:
			if depth <= level && strings.TrimSpace(strings.TrimPrefix(string(tok), "\uFEFF")) != "" {
				return s, errors.New("unexpected text in ES settings")
			}
		}
	}
	if depth != 0 {
		return s, errors.New("incomplete ES settings")
	}
	return s, nil
}

func (s collectionSettings) withValues(values []string) []byte {
	if strings.Join(s.values, ",") == strings.Join(values, ",") {
		return s.raw
	}
	var escaped bytes.Buffer
	_ = xml.EscapeText(&escaped, []byte(strings.Join(values, ",")))
	setting := `<string name="` + enabledCollectionKey + `" value="` + escaped.String() + `" />`
	start, end := s.start, s.end
	if start < 0 {
		start, end = s.insert, s.insert
		newline := "\n"
		if bytes.Contains(s.raw, []byte("\r\n")) {
			newline = "\r\n"
		}
		if start > 0 && s.raw[start-1] != '\n' {
			setting = newline + setting
		}
		setting += newline
	}
	out := make([]byte, 0, len(s.raw)+len(setting))
	out = append(out, s.raw[:start]...)
	out = append(out, setting...)
	return append(out, s.raw[end:]...)
}
