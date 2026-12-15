package main

import (
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"syscall"
)

const esThemeLimit int64 = 96 * 1024 * 1024
const esThemeFileLimit = 8192

var esThemeName = regexp.MustCompile(`^[a-zA-Z0-9][a-zA-Z0-9._ +()-]{0,95}$`)
var esThemeToken = regexp.MustCompile(`^[0-9a-f]{16}$`)

type esThemeChoice struct {
	name, directory, token string
}

func esThemeSources(args []string) (map[string]esThemeChoice, error) {
	if len(args)%2 != 0 || len(args) > 40 {
		return nil, errors.New("expected theme source pairs")
	}
	sets := make(map[string]esThemeChoice)
	for i := 0; i < len(args); i += 2 {
		label, root := args[i], args[i+1]
		if !esThemeName.MatchString(label) || !filepath.IsAbs(root) {
			return nil, errors.New("invalid theme source")
		}
		entries, err := os.ReadDir(root)
		if os.IsNotExist(err) {
			continue
		}
		if err != nil {
			return nil, err
		}
		for _, entry := range entries {
			name := entry.Name()
			if !entry.IsDir() || !esThemeName.MatchString(name) {
				continue
			}
			dir := filepath.Join(root, name)
			if !esThemeExists(dir) {
				continue
			}
			digest := sha256.Sum256([]byte(label + "/" + name))
			sets[name] = esThemeChoice{name, dir, hex.EncodeToString(digest[:8])}
			if len(sets) > 128 {
				return nil, errors.New("too many theme sets")
			}
		}
	}
	return sets, nil
}

func esThemeExists(dir string) bool {
	if info, err := os.Lstat(filepath.Join(dir, "theme.xml")); err == nil && info.Mode().IsRegular() {
		return true
	}
	entries, err := os.ReadDir(dir)
	if err != nil {
		return false
	}
	for _, entry := range entries {
		if entry.IsDir() && !strings.HasPrefix(entry.Name(), ".") {
			info, err := os.Lstat(filepath.Join(dir, entry.Name(), "theme.xml"))
			if err == nil && info.Mode().IsRegular() {
				return true
			}
		}
	}
	return false
}

func esThemeIndex(args []string, out io.Writer) error {
	sets, err := esThemeSources(args)
	if err != nil {
		return err
	}
	names := make([]string, 0, len(sets))
	for name := range sets {
		names = append(names, name)
	}
	sort.Strings(names)
	for _, name := range names {
		if _, err := fmt.Fprintf(out, "%s\t%s\n", sets[name].token, name); err != nil {
			return err
		}
	}
	return nil
}

func esThemeExtract(args []string) error {
	if len(args) < 2 || !filepath.IsAbs(args[0]) || !esThemeToken.MatchString(args[1]) {
		return errors.New("expected destination and a catalog token")
	}
	sets, err := esThemeSources(args[2:])
	if err != nil {
		return err
	}
	for _, choice := range sets {
		if choice.token == args[1] {
			return esThemeCopy(choice, args[0], esThemeLimit)
		}
	}
	return errors.New("the theme is no longer installed")
}

func esThemeCopy(choice esThemeChoice, destination string, remaining int64) error {
	target := filepath.Join(destination, choice.name)
	stage, err := os.MkdirTemp(destination, ".asset-stage.")
	if err != nil {
		return err
	}
	defer os.RemoveAll(stage) // Only the private staging directory created above.
	copied := 0
	err = filepath.WalkDir(choice.directory, func(source string, entry fs.DirEntry, walkErr error) error {
		if walkErr != nil {
			return walkErr
		}
		relative, err := filepath.Rel(choice.directory, source)
		if err != nil || relative == "." {
			return err
		}
		if strings.HasPrefix(entry.Name(), ".") {
			if entry.IsDir() {
				return filepath.SkipDir
			}
			return nil
		}
		if entry.IsDir() || !entry.Type().IsRegular() || !esThemeAsset(entry.Name()) {
			return nil
		}
		if copied >= esThemeFileLimit {
			return errors.New("theme asset count exceeds the publication limit")
		}
		from, err := os.OpenFile(source, os.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0)
		if err != nil {
			return err
		}
		defer from.Close()
		info, err := from.Stat()
		if err != nil {
			return err
		}
		if !info.Mode().IsRegular() {
			return errors.New("theme asset is not a regular file")
		}
		if info.Size() > remaining {
			return errors.New("theme exceeds the 96 MiB publication limit")
		}
		place := filepath.Join(stage, relative)
		if err := os.MkdirAll(filepath.Dir(place), 0755); err != nil {
			return err
		}
		to, err := os.OpenFile(place, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0644)
		if err != nil {
			return err
		}
		written, writeErr := io.Copy(to, io.LimitReader(from, remaining+1))
		closeErr := to.Close()
		if writeErr != nil {
			return writeErr
		}
		if closeErr != nil {
			return closeErr
		}
		if written > remaining || written != info.Size() {
			return errors.New("theme changed during publication")
		}
		remaining -= written
		copied++
		return nil
	})
	if err != nil {
		return err
	}
	if !esThemeExists(stage) {
		return errors.New("theme has no readable XML")
	}
	if err := os.Chmod(stage, 0755); err != nil {
		return err
	}
	return os.Rename(stage, target)
}

func esThemeAsset(name string) bool {
	switch strings.ToLower(filepath.Ext(name)) {
	case ".xml", ".png", ".jpeg", ".jpg", ".gif", ".webp", ".svg", ".ttf", ".otf",
		".wav", ".ogg", ".mp3", ".mp4", ".mkv", ".webm", ".m4v":
		return true
	default:
		return false
	}
}

// There is at most one materialized set and one private pending set.
func esThemePrune(args []string) error {
	if len(args) != 2 || !filepath.IsAbs(args[0]) || filepath.Base(args[0]) != "cache" {
		return errors.New("expected the theme cache and the retained entry")
	}
	cache, keep := args[0], args[1]
	recognized := regexp.MustCompile(`^[0-9a-f]{64}-[0-9a-f]{64}-[0-9a-f]{16}$`)
	if keep != "" && !recognized.MatchString(keep) {
		return errors.New("invalid cache entry")
	}
	entries, err := os.ReadDir(cache)
	if err != nil {
		return err
	}
	for _, entry := range entries {
		name := entry.Name()
		pending := strings.HasPrefix(name, ".pending.")
		superseded := keep != "" && name != keep && recognized.MatchString(name)
		if entry.IsDir() && (pending || superseded) {
			if err := os.RemoveAll(filepath.Join(cache, name)); err != nil {
				return err
			}
		}
	}
	return nil
}
