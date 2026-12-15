package setup

import (
	"os"
	"strings"
	"testing"

	"andr36oid/gcsetup/internal/fsx"
)

// Reset one player's settings to our defaults, keeping saves (owner pick 2026-12-13).
func TestResetRetroArchCore(t *testing.T) {
	f := newFake()
	s, _ := newSetup(t, f)
	cfg := s.raExt() + "/config"
	write(t, s.raCfg(), "input_remapping_directory = \""+s.Media+"/RetroArch/config/remaps\"\n")
	write(t, cfg+"/Snes9x/Snes9x.opt", "snes9x_overclock = \"on\"\n")
	write(t, cfg+"/Snes9x/Snes9x.cfg", "video_shader_enable = \"true\"\n")
	write(t, cfg+"/Snes9x/Chrono Trigger.opt", "snes9x_audio = \"x\"\n")
	write(t, cfg+"/Snes9x/snes.cfg", "content dir override\n")
	write(t, cfg+"/Snes9x 2010/Snes9x 2010.opt", "kept\n")
	write(t, s.Media+"/RetroArch/config/remaps/Snes9x/Snes9x.rmp", "input_player1_btn_a = \"1\"\n")
	write(t, s.Media+"/RetroArch/config/remaps/Snes9x/Chrono Trigger.rmp", "x\n")
	write(t, s.Media+"/RetroArch/saves/Chrono Trigger.srm", "save")
	write(t, s.Media+"/RetroArch/states/Snes9x/Chrono Trigger.state", "state")
	// our seeded file for this core, changed by the player: the reset gives ours back
	must(t, os.MkdirAll(s.raOwn(), 0o700))
	m := s.raManifest()
	must(t, m.set(fsx.SHA1Bytes([]byte("ours")), "games/Snes9x/Chrono Trigger.opt"))
	must(t, m.set(fsx.SHA1Bytes([]byte("other")), "games/Snes9x 2010/Some Game.opt"))

	code, err := s.ResetPlayer("retroarch:Snes9x")
	if err != nil || code != "done" {
		t.Fatalf("reset: %q %v", code, err)
	}
	for _, gone := range []string{cfg + "/Snes9x/Snes9x.opt", cfg + "/Snes9x/Snes9x.cfg", cfg + "/Snes9x/Chrono Trigger.opt",
		cfg + "/Snes9x/snes.cfg", s.Media + "/RetroArch/config/remaps/Snes9x/Snes9x.rmp",
		s.Media + "/RetroArch/config/remaps/Snes9x/Chrono Trigger.rmp"} {
		if sys_exists(gone) {
			t.Errorf("still there: %s", gone)
		}
	}
	for _, kept := range []string{cfg + "/Snes9x 2010/Snes9x 2010.opt", s.Media + "/RetroArch/saves/Chrono Trigger.srm",
		s.Media + "/RetroArch/states/Snes9x/Chrono Trigger.state"} {
		if !sys_exists(kept) {
			t.Errorf("removed: %s", kept)
		}
	}
	lines := strings.Join(m.lines(), "\n")
	if strings.Contains(lines, "games/Snes9x/") || !strings.Contains(lines, "games/Snes9x 2010/") {
		t.Errorf("manifest after reset: %q", lines)
	}
}

func TestResetPlayerRejectsOddNames(t *testing.T) {
	f := newFake()
	s, _ := newSetup(t, f)
	write(t, s.raCfg(), "")
	write(t, s.raExt()+"/config/Snes9x/Snes9x.opt", "x\n")
	for _, bad := range []string{"retroarch:", "retroarch:..", "retroarch:../config", "retroarch:a/b", "retroarch:remaps",
		"retroarch:Missing Core", "something", "ppsspp:x"} {
		if code, _ := s.ResetPlayer(bad); code == "done" {
			t.Errorf("%q reset", bad)
		}
	}
	if !sys_exists(s.raExt() + "/config/Snes9x/Snes9x.opt") {
		t.Fatal("a refused request removed a file")
	}
}

func TestResetPPSSPP(t *testing.T) {
	f := newFake()
	s, _ := newSetup(t, f)
	pkg := "org.ppsspp.ppsspp"
	write(t, s.Base+"/ppsspp/ppsspp.ini", "[Graphics]\nGraphicsBackend = 0 (OPENGL)\nFrameSkip = 2\n")
	write(t, s.Base+"/ppsspp/controls.ini", "[ControlMapping]\nUp = 10-19\n")
	write(t, s.ppData(pkg)+"/files/memstick_dir.txt", ppExtPublic(pkg))
	sys := s.ppExt(pkg) + "/PSP/SYSTEM"
	write(t, sys+"/ppsspp.ini", "[Graphics]\nFrameSkip = 0\nInternalResolution = 4\n")
	write(t, sys+"/controls.ini", "[ControlMapping]\nUp = 1-1\n")
	write(t, sys+"/ULUS10041_ppsspp.ini", "[Graphics]\nInternalResolution = 3\n")
	write(t, s.ppExt(pkg)+"/PSP/SAVEDATA/ULUS10041DATA00/DATA.BIN", "save")
	write(t, s.ppExt(pkg)+"/PSP/PPSSPP_STATE/ULUS10041_1.00_0.ppst", "state")

	code, err := s.ResetPlayer("ppsspp")
	if err != nil || code != "done" {
		t.Fatalf("reset: %q %v", code, err)
	}
	if got := read(t, sys+"/ppsspp.ini"); !strings.Contains(got, "FrameSkip = 2") {
		t.Errorf("ppsspp.ini not ours: %q", got)
	}
	if got := read(t, sys+"/controls.ini"); !strings.Contains(got, "Up = 10-19") {
		t.Errorf("controls.ini not ours: %q", got)
	}
	if sys_exists(sys + "/ULUS10041_ppsspp.ini") {
		t.Error("the game's own settings stayed")
	}
	for _, kept := range []string{s.ppExt(pkg) + "/PSP/SAVEDATA/ULUS10041DATA00/DATA.BIN", s.ppExt(pkg) + "/PSP/PPSSPP_STATE/ULUS10041_1.00_0.ppst"} {
		if !sys_exists(kept) {
			t.Errorf("removed: %s", kept)
		}
	}
}

func TestResetPlayerJob(t *testing.T) {
	f := newFake()
	s, _ := newSetup(t, f)
	write(t, s.raCfg(), "")
	write(t, s.raExt()+"/config/Snes9x/Snes9x.opt", "x\n")
	f.props[playerResetRequest] = "abc123:retroarch:Snes9x"
	s.ResetPlayerJob()
	if got := f.props[playerResetResult]; got != "abc123:done" {
		t.Fatalf("result %q", got)
	}
	f.props[playerResetRequest] = "bad token!:retroarch:Snes9x"
	s.ResetPlayerJob()
	if got := f.props[playerResetResult]; got != "abc123:done" {
		t.Fatalf("an invalid request answered: %q", got)
	}
}

// Yasaburo knows a player's core by its file (core:snes9x); RetroArch's folder is the info file's corename.
func TestResetRetroArchCoreByItsFile(t *testing.T) {
	f := newFake()
	s, _ := newSetup(t, f)
	write(t, s.raCfg(), "")
	write(t, s.raData()+"/info/snes9x_libretro.info", "display_name = \"Nintendo - SNES / SFC (Snes9x - Current)\"\ncorename = \"Snes9x\"\n")
	write(t, s.raExt()+"/config/Snes9x/Snes9x.opt", "x\n")
	if code, err := s.ResetPlayer("retroarch-core:snes9x"); code != "done" || err != nil {
		t.Fatalf("reset: %q %v", code, err)
	}
	if sys_exists(s.raExt() + "/config/Snes9x/Snes9x.opt") {
		t.Fatal("options stayed")
	}
	for _, bad := range []string{"retroarch-core:../x", "retroarch-core:missing", "retroarch-core:"} {
		if code, _ := s.ResetPlayer(bad); code == "done" {
			t.Errorf("%q reset", bad)
		}
	}
}
