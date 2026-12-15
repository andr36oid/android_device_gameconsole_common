package setup

import (
	"errors"
	"os"
	"strings"
	"testing"
)

// firstStartPM fakes pm for the first start: the packages in pk are installed, disable and
// enable work unless failing names the action, resolve-activity answers home.
func firstStartPM(t *testing.T, f *fake, pk map[string]string, failing, home string, check func(a []string)) {
	f.handlers["pm"] = func(a []string) (string, error) {
		if check != nil {
			check(a)
		}
		switch a[0] {
		case "list":
			if vc, ok := pk[a[3]]; ok {
				return "package:" + a[3] + " versionCode:" + vc, nil
			}
			return "", nil
		case "resolve-activity":
			return home, nil
		case "disable":
			if failing == "disable" {
				return "failed", errors.New("disable failed")
			}
			return "new state: disabled", nil
		case "enable":
			return "new state: enabled", nil
		case "install":
			if failing == "install" {
				return "failed", errors.New("install failed")
			}
		}
		return "", nil
	}
}

func TestFirstStartYasaburoHandoff(t *testing.T) {
	for _, failure := range []string{"", "disable", "install"} {
		t.Run("failure="+failure, func(t *testing.T) {
			f := newFake()
			s, _ := newSetup(t, f)
			write(t, s.FirstStartAPK, "apk")
			pk := map[string]string{pkgOf(yasaburoHome): "4"}
			firstStartPM(t, f, pk, failure, "", func(a []string) {
				if a[0] == "disable" && a[3] == yasaburoHome && !sys_exists(s.state(yasaburoHiddenMk)) {
					t.Fatal("missing recovery marker before disabling HOME")
				}
			})
			s.FirstStart()
			calls := strings.Join(f.calls, "\n")
			hide := strings.Index(calls, "pm disable --user 0 "+yasaburoHome)
			install := strings.Index(calls, "pm install -r --user 0 "+s.FirstStartAPK)
			if hide < 0 || (install >= 0 && hide > install) {
				t.Fatal("HOME alias must be hidden before first-start install", calls)
			}
			if strings.Contains(calls, "pm disable --user 0 "+pkgOf(yasaburoHome)+"/org.andr36oid.yasaburo.MainActivity") {
				t.Fatal("app-list entry was disabled")
			}
			// the old homes are not part of the image: nothing is run against them
			if strings.Contains(calls, pkgOf(djHome)+"/") || strings.Contains(calls, pkgOf(simpleUIHome)+"/") ||
				strings.Contains(calls, roleHome+" "+pkgOf(djHome)) {
				t.Fatal("pm or role run against Daijishou or Simple UI", calls)
			}
			if !sys_exists(s.state(firstDoneMk)) {
				t.Fatal("first start not marked done")
			}
			if failure == "" {
				if !sys_exists(s.state(yasaburoHiddenMk)) || !strings.Contains(calls, roleHome+" "+fsPkg) {
					t.Fatal("missing recovery marker or first-start home role", calls)
				}
				// A cut after hiding, or an uninstalled tutorial, is repaired next boot.
				f.reset()
				s.FirstStart()
				calls = strings.Join(f.calls, "\n")
			} else if failure == "disable" && install >= 0 {
				t.Fatal("installed temporary home after failing to hide Yasaburo")
			}
			if sys_exists(s.state(yasaburoHiddenMk)) || !strings.Contains(calls, "pm enable --user 0 "+yasaburoHome) ||
				!strings.Contains(calls, roleHome+" "+pkgOf(yasaburoHome)) {
				t.Fatal("recovery must show Yasaburo again and give it the home role", calls)
			}
		})
	}
}

// While the first-start launcher is installed, Yasaburo stays hidden.
func TestFirstStartRepairWaitsForLauncher(t *testing.T) {
	f := newFake()
	s, _ := newSetup(t, f)
	write(t, s.state(yasaburoHiddenMk), "")
	write(t, s.state(firstDoneMk), "")
	firstStartPM(t, f, map[string]string{pkgOf(yasaburoHome): "4", fsPkg: "1"}, "", "", nil)
	s.FirstStart()
	if f.count("pm enable") != 0 || f.count("cmd role") != 0 || !sys_exists(s.state(yasaburoHiddenMk)) {
		t.Fatal("Yasaburo shown while the first-start launcher is home", f.calls)
	}
}

func TestFirstStartYasaburoMissing(t *testing.T) {
	f := newFake()
	s, _ := newSetup(t, f)
	write(t, s.FirstStartAPK, "apk")
	firstStartPM(t, f, map[string]string{}, "", "", nil)
	s.FirstStart()
	if _, err := os.Stat(s.state(yasaburoHiddenMk)); !os.IsNotExist(err) || f.count("pm disable") != 0 ||
		f.count("pm install") != 0 || f.count("cmd role") != 0 || f.count("pm enable") != 0 {
		t.Fatal("without Yasaburo nothing may be hidden, installed or given the role", f.calls)
	}
	if !sys_exists(s.state(firstDoneMk)) {
		t.Fatal("first start not marked done")
	}
}

func TestFirstStartRepairKeepsYasaburoChoice(t *testing.T) {
	f := newFake()
	s, _ := newSetup(t, f)
	write(t, s.state(yasaburoHiddenMk), "")
	write(t, s.state(firstDoneMk), "")
	firstStartPM(t, f, map[string]string{pkgOf(yasaburoHome): "4"}, "", "org.andr36oid.yasaburo/.HomeActivity", nil)
	s.FirstStart()
	if f.count("cmd role add-role-holder --user 0 "+roleHome+" "+pkgOf(yasaburoHome)) != 1 {
		t.Fatal("marker cleanup reset the user's selected home", f.calls)
	}
}

// A home picked in Android's default-app settings wins, also a third-party one.
func TestFirstStartRepairKeepsThirdPartyHome(t *testing.T) {
	f := newFake()
	s, _ := newSetup(t, f)
	write(t, s.state(yasaburoHiddenMk), "")
	write(t, s.state(firstDoneMk), "")
	firstStartPM(t, f, map[string]string{pkgOf(yasaburoHome): "4", "com.example.home": "1"}, "", "com.example.home/.Main", nil)
	s.FirstStart()
	if f.count("cmd role add-role-holder --user 0 "+roleHome+" com.example.home") != 1 || f.count("cmd role") != 1 {
		t.Fatal("the user's home was not kept", f.calls)
	}
}

// A console updated in the middle of its first start still has the marks of the homes the
// old image hid. They are dropped; only a home that is still installed is shown again.
func TestFirstStartOldMarkers(t *testing.T) {
	for _, djInstalled := range []bool{false, true} {
		name := "daijishou-gone"
		if djInstalled {
			name = "daijishou-installed"
		}
		t.Run(name, func(t *testing.T) {
			f := newFake()
			s, _ := newSetup(t, f)
			write(t, s.state(djHiddenMk), "")
			write(t, s.state(laHiddenMk), "")
			write(t, s.state(firstDoneMk), "")
			pk := map[string]string{pkgOf(yasaburoHome): "4"}
			if djInstalled {
				pk[pkgOf(djHome)] = "90"
			}
			firstStartPM(t, f, pk, "", "", nil)
			s.FirstStart()
			if sys_exists(s.state(djHiddenMk)) || sys_exists(s.state(laHiddenMk)) {
				t.Fatal("old markers left", f.calls)
			}
			if f.count("pm enable --user 0 "+simpleUIHome) != 0 || f.count("cmd role add-role-holder --user 0 "+roleHome+" "+pkgOf(simpleUIHome)) != 0 {
				t.Fatal("pm run against the missing Simple UI", f.calls)
			}
			if got := f.count("pm enable --user 0 " + djHome); (got == 1) != djInstalled {
				t.Fatal("Daijishou enabled again only when installed", f.calls)
			}
			if f.count("cmd role add-role-holder --user 0 "+roleHome+" "+pkgOf(yasaburoHome)) != 1 {
				t.Fatal("home role not given to Yasaburo", f.calls)
			}
		})
	}
}

// homeRoleAgain never names a package that is not installed.
func TestHomeRoleAgainInstalledOnly(t *testing.T) {
	for _, c := range []struct {
		name, stored, want string
		pk                 map[string]string
	}{
		{"stored-missing", pkgOf(djHome), pkgOf(yasaburoHome), map[string]string{pkgOf(yasaburoHome): "4"}},
		{"stored-installed", pkgOf(djHome), pkgOf(djHome), map[string]string{pkgOf(yasaburoHome): "4", pkgOf(djHome): "90"}},
		{"stored-launcher-missing", pkgOf(simpleUIHome), pkgOf(yasaburoHome), map[string]string{pkgOf(yasaburoHome): "4"}},
		{"none", "", pkgOf(yasaburoHome), map[string]string{pkgOf(yasaburoHome): "4"}},
		{"nothing-installed", pkgOf(djHome), "", map[string]string{}},
	} {
		t.Run(c.name, func(t *testing.T) {
			f := newFake()
			s, _ := newSetup(t, f)
			if c.stored != "" {
				f.settings["global andr36oid_home"] = c.stored
			}
			// the setup wizard and Settings' fallback never count as a chosen home
			firstStartPM(t, f, c.pk, "", "com.android.settings/.FallbackHome", nil)
			s.homeRoleAgain()
			if c.want == "" {
				if f.count("cmd role") != 0 {
					t.Fatal("home role given without an installed home", f.calls)
				}
				return
			}
			if f.count("cmd role add-role-holder --user 0 "+roleHome+" "+c.want) != 1 || f.count("cmd role") != 1 {
				t.Fatal("home role", f.calls)
			}
		})
	}
}
