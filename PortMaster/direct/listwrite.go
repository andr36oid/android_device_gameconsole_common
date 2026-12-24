package main

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"math"
	"os"
	"path/filepath"
	"strings"
	"syscall"
)

func listSupportFile(name string) bool {
	name = strings.ToLower(name)
	return name == "gamelist.xml" || strings.HasPrefix(name, "gamelist.xml.") ||
		strings.HasPrefix(name, ".gamelist.xml.a36-") || name == ".gamelist.xml.a36"
}

func readListBytes(path string, limit int64) ([]byte, error) {
	f, e := os.OpenFile(path, os.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0)
	if e != nil {
		return nil, e
	}
	defer f.Close()
	st, e := f.Stat()
	if e != nil {
		return nil, e
	}
	if !st.Mode().IsRegular() || st.Size() > limit {
		return nil, errList
	}
	data, e := io.ReadAll(io.LimitReader(f, limit+1))
	if e == nil && int64(len(data)) > limit {
		return nil, errList
	}
	return data, e
}

// readList returns nil without error for a missing list.
func readList(path, folder string) (*gameList, error) {
	data, e := readListBytes(path, listMax)
	if os.IsNotExist(e) {
		return nil, nil
	}
	if e != nil {
		return nil, e
	}
	return parseList(data, folder)
}

func stageListFile(dir string, data []byte, mode fs.FileMode, uid, gid int) (string, error) {
	f, e := os.CreateTemp(dir, ".gamelist.xml.a36-")
	if e != nil {
		return "", e
	}
	name := f.Name()
	// FAT supplies ownership and mode from its mount options.
	_ = f.Chown(uid, gid)
	e = f.Chmod(mode)
	if e == nil || errors.Is(e, fs.ErrPermission) || errors.Is(e, syscall.EOPNOTSUPP) {
		if _, e = f.Write(data); e == nil {
			e = f.Sync()
		}
	}
	if ce := f.Close(); e == nil {
		e = ce
	}
	if e == nil {
		var back []byte
		back, e = readListBytes(name, listMax)
		if e == nil && !bytes.Equal(back, data) {
			e = errors.New("the new game list did not read back")
		}
	}
	if e != nil {
		_ = os.Remove(name)
		return "", e
	}
	return name, nil
}

func readMatchingList(path string, old []byte) error {
	now, e := readListBytes(path, listMax)
	if old == nil && os.IsNotExist(e) || old != nil && e == nil && bytes.Equal(now, old) {
		return nil
	}
	return errors.New("the game list changed meanwhile")
}

// saveList keeps the first backup and publishes a complete file by rename.
func saveList(path, folder string, old, data []byte, games int, want map[string]listMark) error {
	return saveListTransaction(path, folder, old, data, games, want, playsKept(path, old))
}

func saveListTransaction(path, folder string, old, data []byte, games int, want map[string]listMark, plays map[string]sentPlays) error {
	check, e := parseList(data, folder)
	if e != nil {
		return e
	}
	if check.count != games {
		return errList
	}
	for k, m := range want {
		got := listMark{}
		if g := check.games[k]; g != nil {
			got = g.mark
		}
		if got != m {
			return fmt.Errorf("%w: %s", errList, k)
		}
	}
	parent := filepath.Dir(path)
	dir, e := os.Open(parent)
	if e != nil {
		return e
	}
	defer dir.Close()
	// Serialize our writers in this directory. ES does not acquire this lock,
	// so still compare the original content immediately before publication.
	if e := syscall.Flock(int(dir.Fd()), syscall.LOCK_EX); e != nil {
		return e
	}
	if e := readMatchingList(path, old); e != nil {
		return e
	}
	mode, uid, gid := fs.FileMode(0660), -1, -1
	if st, e := os.Lstat(path); e == nil {
		mode = st.Mode().Perm()
		uid, gid = fileOwner(st)
	} else if st, e := dir.Stat(); e == nil {
		uid, gid = fileOwner(st)
	}
	if old != nil {
		backup := path + ".andr36oid-backup"
		if _, e := os.Lstat(backup); os.IsNotExist(e) {
			if e := replaceListFile(dir, backup, old, mode, uid, gid); e != nil {
				return e
			}
		} else if e != nil {
			return e
		}
	}
	tmp, e := stageListFile(parent, data, mode, uid, gid)
	if e != nil {
		return e
	}
	defer os.Remove(tmp)
	if len(plays) > 0 {
		if e := recordPublish(dir, path, plays, old, data, mode, uid, gid); e != nil {
			return e
		}
	}
	if e := readMatchingList(path, old); e != nil {
		return e
	}
	if e := os.Rename(tmp, path); e != nil {
		return e
	}
	if e := dir.Sync(); e != nil {
		return e
	}
	if back, e := readListBytes(path, listMax); e != nil || !bytes.Equal(back, data) {
		return errors.New("published game list did not read back")
	}
	return nil
}

func replaceListFile(dir *os.File, path string, data []byte, mode fs.FileMode, uid, gid int) error {
	tmp, e := stageListFile(filepath.Dir(path), data, mode, uid, gid)
	if e != nil {
		return e
	}
	defer os.Remove(tmp)
	if e := os.Rename(tmp, path); e != nil {
		return e
	}
	return dir.Sync()
}

func listDigest(b []byte) string {
	h := sha256.Sum256(b)
	return hex.EncodeToString(h[:])
}

// The launcher stores the new base after the list was written. When it stops in between it
// sends the same plays again, perhaps with newer ones, so the plays each written list
// already holds are noted next to it, before it is published.
type listPublish struct {
	Request string               `json:"request,omitempty"` // helpers before 2026-12-22: a digest of all peers
	Before  string               `json:"before"`
	Output  string               `json:"output"`
	Games   map[string]sentPlays `json:"games,omitempty"`
}

type playTotal struct {
	Count int    `json:"count"`
	Last  string `json:"last,omitempty"`
	Time  int64  `json:"time,omitempty"`
}

// sentPlays are the plays added for a peer that still had this base.
type sentPlays struct {
	Base playTotal `json:"base"`
	Sent playTotal `json:"sent"`
}

const publishSuffix = ".andr36oid-time"

func (m listMark) plays() playTotal { return playTotal{m.Count, m.Last, m.GameTime.Value} }

func (p listPeer) played() bool {
	return p.Base != nil && (p.Mark.Count > p.Base.Count || p.Mark.GameTime.Value > p.Base.GameTime.Value)
}

func playsSent(peers map[string]listPeer) map[string]sentPlays {
	sent := map[string]sentPlays{}
	for k, p := range peers {
		if p.played() {
			sent[k] = sentPlays{p.Base.plays(), p.Mark.plays()}
		}
	}
	return sent
}

func listTimeRequest(peers map[string]listPeer) string {
	for _, p := range peers {
		if p.Base != nil && p.Base.GameTime.Set && p.Mark.GameTime.Set && p.Mark.GameTime.Value > p.Base.GameTime.Value {
			b, _ := json.Marshal(peers) // json sorts the keys
			return listDigest(b)
		}
	}
	return ""
}

func listPublications(path string) []listPublish {
	var journal []listPublish
	if b, e := readListBytes(path+publishSuffix, listMax); e == nil {
		_ = json.Unmarshal(b, &journal)
	}
	return journal
}

// playsInList returns, for each game whose plays were sent before, how many the list has
// of them. When somebody edited the list since, it may have them all.
func playsInList(path string, l *gameList, peers map[string]listPeer) map[string]playTotal {
	journal := listPublications(path)
	if len(journal) == 0 {
		return nil
	}
	now, request := listRevision(l), ""
	for _, entry := range journal {
		if entry.Request != "" {
			request = listTimeRequest(peers)
		}
	}
	has := map[string]playTotal{}
	for k, p := range peers {
		if !p.played() {
			continue
		}
		written, edited, before := false, false, false
		for _, entry := range journal {
			sent, known := entry.Games[k]
			if known = known && sent.Base == p.Base.plays(); !known && request != "" && entry.Request == request {
				sent.Sent, known = p.Mark.plays(), true
			}
			switch {
			case !known:
			case entry.Output == now:
				has[k], written = sent.Sent, true
			case entry.Before == now:
				before = true
			default:
				edited = true
			}
		}
		if edited && !before && !written {
			has[k] = p.Mark.plays()
		}
	}
	return has
}

// addOnce corrects merged marks for plays that are in the list already: only the peer's
// newer ones are added to what the list has.
func addOnce(want map[string]listMark, l *gameList, peers map[string]listPeer, has map[string]playTotal) {
	for k, had := range has {
		m, p, es := want[k], peers[k], listMark{}
		if l != nil && l.games[k] != nil {
			es = l.games[k].mark
		}
		count := addGain(int64(es.Count), int64(p.Mark.Count)-int64(had.Count), listCountMax)
		m.Count = max(int(count), p.Mark.Count, p.Base.Count)
		if m.GameTime.Set {
			seconds := addGain(es.GameTime.Value, p.Mark.GameTime.Value-had.Time, math.MaxInt64)
			m.GameTime.Value = max(seconds, p.Mark.GameTime.Value, p.Base.GameTime.Value)
		}
		want[k] = m
	}
}

// playsKept is what the list as it is now was noted to hold: an edit of ours for another
// reason keeps it.
func playsKept(path string, raw []byte) map[string]sentPlays {
	journal := listPublications(path)
	if len(journal) == 0 {
		return nil
	}
	now := listDigest(raw)
	for _, entry := range journal {
		if entry.Output == now {
			return entry.Games
		}
	}
	return nil
}

// Publish the note before the list. It counts only when the list matches the recorded
// result. Keep the note of the currently visible list as well, in case this transaction
// stops before its final rename.
func recordPublish(dir *os.File, path string, plays map[string]sentPlays, before, after []byte, mode fs.FileMode, uid, gid int) error {
	previous := listDigest(before)
	entries := []listPublish{{Before: previous, Output: listDigest(after), Games: plays}}
	for _, entry := range listPublications(path) {
		if entry.Output == previous {
			entries = append(entries, entry)
			break
		}
	}
	b, e := json.Marshal(entries)
	if e != nil {
		return e
	}
	return replaceListFile(dir, path+publishSuffix, b, mode, uid, gid)
}

// A private/card pair has a separate baseline ledger. The two list renames
// can straddle a process death, so record the target revisions before either
// commit. The next settle either finishes that pair or detects an intervening
// card edit. The record is small and never stores XML or a user's metadata.
type privateTime struct {
	Card          string `json:"card"`
	Base          string `json:"base"`
	PrivateBefore string `json:"privateBefore"`
	PrivateAfter  string `json:"privateAfter"`
	CardBefore    string `json:"cardBefore"`
	CardAfter     string `json:"cardAfter"`
}

const privateTimeSuffix = ".andr36oid-private-time"

func listRevision(l *gameList) string {
	if l == nil {
		return listDigest(nil)
	}
	return listDigest(l.raw)
}

func privateBaseDigest(base map[string]listMark) string {
	b, _ := json.Marshal(base)
	return listDigest(b)
}

func privatePlaysAdvanced(want, base map[string]listMark) bool {
	for k, prior := range base {
		if want[k].Count > prior.Count || prior.GameTime.Set && want[k].GameTime.Value > prior.GameTime.Value {
			return true
		}
	}
	return false
}

func readPrivateTime(path string) (privateTime, error) {
	var receipt privateTime
	b, e := readListBytes(path+privateTimeSuffix, 4096)
	if os.IsNotExist(e) {
		return receipt, nil
	}
	if e == nil {
		e = json.Unmarshal(b, &receipt)
	}
	return receipt, e
}

func savePrivateTime(path string, receipt privateTime) error {
	dir, e := os.Open(filepath.Dir(path))
	if e != nil {
		return e
	}
	defer dir.Close()
	b, e := json.Marshal(receipt)
	if e != nil {
		return e
	}
	uid, gid := -1, -1
	if st, e := os.Lstat(path); e == nil {
		uid, gid = fileOwner(st)
	}
	return replaceListFile(dir, path+privateTimeSuffix, b, 0600, uid, gid)
}
