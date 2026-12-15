package djsync

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strings"
	"time"
)

var errGuard = errors.New("write guard changed; transaction rolled back")

func (b *Broker) apply(request *Request, snapshot *Snapshot) (id string, err error) {
	if !snapshot.Known {
		return "", errors.New("unknown database pair is read-only")
	}
	if request.restore == "" {
		if err = validateSnapshotChanges(request, snapshot); err != nil {
			return "", err
		}
	}
	oldPrefs, err := readPlain(b.source("preferences.xml"), 2<<20)
	if err != nil {
		return "", err
	}
	prefChanges := map[string]Preference{}
	for _, change := range request.Preferences {
		old, present := snapshot.Preferences[change.Name]
		if (change.Before == nil && present) || (change.Before != nil && (!present || !same(*change.Before, old))) {
			return "", errors.New("preference changed since snapshot")
		}
		if change.Name == "apps_state" && present {
			if err = checkAppsState(old, change.After); err != nil {
				return "", err
			}
		}
		prefChanges[change.Name] = change.After
	}
	nextPrefs, err := editPrefs(oldPrefs, prefChanges)
	if err != nil {
		return "", err
	}
	id, manifest, err := b.backup(snapshot)
	if err != nil {
		return "", err
	}
	marker := filepath.Join(b.State, "pending.json")
	if err = putJSON(marker, pendingTransaction{Backup: id, Sequence: request.Sequence}, fileMeta{UID: 0, GID: 0, Mode: 0600}); err != nil {
		return id, err
	}
	defer func() {
		// A transaction rollback leaves the original data. Preserve the marker on any
		// later file/metadata failure so early recovery can restore the dated bundle.
		for _, name := range sourceFiles {
			m, ok := manifest.Files[name]
			if !ok && strings.Contains(name, "db-") {
				base := strings.SplitN(name, "-", 2)[0]
				m, ok = manifest.Files[base]
			}
			if ok {
				if _, e := os.Lstat(b.source(name)); e == nil {
					if e = applyMeta(b.source(name), m); e != nil && err == nil {
						err = e
					}
				}
			}
		}
	}()
	if request.restore != "" {
		if !b.StillStopped() {
			return id, errGuard
		}
		if err = b.restore(request.restore); err != nil {
			return id, err
		}
	} else {
		program, e := transactionSQL(request, b.source("Widget.db"))
		if e != nil {
			return id, e
		}
		if err = b.transaction(program, request.Sequence); err != nil {
			// No COMMIT was sent when the precommit guard failed. SQLite has
			// closed/rolled back before transaction returns. Do not later restore
			// an old backup over changes Daijisho makes after this rollback.
			if err == errGuard {
				if e := os.Remove(marker); e != nil {
					return id, e
				}
				if e := flushDir(b.State); e != nil {
					return id, e
				}
			}
			return id, err
		}
		if len(prefChanges) > 0 {
			if err = writeAtomic(b.source("preferences.xml"), nextPrefs, manifest.Files["preferences.xml"]); err != nil {
				return id, err
			}
		}
		// Room normally uses WAL. Reset both databases after the atomic attached-DB
		// rollback-journal commit; all data changes themselves were one transaction.
		mainMode, widgetMode := snapshot.JournalModes["library"], snapshot.JournalModes["widgets"]
		validMode := func(m string) bool { return m == "wal" || m == "delete" || m == "truncate" || m == "persist" }
		if !validMode(mainMode) || !validMode(widgetMode) {
			return id, errors.New("unsupported journal mode")
		}
		_, err = b.sql(b.source("Daijishou.db"), "ATTACH DATABASE "+quote(b.source("Widget.db"))+" AS widget; PRAGMA main.journal_mode="+mainMode+"; PRAGMA widget.journal_mode="+widgetMode+";")
		if err != nil {
			return id, err
		}
	}
	if err = os.Remove(marker); err != nil {
		return id, err
	}
	err = flushDir(b.State)
	return id, err
}

func transactionSQL(request *Request, widget string) (string, error) {
	var sql strings.Builder
	sql.WriteString("PRAGMA busy_timeout=1000; PRAGMA trusted_schema=OFF; ATTACH DATABASE " + quote(widget) + " AS widget;\n")
	sql.WriteString("PRAGMA main.wal_checkpoint(TRUNCATE); PRAGMA widget.wal_checkpoint(TRUNCATE); PRAGMA main.journal_mode=DELETE; PRAGMA widget.journal_mode=DELETE; BEGIN IMMEDIATE;\n")
	sql.WriteString("CREATE TEMP TABLE sync_guard(value INTEGER NOT NULL CHECK(value=1)); INSERT INTO sync_guard SELECT ((SELECT identity_hash FROM main.room_master_table WHERE id=42)=" + quote(LibraryHash) + " AND (SELECT identity_hash FROM widget.room_master_table WHERE id=42)=" + quote(WidgetHash) + ");\n")
	for _, change := range request.Changes {
		spec := tables[change.Table]
		database := "main"
		if spec.DB == "widgets" {
			database = "widget"
		}
		table := database + ".\"" + change.Table + "\""
		keys := []string{}
		values := change.After
		if change.Insert {
			values = map[string]any{}
			for k, v := range spec.Defaults {
				values[k] = v
			}
			for k, v := range change.After {
				values[k] = v
			}
			values["id"] = change.ID
			if change.Table == "PlayableItemEntity" {
				values["disjoint_set_primary_playable_item_id"] = change.ID
			}
		}
		for name := range values {
			keys = append(keys, name)
		}
		sort.Strings(keys)
		if change.Insert {
			fields := []string{}
			literals := []string{}
			for _, name := range keys {
				value, e := literal(values[name])
				if e != nil {
					return "", e
				}
				fields = append(fields, "\""+name+"\"")
				literals = append(literals, value)
			}
			sql.WriteString("INSERT INTO " + table + "(" + strings.Join(fields, ",") + ") VALUES(" + strings.Join(literals, ",") + ");\n")
		} else {
			updates := []string{}
			where := []string{fmt.Sprintf("id=%d", change.ID)}
			for _, name := range keys {
				value, e := literal(values[name])
				if e != nil {
					return "", e
				}
				updates = append(updates, "\""+name+"\"="+value)
			}
			beforeKeys := []string{}
			for name := range change.Before {
				beforeKeys = append(beforeKeys, name)
			}
			sort.Strings(beforeKeys)
			for _, name := range beforeKeys {
				value, e := literal(change.Before[name])
				if e != nil {
					return "", e
				}
				where = append(where, "\""+name+"\" IS "+value)
			}
			sql.WriteString("UPDATE " + table + " SET " + strings.Join(updates, ",") + " WHERE " + strings.Join(where, " AND ") + ";\n")
		}
		sql.WriteString("INSERT INTO sync_guard VALUES(changes()=1);\n")
	}

	// Check references after all inserts/updates, so caller ordering cannot create
	// dangling links even though Room does not declare foreign keys for every link.
	for _, c := range request.Changes {
		spec := tables[c.Table]
		db := "main"
		if spec.DB == "widgets" {
			db = "widget"
		}
		row := db + ".\"" + c.Table + "\""
		references := map[string]string{}
		switch c.Table {
		case "PlatformEntity":
			references["default_player_id"] = "main.PlayerEntity"
		case "PlayableItemEntity":
			references["attached_platform_id"] = "main.PlatformEntity"
			references["custom_player_id"] = "main.PlayerEntity"
		case "EventEntity":
			references["playable_item_id"] = "main.PlayableItemEntity"
			references["platform_id"] = "main.PlatformEntity"
			references["player_id"] = "main.PlayerEntity"
		case "PlayableItemToGenrePairEntity", "PinAndPlayWidgetInstanceEntity":
			references["playable_item_id"] = "main.PlayableItemEntity"
		}
		for column, target := range references {
			sql.WriteString(fmt.Sprintf("INSERT INTO sync_guard SELECT NOT EXISTS(SELECT 1 FROM %s AS r WHERE r.id=%d AND r.%s IS NOT NULL AND r.%s != 0 AND NOT EXISTS(SELECT 1 FROM %s AS t WHERE t.id=r.%s));\n", row, c.ID, column, column, target, column))
		}
		if c.Table == "WidgetInstanceEntity" {
			for kind, target := range map[string]string{"app_shortcut": "AppShortcutWidgetInstanceEntity", "pin_and_play": "PinAndPlayWidgetInstanceEntity", "image_block": "ImageBlockWidgetInstanceEntity"} {
				sql.WriteString(fmt.Sprintf("INSERT INTO sync_guard SELECT NOT EXISTS(SELECT 1 FROM widget.WidgetInstanceEntity AS r WHERE r.id=%d AND r.widget_id='%s' AND NOT EXISTS(SELECT 1 FROM widget.%s AS t WHERE t.id=r.widget_instance_id));\n", c.ID, kind, target))
			}
		}
	}
	return sql.String(), nil
}

func (b *Broker) transaction(sql, sequence string) error {
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, b.SQLite, "-bail", b.source("Daijishou.db"))
	input, err := cmd.StdinPipe()
	if err != nil {
		return err
	}
	output, err := cmd.StdoutPipe()
	if err != nil {
		return err
	}
	var errorsOut bytes.Buffer
	cmd.Stderr = &errorsOut
	if err = cmd.Start(); err != nil {
		return err
	}
	if _, err = io.WriteString(input, sql+"\n.print A36_DJSYNC_PREPARED\n"); err != nil {
		input.Close()
		_ = cmd.Wait()
		return err
	}
	scanner := bufio.NewScanner(output)
	prepared := false
	for scanner.Scan() {
		if scanner.Text() == "A36_DJSYNC_PREPARED" {
			prepared = true
			break
		}
	}
	guard := false
	if prepared && b.StillStopped() {
		current, e := b.request()
		guard = e == nil && current != nil && current.Sequence == sequence && current.Mode == "both"
	}
	if guard {
		_, err = io.WriteString(input, "COMMIT;\n.print A36_DJSYNC_COMMITTED\n")
	} else {
		_, err = io.WriteString(input, "ROLLBACK;\n")
	}
	input.Close()
	committed := false
	for scanner.Scan() {
		if scanner.Text() == "A36_DJSYNC_COMMITTED" {
			committed = true
		}
	}
	wait := cmd.Wait()
	if !guard {
		return errGuard
	}
	if err != nil {
		return err
	}
	if wait != nil || !committed {
		return fmt.Errorf("SQLite transaction failed: %v: %s", wait, errorsOut.String())
	}
	return nil
}

func checkAppsState(before, after Preference) error {
	old, ok := before.Value.(string)
	if !ok {
		return errors.New("invalid apps state")
	}
	next, ok := after.Value.(string)
	if !ok {
		return errors.New("invalid apps state")
	}
	var a, b map[string]json.RawMessage
	if json.Unmarshal([]byte(old), &a) != nil || json.Unmarshal([]byte(next), &b) != nil {
		return errors.New("invalid apps state JSON")
	}
	delete(a, "resolveInfoStringIdToLastOpenedTimestamp")
	delete(b, "resolveInfoStringIdToLastOpenedTimestamp")
	if !same(a, b) {
		return errors.New("unmapped apps state was changed")
	}
	return nil
}
