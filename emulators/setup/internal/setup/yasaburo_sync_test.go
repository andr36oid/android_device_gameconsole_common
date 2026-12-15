package setup

import (
	"context"
	"os"
	"path/filepath"
	"testing"
)

func TestYasaburoSyncNeverStopsHomeOrForeground(t *testing.T) {
	for _, c := range []struct {
		home, front string
		want        bool
	}{{djPkg, "org.andr36oid.yasaburo", false}, {"org.andr36oid.yasaburo", djPkg, false}, {"", "org.andr36oid.yasaburo", false}, {"android", "org.andr36oid.yasaburo", false}, {"org.andr36oid.yasaburo", "org.andr36oid.yasaburo", true}} {
		if mayStopDJ(c.home, c.front) != c.want {
			t.Fatalf("wrong stop policy: %+v", c)
		}
	}
}
func TestYasaburoSyncFindsRemoteAndIsolatedChildren(t *testing.T) {
	proc := t.TempDir()
	p := filepath.Join(proc, "123")
	if err := os.Mkdir(p, 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(p+"/status", []byte("Uid:\t99001\t99001\t99001\t99001\n"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(p+"/cmdline", []byte(djPkg+":isolated\x00"), 0600); err != nil {
		t.Fatal(err)
	}
	yes, err := djProcesses(proc, 10100)
	if err != nil || !yes {
		t.Fatal("isolated child missed", err)
	}
}

func TestYasaburoSyncFiltersNotifications(t *testing.T) {
	for _, name := range []string{"request.json", "Daijishou.db-wal", "Widget.db", "com.magneticchen.daijishou_preferences.xml"} {
		if !syncFileEvent(name) {
			t.Fatalf("missed %s", name)
		}
	}
	for _, name := range []string{"other.db", "Daijishou.db-shm", "state.json", ".sync-random", "other_preferences.xml"} {
		if syncFileEvent(name) {
			t.Fatalf("unrelated notification %s", name)
		}
	}
}

func TestUnreviewedSyncCannotAccessPhysicalAppData(t *testing.T) {
	f := newFake()
	s, _ := newSetup(t, f)
	s.AppData = "/must-not-inspect-physical-app-data"
	if s.yasaburoSyncAllowed() {
		t.Fatal("physical source access enabled before review")
	}
	if _, err := s.yasaburoBroker(); err != errSyncReview {
		t.Fatalf("source inspected before review guard: %v", err)
	}
	called := false
	s.WatchYasaburoSync(context.Background(), func() { called = true })
	if called {
		t.Fatal("unreviewed physical watcher scheduled sync")
	}
	f.props["ro.boot.andr36oid_vm"] = "1"
	if !s.yasaburoSyncAllowed() {
		t.Fatal("VM fixture proof is unavailable")
	}
}
