package setup

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// Owner 2026-12-14 "Replace automatically" + "Copy settings across": a bundled app that is
// installed signed with another key is replaced by ours, and its own files come along.
func TestOtherKeyAppIsReplacedWithItsFiles(t *testing.T) {
	f := newFake()
	s, _ := newSetup(t, f)
	pkg := "com.flycast.emulator"
	data := filepath.Join(s.AppData, pkg)
	media := filepath.Join(s.Media, "Android", "data", pkg)
	write(t, filepath.Join(data, "shared_prefs", "prefs.xml"), "<map/>")
	write(t, filepath.Join(media, "files", "emu.cfg"), "[config]\nrend.MaliHwDepth = yes\n")
	write(t, filepath.Join(media, "files", "data", "MK-51117_vmu_save_A1.bin"), "save")
	var calls []string
	installs := 0
	f.handlers["pm"] = func(a []string) (string, error) {
		calls = append(calls, strings.Join(a, " "))
		switch a[0] {
		case "path":
			return "package:/data/app/~~x/" + pkg + "-1/base.apk", nil
		case "uninstall":
			os.RemoveAll(data)
			os.RemoveAll(media)
			return "Success", nil
		case "install":
			installs++
			if installs == 1 {
				return "Failure [INSTALL_FAILED_UPDATE_INCOMPATIBLE: Package " + pkg + " signatures do not match previously installed version; ignoring!]", errFake
			}
			os.MkdirAll(data, 0o751)
			return "Success", nil
		}
		return "", nil
	}
	s.installOne(install{"/fake/Flycast.apk", pkg, "100", false})
	if installs != 2 {
		t.Fatalf("want a second install after the other-key app went, calls %q", calls)
	}
	if !sys_exists(s.state("installed."+pkg)) || sys_exists(s.state("failed."+pkg)) {
		t.Errorf("the replacement counts as installed")
	}
	for _, want := range []string{
		filepath.Join(data, "shared_prefs", "prefs.xml"),
		filepath.Join(media, "files", "emu.cfg"),
		filepath.Join(media, "files", "data", "MK-51117_vmu_save_A1.bin"),
	} {
		if _, err := os.Stat(want); err != nil {
			t.Errorf("not carried across: %s", want)
		}
	}
	if b, _ := os.ReadFile(filepath.Join(media, "files", "emu.cfg")); !strings.Contains(string(b), "MaliHwDepth = yes") {
		t.Errorf("emu.cfg content lost: %q", b)
	}
	// once everything is back, the copy set aside is not kept as well: an emulator's Android/data can hold
	// gigabytes of saves and states (2026-12-15, BigNug: the copy stayed after "carried across")
	if sys_exists(s.state("otherkey/" + pkg)) {
		t.Errorf("the set-aside copy stayed after a successful replacement: %s", s.state("otherkey/"+pkg))
	}
}

func TestOtherKeySystemAppIsLeftAlone(t *testing.T) {
	f := newFake()
	s, _ := newSetup(t, f)
	var uninstalled bool
	f.handlers["pm"] = func(a []string) (string, error) {
		switch a[0] {
		case "path":
			return "package:/system/app/Thing/Thing.apk", nil
		case "uninstall":
			uninstalled = true
		case "install":
			return "Failure [INSTALL_FAILED_UPDATE_INCOMPATIBLE: signatures do not match]", errFake
		}
		return "", nil
	}
	s.installOne(install{"/fake/Thing.apk", "org.thing", "1", false})
	if uninstalled {
		t.Errorf("an app on the system partition must not be uninstalled")
	}
}

func TestOtherFailuresDoNotUninstall(t *testing.T) {
	f := newFake()
	s, _ := newSetup(t, f)
	var uninstalled bool
	f.handlers["pm"] = func(a []string) (string, error) {
		switch a[0] {
		case "uninstall":
			uninstalled = true
		case "install":
			return "Failure [INSTALL_FAILED_INSUFFICIENT_STORAGE]", errFake
		}
		return "", nil
	}
	s.installOne(install{"/fake/Big.apk", "org.big", "1", false})
	if uninstalled {
		t.Errorf("only a key mismatch replaces the installed app")
	}
}

var errFake = errors.New("pm failed")
