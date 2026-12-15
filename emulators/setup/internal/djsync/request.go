package djsync

import (
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"syscall"
)

type Change struct {
	Database string         `json:"database"`
	Table    string         `json:"table"`
	ID       int64          `json:"id"`
	Insert   bool           `json:"insert,omitempty"`
	Before   map[string]any `json:"before"`
	After    map[string]any `json:"after"`
}
type PrefChange struct {
	Name   string      `json:"name"`
	Before *Preference `json:"before"`
	After  Preference  `json:"after"`
}
type Request struct {
	Version     int          `json:"version"`
	Sequence    string       `json:"sequence"`
	Mode        string       `json:"mode"`
	Etag        string       `json:"etag"`
	Changes     []Change     `json:"changes"`
	Preferences []PrefChange `json:"preferences"`
	restore     string
}

var sequencePattern = regexp.MustCompile(`^[a-zA-Z0-9_-]{1,80}$`)

func (b *Broker) request() (*Request, error) {
	path := filepath.Join(b.Stage, "requests", "request.json")
	st, err := regular(path)
	if os.IsNotExist(err) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	if int(st.Sys().(*syscall.Stat_t).Uid) != b.appMeta.UID {
		return nil, errors.New("request owner differs")
	}
	data, err := readPlain(path, 16<<20)
	if err != nil {
		return nil, err
	}
	decoder := json.NewDecoder(strings.NewReader(string(data)))
	decoder.DisallowUnknownFields()
	decoder.UseNumber()
	var request Request
	if err = decoder.Decode(&request); err != nil {
		return nil, err
	}
	var extra any
	if decoder.Decode(&extra) != io.EOF {
		return nil, errors.New("trailing request data")
	}
	if request.Version != 1 || !sequencePattern.MatchString(request.Sequence) {
		return nil, errors.New("invalid request identity")
	}
	if request.Mode != "off" && request.Mode != "read" && request.Mode != "both" {
		return nil, errors.New("invalid sync mode")
	}
	if len(request.Changes) > 20000 || len(request.Preferences) > len(preferenceTypes) {
		return nil, errors.New("too many changes")
	}
	if len(request.Etag) != 64 || strings.Trim(request.Etag, "0123456789abcdef") != "" {
		return nil, errors.New("invalid snapshot identity")
	}
	for _, change := range request.Changes {
		spec, ok := tables[change.Table]
		if !ok || spec.DB != change.Database || len(spec.Mutable) == 0 || change.ID <= 0 || len(change.After) == 0 {
			return nil, errors.New("unsupported record change")
		}
		for _, values := range []map[string]any{change.Before, change.After} {
			for name, value := range values {
				if !spec.Mutable[name] {
					return nil, errors.New("column has no writable counterpart")
				}
				if err = validateCell(change.Table, name, value); err != nil {
					return nil, err
				}
			}
		}
		if !change.Insert {
			for name := range change.After {
				if _, exists := change.Before[name]; !exists {
					return nil, errors.New("missing compare-before column")
				}
			}
		}
	}
	seen := map[string]bool{}
	for _, change := range request.Preferences {
		if seen[change.Name] {
			return nil, errors.New("duplicate preference change")
		}
		seen[change.Name] = true
		if _, err = encodePref(change.Name, change.After); err != nil {
			return nil, err
		}
	}
	return &request, nil
}

func literal(value any) (string, error) {
	switch v := value.(type) {
	case nil:
		return "NULL", nil
	case string:
		if len(v) > 4<<20 || strings.ContainsRune(v, 0) {
			return "", errors.New("invalid text cell")
		}
		return "CAST(X'" + hex.EncodeToString([]byte(v)) + "' AS TEXT)", nil
	case json.Number:
		if n, e := strconv.ParseInt(string(v), 10, 64); e == nil {
			return strconv.FormatInt(n, 10), nil
		}
		return "", errors.New("integer cell required")
	case int64:
		return strconv.FormatInt(v, 10), nil
	case int:
		return strconv.Itoa(v), nil
	case float64:
		if math.IsNaN(v) || math.IsInf(v, 0) || v != math.Trunc(v) {
			return "", errors.New("invalid numeric cell")
		}
		return strconv.FormatFloat(v, 'f', 0, 64), nil
	case bool:
		if v {
			return "1", nil
		}
		return "0", nil
	default:
		return "", fmt.Errorf("unsupported cell type %T", value)
	}
}

func (b *Broker) Handle() error {
	request, err := b.request()
	if err != nil {
		return err
	}
	if request == nil {
		return b.Publish(Reply{Status: "off"})
	}
	if request.Mode == "off" {
		return b.Publish(Reply{Sequence: request.Sequence, Status: "off"})
	}
	if _, e := os.Stat(filepath.Join(b.State, "pending.json")); e == nil {
		if b.StillStopped() {
			if e = b.Recover(); e != nil {
				return e
			}
		} else {
			snap, e := b.Snapshot()
			if e != nil {
				return e
			}
			seq := ""
			if request != nil {
				seq = request.Sequence
			}
			return b.Publish(Reply{Sequence: seq, Status: "queued_recovery", Snapshot: snap})
		}
	}
	snap, err := b.Snapshot()
	if err != nil {
		return err
	}
	reply := Reply{Status: "ready", Snapshot: snap}
	if request == nil {
		return b.Publish(reply)
	}
	reply.Sequence = request.Sequence
	if cached, e := readPlain(filepath.Join(b.State, "last-applied.json"), 64<<20); e == nil {
		var last Reply
		if json.Unmarshal(cached, &last) == nil && last.Sequence == request.Sequence && last.Status == "applied" {
			last.Snapshot = snap
			return b.Publish(last)
		}
	}
	if request.Mode == "off" {
		reply.Status = "off"
		return b.Publish(reply)
	}
	if request.Mode != "both" || !snap.Known {
		reply.Status = "read_only"
		return b.Publish(reply)
	}
	if request.Etag != snap.Etag {
		reply.Status = "stale"
		return b.Publish(reply)
	}
	if len(request.Changes) == 0 && len(request.Preferences) == 0 {
		return b.Publish(reply)
	}
	allowed, err := b.PrepareWrite()
	if err != nil {
		return err
	}
	if !allowed {
		reply.Status = "queued"
		return b.Publish(reply)
	}
	// Stopping a non-HOME background process may have changed its final files.
	current, err := b.Snapshot()
	if err != nil {
		return err
	}
	if current.Etag != snap.Etag {
		reply.Status = "stale"
		reply.Snapshot = current
		return b.Publish(reply)
	}
	if !b.StillStopped() {
		reply.Status = "queued"
		return b.Publish(reply)
	}
	backup, err := b.apply(request, current)
	if err != nil {
		return err
	}
	reply.Status = "applied"
	reply.Backup = backup
	reply.Snapshot, err = b.Snapshot()
	if err != nil {
		return err
	}
	if err = putJSON(filepath.Join(b.State, "last-applied.json"), reply, fileMeta{UID: 0, GID: 0, Mode: 0600}); err != nil {
		return err
	}
	return b.Publish(reply)
}

// RestoreBackup is a root-only recovery operation, never an app request field.
func (b *Broker) RestoreBackup(id string) error {
	if !backupPattern.MatchString(id) {
		return errors.New("invalid backup id")
	}
	snap, err := b.Snapshot()
	if err != nil {
		return err
	}
	if !snap.Known {
		return errors.New("unknown database pair is read-only")
	}
	allowed, err := b.PrepareWrite()
	if err != nil {
		return err
	}
	if !allowed || !b.StillStopped() {
		return errGuard
	}
	_, err = b.apply(&Request{Sequence: "root-restore", restore: id}, snap)
	return err
}
