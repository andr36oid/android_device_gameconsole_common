package djsync

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"syscall"
	"time"
)

const Package = "com.magneticchen.daijishou"
const Yasaburo = "org.andr36oid.yasaburo"

type Config struct {
	AppData, State, Stage, SQLite string
	// These are root-side policy checks, never supplied by an app request.
	PrepareWrite func() (bool, error)
	StillStopped func() bool
	Log          func(string, ...any)
	Now          func() time.Time
}
type Broker struct {
	Config
	appMeta   fileMeta
	stageMeta fileMeta
}
type Snapshot struct {
	Version      int                         `json:"version"`
	Etag         string                      `json:"etag"`
	LibraryHash  string                      `json:"library_hash"`
	WidgetHash   string                      `json:"widget_hash"`
	Known        bool                        `json:"known"`
	Tables       map[string][]map[string]any `json:"tables"`
	Preferences  map[string]Preference       `json:"preferences"`
	Sequences    map[string]int64            `json:"sequences"`
	JournalModes map[string]string           `json:"journal_modes"`
}
type Reply struct {
	Version  int       `json:"version"`
	Sequence string    `json:"sequence"`
	Status   string    `json:"status"`
	Detail   string    `json:"detail,omitempty"`
	Backup   string    `json:"backup,omitempty"`
	Snapshot *Snapshot `json:"snapshot,omitempty"`
}

func New(c Config) (*Broker, error) {
	if c.Now == nil {
		c.Now = time.Now
	}
	if c.Log == nil {
		c.Log = func(string, ...any) {}
	}
	if c.PrepareWrite == nil || c.StillStopped == nil {
		return nil, errors.New("missing process guard")
	}
	b := &Broker{Config: c}
	if err := os.MkdirAll(c.State, 0700); err != nil {
		return nil, err
	}
	if err := secureDir(c.State, 0, 0, 0700, nil); err != nil {
		return nil, err
	}
	ydir := filepath.Join(c.AppData, Yasaburo)
	st, err := os.Lstat(ydir)
	if err != nil || !st.IsDir() || st.Mode()&os.ModeSymlink != 0 {
		return nil, errors.New("Yasaburo data directory unavailable")
	}
	// A regular app-owned file is not guaranteed on its first launch. Read directory attributes.
	uid, gid, ctx, err := directoryIdentity(ydir)
	if err != nil {
		return nil, err
	}
	b.appMeta = fileMeta{UID: uid, GID: gid, Mode: 0600, Context: ctx}
	b.stageMeta = fileMeta{UID: 0, GID: gid, Mode: 0640, Context: ctx}
	if err = secureDir(c.Stage, 0, gid, 0750, ctx); err != nil {
		return nil, err
	}
	if err = secureDir(filepath.Join(c.Stage, "requests"), uid, gid, 0700, ctx); err != nil {
		return nil, err
	}
	return b, nil
}

func (b *Broker) source(name string) string {
	root := filepath.Join(b.AppData, Package)
	if name == "preferences.xml" {
		return filepath.Join(root, "shared_prefs", Package+"_preferences.xml")
	}
	return filepath.Join(root, "databases", name)
}
func (b *Broker) sql(db, query string) ([]byte, error) {
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	out, err := exec.CommandContext(ctx, b.SQLite, "-bail", "-json", db, query).CombinedOutput()
	if err != nil {
		return nil, fmt.Errorf("SQLite: %w: %s", err, string(out))
	}
	if len(out) > 64<<20 {
		return nil, errors.New("snapshot exceeds limit")
	}
	return out, nil
}
func decodeRows(data []byte) ([]map[string]any, error) {
	if strings.TrimSpace(string(data)) == "" {
		return []map[string]any{}, nil
	}
	var rows []map[string]any
	d := json.NewDecoder(strings.NewReader(string(data)))
	d.UseNumber()
	err := d.Decode(&rows)
	return rows, err
}
func quote(s string) string { return "'" + strings.ReplaceAll(s, "'", "''") + "'" }

func (b *Broker) Snapshot() (*Snapshot, error) {
	temp, err := os.MkdirTemp(b.State, "snapshot-")
	if err != nil {
		return nil, err
	}
	defer os.RemoveAll(temp)
	files := []string{"Daijishou.db", "Daijishou.db-wal", "Daijishou.db-journal", "Widget.db", "Widget.db-wal", "Widget.db-journal", "preferences.xml"}
	// Before/after identities cover BOTH databases and preferences as one copy window.
	before := map[string]string{}
	for _, name := range files {
		st, e := os.Lstat(b.source(name))
		if os.IsNotExist(e) && strings.Contains(name, "db-") {
			continue
		}
		if e != nil {
			return nil, e
		}
		if !st.Mode().IsRegular() {
			return nil, errors.New("unsafe source file")
		}
		before[name] = identity(st)
	}
	for name := range before {
		if err = copyFile(b.source(name), filepath.Join(temp, name), false); err != nil {
			return nil, err
		}
	}
	for _, name := range files {
		st, e := os.Lstat(b.source(name))
		if os.IsNotExist(e) {
			if _, had := before[name]; !had {
				continue
			}
		}
		if e != nil || identity(st) != before[name] {
			return nil, errors.New("source changed during snapshot; retry")
		}
	}
	s := &Snapshot{Version: 1, Tables: map[string][]map[string]any{}, Sequences: map[string]int64{}, JournalModes: map[string]string{}}
	shapeOK := true
	for _, db := range []string{"Daijishou.db", "Widget.db"} {
		path := filepath.Join(temp, db)
		check, e := b.sql(path, "PRAGMA trusted_schema=OFF; PRAGMA quick_check;")
		if e != nil {
			return nil, e
		}
		checked, e := decodeRows(check)
		if e != nil || len(checked) != 1 || checked[0]["quick_check"] != "ok" {
			return nil, errors.New("snapshot integrity check failed")
		}
		raw, e := b.sql(path, "SELECT identity_hash FROM room_master_table WHERE id=42;")
		if e != nil {
			return nil, e
		}
		r, e := decodeRows(raw)
		if e != nil || len(r) != 1 {
			return nil, errors.New("Room identity unavailable")
		}
		h, _ := r[0]["identity_hash"].(string)
		if db == "Daijishou.db" {
			s.LibraryHash = h
		} else {
			s.WidgetHash = h
		}
		dbName := "library"
		if db == "Widget.db" {
			dbName = "widgets"
		}
		raw, e = b.sql(path, "PRAGMA journal_mode;")
		if e != nil {
			return nil, e
		}
		r, e = decodeRows(raw)
		if e != nil || len(r) != 1 {
			return nil, errors.New("journal mode unavailable")
		}
		s.JournalModes[dbName], _ = r[0]["journal_mode"].(string)
		names := []string{}
		for table, spec := range tables {
			if spec.DB == dbName {
				names = append(names, table)
			}
		}
		sort.Strings(names)
		for _, name := range names {
			info, e := b.sql(path, "PRAGMA table_info(\""+name+"\");")
			if e != nil {
				return nil, e
			}
			cols, e := decodeRows(info)
			if e != nil {
				return nil, e
			}
			want := tables[name].Columns
			if len(cols) != len(want) {
				shapeOK = false
			} else {
				for i, col := range cols {
					if col["name"] != want[i] {
						shapeOK = false
					}
				}
			}
			raw, e = b.sql(path, "PRAGMA trusted_schema=OFF; SELECT * FROM \""+name+"\" ORDER BY id;")
			if e != nil {
				continue
			} // Unknown schemas remain read-only and may omit tables.
			r, e = decodeRows(raw)
			if e != nil {
				return nil, e
			}
			s.Tables[name] = r
		}
		raw, e = b.sql(path, "SELECT name,seq FROM sqlite_sequence;")
		if e == nil {
			r, _ = decodeRows(raw)
			for _, row := range r {
				n, _ := row["name"].(string)
				v, _ := strconv.ParseInt(fmt.Sprint(row["seq"]), 10, 64)
				s.Sequences[n] = v
			}
		}
	}
	data, err := readPlain(filepath.Join(temp, "preferences.xml"), 2<<20)
	if err != nil {
		return nil, err
	}
	s.Preferences, err = parsePrefs(data)
	if err != nil {
		return nil, err
	}
	s.Known = s.LibraryHash == LibraryHash && s.WidgetHash == WidgetHash && shapeOK
	if s.Known {
		for name := range tables {
			if _, ok := s.Tables[name]; !ok {
				return nil, errors.New("known Room hash but missing table")
			}
		}
	}
	raw, err := json.Marshal(s)
	if err != nil {
		return nil, err
	}
	hash := sha256.Sum256(raw)
	s.Etag = hex.EncodeToString(hash[:])
	return s, nil
}

func (b *Broker) Publish(reply Reply) error {
	reply.Version = 1
	return putJSON(filepath.Join(b.Stage, "state.json"), reply, b.stageMeta)
}

func identity(st os.FileInfo) string {
	if st == nil {
		return ""
	}
	s := st.Sys().(*syscall.Stat_t)
	return fmt.Sprintf("%d:%d:%d:%d:%d:%d:%d", s.Dev, s.Ino, s.Size, s.Mtim.Sec, s.Mtim.Nsec, s.Ctim.Sec, s.Ctim.Nsec)
}
