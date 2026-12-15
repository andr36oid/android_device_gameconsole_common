package djsync

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"strings"
)

var backupPattern = regexp.MustCompile(`^[0-9]{8}T[0-9]{6}\.[0-9]{9}Z-[0-9]+$`)
var sourceFiles = []string{"Daijishou.db", "Daijishou.db-wal", "Daijishou.db-shm", "Daijishou.db-journal", "Widget.db", "Widget.db-wal", "Widget.db-shm", "Widget.db-journal", "preferences.xml"}

type backupManifest struct {
	Version     int                 `json:"version"`
	LibraryHash string              `json:"library_hash"`
	WidgetHash  string              `json:"widget_hash"`
	Files       map[string]fileMeta `json:"files"`
}
type pendingTransaction struct {
	Backup   string `json:"backup"`
	Sequence string `json:"sequence"`
}

func (b *Broker) backup(snapshot *Snapshot) (string, *backupManifest, error) {
	parent := filepath.Join(b.State, "backups")
	if err := os.MkdirAll(parent, 0700); err != nil {
		return "", nil, err
	}
	id := b.Now().UTC().Format("20060102T150405.000000000Z") + fmt.Sprintf("-%d", os.Getpid())
	dir := filepath.Join(parent, id)
	if err := os.Mkdir(dir, 0700); err != nil {
		return "", nil, err
	}
	manifest := &backupManifest{Version: 1, LibraryHash: snapshot.LibraryHash, WidgetHash: snapshot.WidgetHash, Files: map[string]fileMeta{}}
	for _, name := range sourceFiles {
		source := b.source(name)
		m, err := metadata(source)
		if os.IsNotExist(err) && strings.Contains(name, "db-") {
			continue
		}
		if err != nil {
			return "", nil, err
		}
		if err = copyFile(source, filepath.Join(dir, name), true); err != nil {
			return "", nil, err
		}
		copied, err := metadata(filepath.Join(dir, name))
		if err != nil || copied.SHA256 != m.SHA256 {
			return "", nil, errors.New("backup verification failed")
		}
		manifest.Files[name] = m
	}
	if err := putJSON(filepath.Join(dir, "manifest.json"), manifest, fileMeta{UID: 0, GID: 0, Mode: 0600}); err != nil {
		return "", nil, err
	}
	if err := flushDir(parent); err != nil {
		return "", nil, err
	}
	return id, manifest, nil
}

func (b *Broker) restore(id string) error {
	if !backupPattern.MatchString(id) {
		return errors.New("invalid backup id")
	}
	dir := filepath.Join(b.State, "backups", id)
	data, err := readPlain(filepath.Join(dir, "manifest.json"), 1<<20)
	if err != nil {
		return err
	}
	var manifest backupManifest
	if err = json.Unmarshal(data, &manifest); err != nil {
		return err
	}
	if manifest.Version != 1 || manifest.LibraryHash != LibraryHash || manifest.WidgetHash != WidgetHash {
		return errors.New("backup schema is not recognized")
	}
	allowed := map[string]bool{}
	for _, name := range sourceFiles {
		allowed[name] = true
	}
	for name, want := range manifest.Files {
		if !allowed[name] {
			return errors.New("unexpected backup filename")
		}
		got, err := metadata(filepath.Join(dir, name))
		if err != nil || got.SHA256 != want.SHA256 {
			return errors.New("backup checksum differs")
		}
	}
	for _, name := range []string{"Daijishou.db", "Widget.db", "preferences.xml"} {
		if _, ok := manifest.Files[name]; !ok {
			return errors.New("incomplete backup")
		}
	}
	// Validate the complete bundle before replacing any file. Source paths are fixed.
	for _, name := range sourceFiles {
		m, ok := manifest.Files[name]
		if !ok {
			if err = os.Remove(b.source(name)); err != nil && !os.IsNotExist(err) {
				return err
			}
			continue
		}
		data, err = readPlain(filepath.Join(dir, name), 512<<20)
		if err != nil {
			return err
		}
		if err = writeAtomic(b.source(name), data, m); err != nil {
			return err
		}
	}
	return nil
}

// Recover is called only before Android starts, or after a guard confirms no app process.
// A power cut anywhere before the final marker removal rolls the complete file set back.
func (b *Broker) Recover() error {
	path := filepath.Join(b.State, "pending.json")
	data, err := readPlain(path, 4096)
	if os.IsNotExist(err) {
		return nil
	}
	if err != nil {
		return err
	}
	if !b.StillStopped() {
		return errors.New("recovery queued while the other library runs")
	}
	current, err := b.Snapshot()
	if err != nil {
		return err
	}
	if !current.Known {
		return errors.New("unknown database pair is read-only; recovery held")
	}
	var pending pendingTransaction
	if err = json.Unmarshal(data, &pending); err != nil {
		return err
	}
	if err = b.restore(pending.Backup); err != nil {
		return err
	}
	if err = os.Remove(path); err != nil {
		return err
	}
	return flushDir(b.State)
}
