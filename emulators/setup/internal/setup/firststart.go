package setup

import (
	"os"
	"strings"

	"andr36oid/gcsetup/internal/fsx"
	"andr36oid/gcsetup/internal/sys"
)

// Yasaburō's home activity (its HOME alias). While the first-start launcher is home it is
// disabled, so the launcher is the only home app with priority 0. Daijishou and Simple UI
// were the image's home apps before Yasaburō; a console updated in the middle of its first
// start can still have their hidden marks.
const (
	yasaburoHome     = "org.andr36oid.yasaburo/org.andr36oid.yasaburo.HomeActivity"
	yasaburoHiddenMk = "firststart.yasaburo-hidden"
	djHome           = "com.magneticchen.daijishou/com.magneticchen.daijishou.activities.BootstrapActivity"
	djHiddenMk       = "firststart.daijishou-hidden"
	simpleUIHome     = "org.andr36oid.launcher/games.indiegesindel.sproutlauncher.MainActivity"
	laHiddenMk       = "firststart.launcher-hidden"
	fsPkg            = "org.andr36oid.firststart"
	roleHome         = "android.app.role.HOME"
	firstDoneMk      = "firststart.done"
)

func pkgOf(component string) string {
	if i := strings.IndexByte(component, '/'); i >= 0 {
		return component[:i]
	}
	return component
}

// showHome enables a home activity again and drops its hidden mark.
func (s *Setup) showHome(component, marker string) {
	out, err := s.R.Run("pm", "enable", "--user", "0", component)
	if err == nil && strings.HasSuffix(strings.TrimSpace(out), "enabled") {
		_ = os.Remove(s.state(marker))
		s.Log("home activity %s is enabled again", pkgOf(component))
		return
	}
	s.Log("enabling home activity %s failed: %s", pkgOf(component), out)
}

// unhide is showHome for a home that may be gone: pm never runs against a package that
// isn't installed, its mark is only dropped.
func (s *Setup) unhide(component, marker string) {
	if !sys.Exists(s.state(marker)) {
		return
	}
	if s.installedVC(pkgOf(component)) == "" {
		_ = os.Remove(s.state(marker))
		s.Log("home activity %s is not installed, its hidden mark is dropped", pkgOf(component))
		return
	}
	s.showHome(component, marker)
}

// homeRoleAgain: with the bundled home on again, the home role goes back to a home app.
// That writes the "always use" home entry, so Android doesn't ask which one to use.
func (s *Setup) homeRoleAgain() {
	home := ""
	// The guide restores HOME aliases before the marker cleanup on the next boot.
	// Preserve a choice made in Android's default-app settings meanwhile, including
	// third-party homes.
	if out, err := s.R.Run("pm", "resolve-activity", "--brief", "--components", "--user", "0",
		"-a", "android.intent.action.MAIN", "-c", "android.intent.category.HOME"); err == nil {
		current, component, ok := strings.Cut(strings.TrimSpace(out), "/")
		if ok && component != "" && !strings.ContainsAny(current, " \n\t") &&
			current != "android" && current != "com.android.settings" &&
			current != "org.lineageos.setupwizard" && current != fsPkg {
			home = current
		}
	}
	// Else a home stored by an older setup wizard, if that app is still installed; else
	// Yasaburō.
	if home == "" {
		if stored := pkgOf(s.Settings.Get("global", "andr36oid_home")); stored != "" && s.installedVC(stored) != "" {
			home = stored
		}
	}
	if home == "" && s.installedVC(pkgOf(yasaburoHome)) != "" {
		home = pkgOf(yasaburoHome)
	}
	if home == "" {
		s.Log("no installed home app to give the home role to")
		return
	}
	if out, err := s.R.Run("cmd", "role", "add-role-holder", "--user", "0", roleHome, home); err != nil {
		s.Log("giving %s the home role failed: %s", home, out)
	}
}

// FirstStart: the first-start launcher (org.andr36oid.firststart, FirstStart/ in the
// common device tree) is a tiny user app whose home activity opens the quick start
// guide's tutorial. It is installed while the setup wizard runs and made the only home
// app besides the wizard: Yasaburō's home activity is disabled first. So there is never a
// moment with two home apps of the same priority, and Android never asks which one to
// use, however fast the wizard is. If the wizard ends between disabling Yasaburō and the
// install, Settings' FallbackHome shows for a moment and hands over to the launcher as
// soon as it's installed.
// The guide undoes all of it when the tutorial is done. Only on the first start, once
// (the marker file), so an uninstall sticks.
func (s *Setup) FirstStart() {
	done := s.state(firstDoneMk)
	yasaburoHidden := s.state(yasaburoHiddenMk)

	// Repair, every start: a home stays hidden only while the first-start launcher is
	// there (a restart in the middle, or the guide didn't get to it). The Daijishou and
	// Simple UI marks are from an older image; those apps are only shown again if they
	// are still installed.
	if (sys.Exists(yasaburoHidden) || sys.Exists(s.state(djHiddenMk)) || sys.Exists(s.state(laHiddenMk))) &&
		s.installedVC(fsPkg) == "" {
		s.unhide(djHome, djHiddenMk)
		s.unhide(simpleUIHome, laHiddenMk)
		s.unhide(yasaburoHome, yasaburoHiddenMk)
		s.homeRoleAgain()
	}

	if !sys.IsFile(s.FirstStartAPK) || sys.Exists(done) {
		return
	}
	if s.setupDone() {
		s.Log("setup was done before, no first-start launcher")
		_ = fsx.Touch(done)
		return
	}
	// Without Yasaburō there is no home to hand over to after the tutorial
	if s.installedVC(pkgOf(yasaburoHome)) == "" {
		s.Log("Yasaburō is not installed, no first-start launcher")
		_ = fsx.Touch(done)
		return
	}

	// The marker first, so a restart right after this still gets repaired. Yasaburō stays
	// in app lists; only its separate HOME alias is hidden.
	_ = fsx.Touch(yasaburoHidden)
	out, err := s.R.Run("pm", "disable", "--user", "0", yasaburoHome)
	if err != nil || !strings.HasSuffix(strings.TrimSpace(out), "disabled") {
		s.Log("disabling Yasaburō's home activity failed, no first-start launcher: %s", out)
		s.showHome(yasaburoHome, yasaburoHiddenMk)
		s.homeRoleAgain()
		_ = fsx.Touch(done)
		return
	}
	if out, err := s.R.Run("pm", "install", "-r", "--user", "0", s.FirstStartAPK); err != nil {
		s.Log("installing the first-start launcher failed: %s", out)
		s.showHome(yasaburoHome, yasaburoHiddenMk)
		s.homeRoleAgain()
		_ = fsx.Touch(done)
		return
	}
	_ = fsx.Touch(done)
	// Not needed for it to be home (it's the only home app with priority 0), but keeps
	// the role in line with what is home
	if out, err := s.R.Run("cmd", "role", "add-role-holder", "--user", "0", roleHome, fsPkg); err != nil {
		s.Log("giving the first-start launcher the home role failed: %s", out)
	}
	s.Log("first-start launcher installed, it is the home app until the tutorial is done")
}
