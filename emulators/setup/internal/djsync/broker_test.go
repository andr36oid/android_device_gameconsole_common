package djsync

import (
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func sampleBroker(t *testing.T) (*Broker, *Snapshot) {
	t.Helper()
	if os.Geteuid() != 0 {
		t.Skip("fixture owner preservation needs root")
	}
	sqlite, err := exec.LookPath("sqlite3")
	if err != nil {
		t.Skip("sqlite3 required")
	}
	root := t.TempDir()
	data := filepath.Join(root, "apps")
	dj := filepath.Join(data, Package)
	ya := filepath.Join(data, Yasaburo)
	for _, dir := range []string{filepath.Join(dj, "databases"), filepath.Join(dj, "shared_prefs"), ya} {
		if err = os.MkdirAll(dir, 0700); err != nil {
			t.Fatal(err)
		}
	}
	if err = os.Chown(ya, 10101, 10101); err != nil {
		t.Fatal(err)
	}
	sample := "/andr36oid/work/reports/open-frontend/daijisho-db/dj"
	for _, name := range []string{"Daijishou.db", "Widget.db"} {
		dst := filepath.Join(dj, "databases", name)
		if err = copyFile(filepath.Join(sample, name), dst, false); err != nil {
			t.Fatal(err)
		}
		if err = applyMeta(dst, fileMeta{UID: 10100, GID: 10100, Mode: 0660}); err != nil {
			t.Fatal(err)
		}
	}
	pref := filepath.Join(dj, "shared_prefs", Package+"_preferences.xml")
	if err = copyFile(filepath.Join(sample, Package+"_preferences.xml"), pref, false); err != nil {
		t.Fatal(err)
	}
	if err = applyMeta(pref, fileMeta{UID: 10100, GID: 10100, Mode: 0660}); err != nil {
		t.Fatal(err)
	}
	b, err := New(Config{AppData: data, State: filepath.Join(root, "state"), Stage: filepath.Join(root, "stage"), SQLite: sqlite, PrepareWrite: func() (bool, error) { return true, nil }, StillStopped: func() bool { return true }, Now: func() time.Time { return time.Now().UTC() }})
	if err != nil {
		t.Fatal(err)
	}
	snap, err := b.Snapshot()
	if err != nil {
		t.Fatal(err)
	}
	if !snap.Known {
		t.Fatal("sample pair must be known")
	}
	return b, snap
}

func sendRequest(t *testing.T, b *Broker, r Request) {
	t.Helper()
	if err := putJSON(filepath.Join(b.Stage, "requests", "request.json"), r, b.appMeta); err != nil {
		t.Fatal(err)
	}
}
func response(t *testing.T, b *Broker) Reply {
	t.Helper()
	data, err := readPlain(filepath.Join(b.Stage, "state.json"), 64<<20)
	if err != nil {
		t.Fatal(err)
	}
	var reply Reply
	if err = json.Unmarshal(data, &reply); err != nil {
		t.Fatal(err)
	}
	return reply
}
func favoriteRequest(s *Snapshot) Request {
	return Request{Version: 1, Sequence: "favorite-one", Mode: "both", Etag: s.Etag, Changes: []Change{{Database: "library", Table: "PlayableItemEntity", ID: 1, Before: map[string]any{"is_favorite": int64(0)}, After: map[string]any{"is_favorite": int64(1)}}}}
}

func TestSampleSnapshotHasAllDataAndStableFingerprint(t *testing.T) {
	b, s := sampleBroker(t)
	again, err := b.Snapshot()
	if err != nil {
		t.Fatal(err)
	}
	if s.Etag != again.Etag {
		t.Fatal("unchanged source must have stable logical fingerprint")
	}
	if len(s.Tables["PlatformEntity"]) != 11 || len(s.Tables["PlayerEntity"]) != 260 || len(s.Preferences) != 42 {
		t.Fatal("sample inventory was lost")
	}
	if _, err = os.Stat(b.source("Daijishou.db") + "-shm"); err == nil {
		t.Fatal("read-only export created a live shm file")
	}
}

func TestGuardedTransactionBackupMetadataAndRestore(t *testing.T) {
	b, s := sampleBroker(t)
	before, err := metadata(b.source("Daijishou.db"))
	if err != nil {
		t.Fatal(err)
	}
	r := favoriteRequest(s)
	r.Changes = append(r.Changes, Change{Database: "widgets", Table: "WidgetInstanceEntity", ID: 1, Before: map[string]any{"position": int64(0)}, After: map[string]any{"position": int64(9)}})
	old := s.Preferences["make_button_sound"]
	r.Preferences = []PrefChange{{Name: "make_button_sound", Before: &old, After: Preference{Type: "boolean", Value: false}}}
	sendRequest(t, b, r)
	if err = b.Handle(); err != nil {
		t.Fatal(err)
	}
	reply := response(t, b)
	if reply.Status != "applied" || !backupPattern.MatchString(reply.Backup) {
		t.Fatalf("wrong reply: %+v", reply)
	}
	if reply.Snapshot.LibraryHash != LibraryHash || reply.Snapshot.WidgetHash != WidgetHash {
		t.Fatal("Room identity changed")
	}
	if reply.Snapshot.Tables["PlayableItemEntity"][0]["is_favorite"].(float64) != 1 {
		t.Fatal("favorite not written")
	}
	if reply.Snapshot.Tables["WidgetInstanceEntity"][0]["position"].(float64) != 9 {
		t.Fatal("widget transaction not written")
	}
	if reply.Snapshot.Preferences["make_button_sound"].Value != false {
		t.Fatal("preference not written")
	}
	after, err := metadata(b.source("Daijishou.db"))
	if err != nil {
		t.Fatal(err)
	}
	if before.UID != after.UID || before.GID != after.GID || before.Mode != after.Mode {
		t.Fatal("file attributes changed")
	}
	if err = b.RestoreBackup(reply.Backup); err != nil {
		t.Fatal(err)
	}
	raw, err := readPlain(b.source("Daijishou.db"), 512<<20)
	if err != nil {
		t.Fatal(err)
	}
	_ = raw
	got, err := b.Snapshot()
	if err != nil {
		t.Fatal(err)
	}
	if got.Tables["PlayableItemEntity"][0]["is_favorite"] != json.Number("0") {
		t.Fatal("backup did not restore favourite")
	}
}

func TestUnknownPairAndBusyHomeNeverReachWriter(t *testing.T) {
	b, s := sampleBroker(t)
	calls := 0
	b.PrepareWrite = func() (bool, error) { calls++; return false, nil }
	sendRequest(t, b, favoriteRequest(s))
	if err := b.Handle(); err != nil {
		t.Fatal(err)
	}
	if response(t, b).Status != "queued" || calls != 1 {
		t.Fatal("busy HOME was not queued")
	}
	if _, err := b.sql(b.source("Widget.db"), "UPDATE room_master_table SET identity_hash='unknown' WHERE id=42;"); err != nil {
		t.Fatal(err)
	}
	unknown, err := b.Snapshot()
	if err != nil {
		t.Fatal(err)
	}
	r := favoriteRequest(unknown)
	r.Sequence = "unknown-one"
	sendRequest(t, b, r)
	before, err := metadata(b.source("Daijishou.db"))
	if err != nil {
		t.Fatal(err)
	}
	if err = b.Handle(); err != nil {
		t.Fatal(err)
	}
	after, err := metadata(b.source("Daijishou.db"))
	if err != nil {
		t.Fatal(err)
	}
	if calls != 1 || response(t, b).Status != "read_only" || before.SHA256 != after.SHA256 {
		t.Fatal("unknown schema reached writer")
	}
}

func TestLateProcessRollsBackBothDatabases(t *testing.T) {
	b, s := sampleBroker(t)
	r := favoriteRequest(s)
	r.Sequence = "late-process"
	sendRequest(t, b, r)
	checks := 0
	b.StillStopped = func() bool { checks++; return checks == 1 }
	if err := b.Handle(); err != errGuard {
		t.Fatalf("want guard failure, got %v", err)
	}
	// Simulate a legitimate edit after the late process forced our rollback.
	if _, err := b.sql(b.source("Daijishou.db"), "UPDATE PlayableItemEntity SET name='Changed after rollback' WHERE id=1;"); err != nil {
		t.Fatal(err)
	}
	b.StillStopped = func() bool { return true }
	if err := b.Recover(); err != nil {
		t.Fatal(err)
	}
	after, err := b.Snapshot()
	if err != nil {
		t.Fatal(err)
	}
	if after.Tables["PlayableItemEntity"][0]["is_favorite"] != json.Number("0") {
		t.Fatal("late process allowed commit")
	}
	if after.Tables["PlayableItemEntity"][0]["name"] != "Changed after rollback" {
		t.Fatal("recovery overwrote a later legitimate edit after a known rollback")
	}

}

func TestOffRevocationAtPrecommitRollsBackQueuedWrite(t *testing.T) {
	b, before := sampleBroker(t)
	r := favoriteRequest(before)
	sendRequest(t, b, r)
	checks := 0
	b.StillStopped = func() bool {
		checks++
		if checks == 2 {
			off := r
			off.Sequence = "revoked-off"
			off.Mode = "off"
			off.Changes = nil
			sendRequest(t, b, off)
		}
		return true
	}
	if err := b.Handle(); err != errGuard {
		t.Fatalf("revoked write must roll back, got %v", err)
	}
	after, err := b.Snapshot()
	if err != nil {
		t.Fatal(err)
	}
	if before.Etag != after.Etag {
		t.Fatal("Off revocation committed a change")
	}
	if _, err = os.Stat(filepath.Join(b.State, "pending.json")); !os.IsNotExist(err) {
		t.Fatal("known rollback left a recovery marker")
	}
	if err = b.Handle(); err != nil {
		t.Fatal(err)
	}
	if response(t, b).Status != "off" {
		t.Fatal("revoked request did not stay Off")
	}
}

func TestUnsupportedColumnsAndSymlinkRequestAreRejected(t *testing.T) {
	b, s := sampleBroker(t)
	r := favoriteRequest(s)
	r.Changes[0].After["extra"] = "must remain untouched"
	sendRequest(t, b, r)
	if err := b.Handle(); err == nil {
		t.Fatal("unmapped column accepted")
	}
	path := filepath.Join(b.Stage, "requests", "request.json")
	if err := os.Remove(path); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(b.source("preferences.xml"), path); err != nil {
		t.Fatal(err)
	}
	if err := b.Handle(); err == nil {
		t.Fatal("symlink request accepted")
	}
}

func TestCellTextCannotBecomeSQLiteShellCommands(t *testing.T) {
	sql, err := literal("quote'\n.shell /system/bin/false\n")
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(sql, ".shell") || strings.Contains(sql, "\n") || !strings.HasPrefix(sql, "CAST(X'") {
		t.Fatal("text escaped SQL transport")
	}
}

func TestInvalidDomainsAndReferencesCannotReachBackupOrCommit(t *testing.T) {
	for _, tc := range []struct {
		name  string
		value any
	}{
		{"boolean", int64(2)}, {"text", "true"}, {"null", nil},
	} {
		t.Run(tc.name, func(t *testing.T) {
			b, s := sampleBroker(t)
			r := favoriteRequest(s)
			r.Changes[0].After["is_favorite"] = tc.value
			sendRequest(t, b, r)
			if err := b.Handle(); err == nil {
				t.Fatal("invalid boolean accepted")
			}
			if _, err := os.Lstat(filepath.Join(b.State, "backups")); !os.IsNotExist(err) {
				t.Fatal("invalid request made a backup")
			}
		})
	}
	b, s := sampleBroker(t)
	r := favoriteRequest(s)
	r.Changes[0].After = map[string]any{"custom_player_id": int64(999999)}
	r.Changes[0].Before = map[string]any{"custom_player_id": nil}
	sendRequest(t, b, r)
	if err := b.Handle(); err == nil {
		t.Fatal("dangling player reference committed")
	}
	b.StillStopped = func() bool { return true }
	if err := b.Recover(); err != nil {
		t.Fatal(err)
	}
	after, err := b.Snapshot()
	if err != nil {
		t.Fatal(err)
	}
	if after.Tables["PlayableItemEntity"][0]["custom_player_id"] != nil {
		t.Fatal("bad reference survived rollback")
	}
}

func TestAppliedReplayDoesNotWriteAgainAndOffDoesNotReadSource(t *testing.T) {
	b, s := sampleBroker(t)
	sendRequest(t, b, favoriteRequest(s))
	if err := b.Handle(); err != nil {
		t.Fatal(err)
	}
	first := response(t, b)
	before, err := metadata(b.source("Daijishou.db"))
	if err != nil {
		t.Fatal(err)
	}
	b.PrepareWrite = func() (bool, error) { t.Fatal("replayed request reached writer"); return false, nil }
	if err = b.Handle(); err != nil {
		t.Fatal(err)
	}
	after, err := metadata(b.source("Daijishou.db"))
	if err != nil {
		t.Fatal(err)
	}
	if response(t, b).Backup != first.Backup || before.SHA256 != after.SHA256 {
		t.Fatal("replay changed data or backup")
	}
	r := favoriteRequest(s)
	r.Sequence = "off"
	r.Mode = "off"
	sendRequest(t, b, r)
	if err = os.Remove(b.source("Daijishou.db")); err != nil {
		t.Fatal(err)
	}
	if err = b.Handle(); err != nil {
		t.Fatal("off attempted a snapshot", err)
	}
	if response(t, b).Status != "off" {
		t.Fatal("off ignored")
	}
}

func TestRecoveryNeverOverwritesAnUnknownSchema(t *testing.T) {
	b, s := sampleBroker(t)
	id, _, err := b.backup(s)
	if err != nil {
		t.Fatal(err)
	}
	if err = putJSON(filepath.Join(b.State, "pending.json"), pendingTransaction{Backup: id, Sequence: "power-cut"}, fileMeta{UID: 0, GID: 0, Mode: 0600}); err != nil {
		t.Fatal(err)
	}
	if _, err = b.sql(b.source("Widget.db"), "UPDATE room_master_table SET identity_hash='new-version' WHERE id=42;"); err != nil {
		t.Fatal(err)
	}
	before, err := metadata(b.source("Widget.db"))
	if err != nil {
		t.Fatal(err)
	}
	if err = b.Recover(); err == nil {
		t.Fatal("unknown schema recovery wrote")
	}
	after, err := metadata(b.source("Widget.db"))
	if err != nil {
		t.Fatal(err)
	}
	if before.SHA256 != after.SHA256 {
		t.Fatal("recovery changed unknown database")
	}
	if _, err = os.Stat(filepath.Join(b.State, "pending.json")); err != nil {
		t.Fatal("lost pending backup")
	}
}

// Optional fixture exchange with the Android-store adapter tests. The files are
// supplied by the host test runner, never by the app-facing root protocol.
func TestAndroidAdapterRequestAgainstActualRoomSchemas(t *testing.T) {
	path := os.Getenv("A36_DJSYNC_ADAPTER_REQUEST")
	if path == "" {
		t.Skip("Android adapter exchange not requested")
	}
	b, s := sampleBroker(t)
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	var request Request
	decoder := json.NewDecoder(strings.NewReader(string(data)))
	decoder.UseNumber()
	if err = decoder.Decode(&request); err != nil {
		t.Fatal(err)
	}
	request.Etag = s.Etag
	sendRequest(t, b, request)
	if err = b.Handle(); err != nil {
		t.Fatal(err)
	}
	reply := response(t, b)
	if reply.Status != "applied" || reply.Snapshot.LibraryHash != LibraryHash || reply.Snapshot.WidgetHash != WidgetHash {
		t.Fatalf("bad adapter result %+v", reply)
	}
	if err = putJSON(os.Getenv("A36_DJSYNC_ADAPTER_REPLY"), reply, fileMeta{UID: 0, GID: 0, Mode: 0600}); err != nil {
		t.Fatal(err)
	}
	if err = b.RestoreBackup(reply.Backup); err != nil {
		t.Fatal(err)
	}
	restored, err := b.Snapshot()
	if err != nil {
		t.Fatal(err)
	}
	if restored.Etag != s.Etag {
		t.Fatal("adapter transaction backup did not restore the complete sample")
	}
}

func TestNoRequestDefaultsOffWithoutReadingAnySource(t *testing.T) {
	b, _ := sampleBroker(t)
	if err := os.Rename(filepath.Join(b.AppData, Package), filepath.Join(b.AppData, "source-must-not-be-read")); err != nil {
		t.Fatal(err)
	}
	b.PrepareWrite = func() (bool, error) { t.Fatal("default Off reached writer"); return false, nil }
	if err := b.Handle(); err != nil {
		t.Fatal("default Off touched missing source", err)
	}
	reply := response(t, b)
	if reply.Status != "off" || reply.Snapshot != nil {
		t.Fatal("default Off read a snapshot")
	}
}
