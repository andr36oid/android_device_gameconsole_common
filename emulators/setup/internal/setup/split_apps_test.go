package setup

import (
	"strings"
	"testing"
)

func TestSplitApps(t *testing.T) {
	f := newFake()
	s, _ := newSetup(t, f)
	f.props["ro.andr36oid.apps_sha256"] = strings.Repeat("a", 64)
	write(t, s.AutoapkDev, "")
	write(t, s.Mounts, "/dev/p13 "+s.Apps+" exfat ro 0 0\n")
	write(t, s.Apps+"/partial.apk", "data")
	f.settings["secure user_setup_complete"] = "1"
	if len(s.apksOnAutoapk()) != 0 || s.autoapkProblem() != "" {
		t.Fatal("unpublished apps visible or false card error")
	}
	s.DaijishouReady()
	if f.settings["global andr36oid_daijishou_ready"] != "1" {
		t.Fatal("skip blocked setup")
	}
	write(t, s.Apps+"/andr36oid-apps.json", "{}")
	if len(s.apksOnAutoapk()) != 1 || !s.appsWait() {
		t.Fatal("must wait for explicit choice after skip")
	}
	f.settings["global andr36oid_apps_chosen"] = "1"
	if s.appsWait() {
		t.Fatal("did not resume")
	}
}
