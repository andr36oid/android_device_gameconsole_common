package setup

import (
	"os"
	"strings"
	"testing"
)

func TestPPSSPPPresets(t *testing.T) {
	s, _ := newSetup(t, newFake())
	root := s.ppExt(ppPkg)
	dir := root + "/PSP/SYSTEM/"
	ini := "[CPU]\nCPUCore = 3\nCPUSpeed = 0\n[Graphics]\nFrameSkip = 2\nUnlockFrameRate = True\n"
	write(t, s.ppData(ppPkg)+"/files/memstick_dir.txt", ppExtPublic(ppPkg))
	write(t, dir+"ppsspp.ini", ini)
	existing := dir + "UCES00842_ppsspp.ini"
	write(t, existing, strings.Replace(ini, "CPUSpeed = 0", "CPUSpeed = 150", 1))
	custom := dir + "UCUS98737_ppsspp.ini"
	write(t, custom, "[CPU]\nCPUCore = 2\n")
	s.PPSSPPGameConfigs()
	check := func(f, key string) {
		t.Helper()
		if !strings.Contains(read(t, f), key) {
			t.Fatal(f, key)
		}
	}
	check(existing, "CPUCore = 1")
	check(existing, "CPUSpeed = 150")
	check(custom, "CPUCore = 2")
	check(dir+"ppsspp.ini", "CPUCore = 3")
	ghost := dir + "NPHG00092_ppsspp.ini"
	check(ghost, "CPUCore = 1")
	check(ghost, "FrameSkip = 2")
	check(existing, "UnlockFrameRate = True")
	for _, id := range []string{"NPHG00092", "UCUS98653"} {
		if strings.Contains(read(t, dir+id+"_ppsspp.ini"), "UnlockFrameRate") {
			t.Fatal("froze global unlock in " + id)
		}
	}
	os.Remove(ghost)
	write(t, existing, ini)
	s.PPSSPPGameConfigs()
	check(existing, "CPUCore = 3")
	if _, err := os.Stat(ghost); !os.IsNotExist(err) {
		t.Fatal("recreated deleted game ini")
	}
}

func TestPPSSPPForceScope(t *testing.T) {
	s, _ := newSetup(t, newFake())
	const ini = "[CPU]\nCPUCore = 3\nCPUSpeed = 0\n[Graphics]\nForce30FPS = False\n"
	write(t, s.ppData(ppPkg)+"/files/memstick_dir.txt", ppExtPublic(ppPkg))
	dir := s.ppExt(ppPkg) + "/PSP/SYSTEM/"
	write(t, dir+"ppsspp.ini", ini)
	gta := dir + "ULUS10160_ppsspp.ini"
	write(t, gta, ini+"FrameSkip = 2\n")
	s.PPSSPPGameConfigs()
	expected := map[string]string{"UCES00842": "1", "NPHG00092": "1", "ULUS10160": "3"}
	if len(ppForce30Games) != len(expected) {
		t.Fatal(ppForce30Games)
	}
	for id, cpu := range expected {
		game := read(t, dir+id+"_ppsspp.ini")
		for _, k := range []string{"CPUCore = " + cpu, "Force30FPS = True", "Force30FPSPreset = True"} {
			if !strings.Contains(game, k) {
				t.Fatal(id, k)
			}
		}
	}
	if !strings.Contains(read(t, gta), "FrameSkip = 2") {
		t.Fatal("lost custom GTA setting")
	}
	if strings.Contains(read(t, dir+"UCUS98653_ppsspp.ini"), "Force30FPS = True") {
		t.Fatal("set Force on an unmeasured release")
	}
	if read(t, dir+"ppsspp.ini") != ini {
		t.Fatal("changed global")
	}
}

func TestPPSSPPForceMigration(t *testing.T) {
	for _, use := range []string{"False", "True", "absent"} {
		t.Run(use, func(t *testing.T) {
			s, _ := newSetup(t, newFake())
			const common = "[CPU]\nCPUCore = 3\nCPUSpeed = 0\n[Graphics]\nFrameSkip = 2\nUnlockFrameRate = True\n"
			g := common
			if use != "absent" {
				g += "Force30FPS = " + use + "\n"
			}
			for _, pkg := range ppPkgs {
				write(t, s.ppData(pkg)+"/files/memstick_dir.txt", ppExtPublic(pkg))
				write(t, s.ppExt(pkg)+"/PSP/SYSTEM/ppsspp.ini", g)
			}
			dir := s.ppExt(ppPkg) + "/PSP/SYSTEM/"
			// Cover an inherited file, a manual cap, a fresh copy, and a global override.
			games := []string{"TEST00001", "TEST00002", "TEST00003"}
			file := func(i int) string { return dir + games[i] + "_ppsspp.ini" }
			write(t, file(0), common+"Force30FPS = False\n# keep this line\n")
			write(t, file(1), common+"Force30FPS = True\n")
			run := func() { s.ppssppPresets(ppPkg, "force30", games, "Graphics", "Force30FPS", "False", "True") }
			run()
			if strings.Contains(read(t, file(1)), "Preset") {
				t.Fatal("marked manual override")
			}
			if read(t, dir+"ppsspp.ini") != g {
				t.Fatal("changed global")
			}
			if _, err := os.Stat(s.ppExt(ppPkg2) + "/PSP/SYSTEM/" + games[0] + "_ppsspp.ini"); !os.IsNotExist(err) {
				t.Fatal("touched v2")
			}
			if use == "True" {
				if strings.Contains(read(t, file(0)), "Preset") {
					t.Fatal("replaced override")
				}
				if _, err := os.Stat(file(2)); !os.IsNotExist(err) {
					t.Fatal("created unnecessary game ini")
				}
				return
			}
			for _, k := range []string{"Force30FPS = True", "Force30FPSPreset = True", "UnlockFrameRate = True", "# keep this line", "FrameSkip = 2"} {
				if !strings.Contains(read(t, file(0)), k) {
					t.Fatal("lost", k)
				}
			}
			if strings.Contains(read(t, file(2)), "UnlockFrameRate") || !strings.Contains(read(t, file(2)), "Force30FPSPreset = True") {
				t.Fatal("inheritance")
			}
			write(t, file(0), common+"Force30FPS = False\n")
			os.Remove(file(2))
			run()
			if strings.Contains(read(t, file(0)), "Preset") {
				t.Fatal("reapplied preset")
			}
			if _, err := os.Stat(file(2)); !os.IsNotExist(err) {
				t.Fatal("recreated game ini")
			}
		})
	}
}

// Owner 2026-12-19 (DavPSP round): Vulkan hardware lines on by default. A console that ran PPSSPP 1.x before
// keeps the False 1.x wrote (the option was not in its menu, nobody chose it): turned on once per memory stick,
// in ppsspp.ini and in game configs copied from it. A later choice by the player stays.
func TestPPSSPPHardwareLinesOnceOnUpgrade(t *testing.T) {
	s, _ := newSetup(t, newFake())
	dir := s.ppExt(ppPkg) + "/PSP/SYSTEM/"
	write(t, s.ppData(ppPkg)+"/files/memstick_dir.txt", ppExtPublic(ppPkg))
	ini := "[CPU]\nCPUCore = 3\nCPUSpeed = 0\n[Graphics]\nVulkanHardwareLines = False\nFrameSkip = 0\n"
	write(t, dir+"ppsspp.ini", ini)
	game := dir + "UCUS98737_ppsspp.ini"
	write(t, game, strings.Replace(ini, "CPUCore = 3", "CPUCore = 1", 1))
	s.PPSSPPGameConfigs()
	for _, f := range []string{dir + "ppsspp.ini", game} {
		if !strings.Contains(read(t, f), "VulkanHardwareLines = True") {
			t.Fatal("hardware lines not on in " + f + ":\n" + read(t, f))
		}
	}
	if !strings.Contains(read(t, game), "CPUCore = 1") {
		t.Fatal("game config lost its own setting")
	}
	// the player turns them off again: stays off
	write(t, dir+"ppsspp.ini", ini)
	s.PPSSPPGameConfigs()
	if !strings.Contains(read(t, dir+"ppsspp.ini"), "VulkanHardwareLines = False") {
		t.Fatal("a later choice was overwritten")
	}
}

// Before PPSSPP wrote its settings there is nothing to turn on, and the next boot still does it.
func TestPPSSPPHardwareLinesWaitsForPPSSPP(t *testing.T) {
	s, _ := newSetup(t, newFake())
	dir := s.ppExt(ppPkg) + "/PSP/SYSTEM/"
	write(t, s.ppData(ppPkg)+"/files/memstick_dir.txt", ppExtPublic(ppPkg))
	write(t, dir+"ppsspp.ini", "[General]\nFirstRun = True\n")
	s.PPSSPPGameConfigs()
	write(t, dir+"ppsspp.ini", "[CPU]\nCPUCore = 3\n[Graphics]\nVulkanHardwareLines = False\n")
	s.PPSSPPGameConfigs()
	if !strings.Contains(read(t, dir+"ppsspp.ini"), "VulkanHardwareLines = True") {
		t.Fatal("not turned on once PPSSPP had written its settings")
	}
}

func TestPPSSPPIndependentPresets(t *testing.T) {
	s, _ := newSetup(t, newFake())
	const ini = "[CPU]\nCPUCore = 3\nCPUSpeed = 0\n[Graphics]\nUnlockFrameRate = True\nForce30FPS = False\n"
	for _, pkg := range ppPkgs {
		dir := s.ppExt(pkg) + "/PSP/SYSTEM/"
		write(t, s.ppData(pkg)+"/files/memstick_dir.txt", ppExtPublic(pkg))
		write(t, dir+"ppsspp.ini", ini)
		write(t, dir+"UCUS98737_ppsspp.ini", "[CPU]\nCPUCore = 2\n")
		write(t, dir+"ULUS10160_ppsspp.ini", "[Graphics]\nForce30FPS = True\n")
		s.PPSSPPGameConfigs()
		for _, id := range ppJITGames {
			want := "CPUCore = 1"
			if id == "UCUS98737" {
				want = "CPUCore = 2"
			}
			game := read(t, dir+id+"_ppsspp.ini")
			if !strings.Contains(game, want) || strings.Contains(game, "UnlockFrameRate") {
				t.Fatal(pkg, id, game)
			}
		}
		for _, id := range ppForce30Games {
			game := read(t, dir+id+"_ppsspp.ini")
			if !strings.Contains(game, "Force30FPS = True") || strings.Contains(game, "Force30FPSPreset = True") != (id != "ULUS10160") {
				t.Fatal(pkg, id, game)
			}
		}
		if err := os.Remove(dir + "NPHG00092_ppsspp.ini"); err != nil {
			t.Fatal(err)
		}
		write(t, dir+"UCES00842_ppsspp.ini", ini)
	}
	s.PPSSPPGameConfigs()
	for _, pkg := range ppPkgs {
		dir := s.ppExt(pkg) + "/PSP/SYSTEM/"
		if _, err := os.Stat(dir + "NPHG00092_ppsspp.ini"); !os.IsNotExist(err) || read(t, dir+"UCES00842_ppsspp.ini") != ini {
			t.Fatal(pkg, "reapplied preset")
		}
	}
}

func TestPPSSPPWipEoutPresets(t *testing.T) {
	for name, graphics := range map[string]string{
		"seeded":   "FrameSkip = 2\nFrameSkipType = 0\nAutoFrameSkip = True\n",
		"no skips": "FrameSkip = 0\nFrameSkipType = 1\nAutoFrameSkip = False\nForce30FPS = False\n",
	} {
		t.Run(name, func(t *testing.T) {
			s, _ := newSetup(t, newFake())
			dir := s.ppExt(ppPkg) + "/PSP/SYSTEM/"
			ini := "[CPU]\nCPUCore = 3\nCPUSpeed = 0\n[Graphics]\n" + graphics
			write(t, s.ppData(ppPkg)+"/files/memstick_dir.txt", ppExtPublic(ppPkg))
			write(t, dir+"ppsspp.ini", ini)
			// A console that had the older presets already.
			write(t, s.state("ppsspp-preset-force30"), s.ppMemstick(ppPkg)+"/PSP/SYSTEM\n")
			s.PPSSPPGameConfigs()
			file := dir + "UCUS98612_ppsspp.ini"
			// Force 30 FPS is ours, frame skipping stays what the player has.
			for _, k := range append(strings.Split(strings.TrimSpace(strings.Replace(graphics, "Force30FPS = False\n", "", 1)), "\n"), "Force30FPS = True", "Force30FPSPreset = True") {
				if !strings.Contains(read(t, file), k+"\n") {
					t.Fatal(k, read(t, file))
				}
			}
			if read(t, dir+"ppsspp.ini") != ini {
				t.Fatal("changed global")
			}
			// The player's own choice stays, also a deleted file.
			mine := strings.Replace(ini, "CPUSpeed = 0", "CPUSpeed = 111", 1)
			write(t, file, mine)
			s.PPSSPPGameConfigs()
			if read(t, file) != mine {
				t.Fatal("changed the player's settings")
			}
			os.Remove(file)
			s.PPSSPPGameConfigs()
			if _, err := os.Stat(file); !os.IsNotExist(err) {
				t.Fatal("recreated a deleted game file")
			}
		})
	}
}

const ppTestOwnButtons = "\ufeff[ControlMapping]\nUp = 10-4033,10-19\nCircle = 10-96\nCross = 10-97\nExit App = 10-109:10-108\n"

// PPSSPP takes a game's buttons from its game file too, and its own default ones when the file has none.
func TestPPSSPPGameFilesHaveTheButtons(t *testing.T) {
	for _, pkg := range ppPkgs {
		s, _ := newSetup(t, newFake())
		dir := s.ppExt(pkg) + "/PSP/SYSTEM/"
		write(t, s.ppData(pkg)+"/files/memstick_dir.txt", ppExtPublic(pkg))
		write(t, dir+"ppsspp.ini", "[CPU]\nCPUCore = 3\nCPUSpeed = 0\n[Graphics]\nForce30FPS = False\n")
		write(t, dir+"controls.ini", ppTestOwnButtons)
		s.PPSSPPGameConfigs()
		for _, id := range append([]string{"UCES00842", "ULUS10160"}, ppSlowCPUGames...) {
			got := read(t, dir+id+"_ppsspp.ini")
			if strings.Count(got, "[ControlMapping]\n") != 1 || !strings.Contains(got, "\nCross = 10-97\n") || !strings.Contains(got, "\nExit App = 10-109:10-108\n") || strings.Contains(got, "\ufeff") {
				t.Fatal(pkg, id, got)
			}
		}
	}
}

// Files of the December release and the test builds: without buttons, or played and saved with PPSSPP's own.
func TestPPSSPPGameFilesRepaired(t *testing.T) {
	head := "[CPU]\nCPUCore = 1\n[Graphics]\nForce30FPS = True\n"
	untouched := "[ControlMapping]\n" + ppStockButtons + "\n[Achievements]\nx = 1\n"
	for name, c := range map[string]struct{ in, want string }{
		"never played":      {head, "Cross = 10-97\n"},
		"played, untouched": {head + untouched, "Cross = 10-97\n"},
		"player's own":      {head + strings.Replace(untouched, "Cross = 10-96", "Cross = 10-100", 1), "Cross = 10-100\n"},
		"one line more":     {head + strings.Replace(untouched, "Cross = 10-96", "Cross = 10-96\nExit App = 10-110", 1), "Cross = 10-96\n"},
	} {
		t.Run(name, func(t *testing.T) {
			s, _ := newSetup(t, newFake())
			dir := s.ppExt(ppPkg) + "/PSP/SYSTEM/"
			write(t, s.ppData(ppPkg)+"/files/memstick_dir.txt", ppExtPublic(ppPkg))
			write(t, dir+"ppsspp.ini", "[CPU]\nCPUCore = 1\nCPUSpeed = 0\n[Graphics]\n")
			write(t, dir+"controls.ini", ppTestOwnButtons)
			file, other := dir+"UCES00842_ppsspp.ini", dir+"ULUS99999_ppsspp.ini"
			write(t, file, c.in)
			write(t, other, head+untouched)
			s.PPSSPPGameConfigs()
			got := read(t, file)
			if !strings.Contains(got, c.want) || strings.Count(got, "[ControlMapping]") != 1 || !strings.Contains(got, "Force30FPS = True\n") || strings.Contains(c.in, "[Achievements]") != strings.Contains(got, "\n[Achievements]\nx = 1\n") {
				t.Fatal(got)
			}
			if read(t, other) != head+untouched {
				t.Fatal("changed a game file that isn't ours")
			}
			// Once: PPSSPP's own buttons chosen afterwards stay.
			write(t, file, head+untouched)
			s.PPSSPPGameConfigs()
			if read(t, file) != head+untouched {
				t.Fatal("changed a later choice")
			}
		})
	}
}

func TestPPSSPPGameFilesWaitForTheButtons(t *testing.T) {
	s, _ := newSetup(t, newFake())
	dir := s.ppExt(ppPkg) + "/PSP/SYSTEM/"
	write(t, s.ppData(ppPkg)+"/files/memstick_dir.txt", ppExtPublic(ppPkg))
	write(t, dir+"ppsspp.ini", "[CPU]\nCPUCore = 3\nCPUSpeed = 0\n[Graphics]\n")
	s.PPSSPPGameConfigs()
	write(t, dir+"controls.ini", ppTestOwnButtons)
	s.PPSSPPGameConfigs()
	if got := read(t, dir+"UCES00842_ppsspp.ini"); !strings.Contains(got, "Cross = 10-97\n") {
		t.Fatal(got)
	}
}

// The player deletes PPSSPP's data: the new files get everything again, the other app's stay.
func TestPPSSPPDataDeleted(t *testing.T) {
	s, _ := newSetup(t, newFake())
	seed := "[ControlMapping]\nCircle = 10-97\nCross = 10-96\nSquare = 10-99\nTriangle = 10-100\nExit App = 10-109:10-108\n"
	write(t, s.Base+"/ppsspp/ppsspp.ini", "[CPU]\nCPUCore = 1\nCPUSpeed = 0\n[Graphics]\nFrameSkip = 2\n")
	write(t, s.Base+"/ppsspp/controls.ini", seed)
	write(t, s.Base+"/ppsspp/compat.ini", "[x]\n")
	run := func() {
		s.SeedPPSSPP()
		s.PPSSPPControls()
		s.PPSSPPGameConfigs()
	}
	check := func(pkg string) {
		t.Helper()
		dir := s.ppExt(pkg) + "/PSP/SYSTEM/"
		for _, f := range []string{"controls.ini", "UCES00842_ppsspp.ini", "ULUS10160_ppsspp.ini"} {
			if got := read(t, dir+f); !strings.Contains(got, "Cross = 10-97\n") || !strings.Contains(got, "Exit App") {
				t.Fatal(pkg, f, got)
			}
		}
	}
	write(t, s.Media+"/Android/data/other/x", "")
	for _, pkg := range ppPkgs {
		write(t, s.ppData(pkg)+"/x", "")
	}
	run()
	for _, pkg := range ppPkgs {
		check(pkg)
	}
	mine := s.ppExt(ppPkg2) + "/PSP/SYSTEM/controls.ini"
	write(t, mine, seed) // the player's own change in the other app
	os.RemoveAll(s.ppData(ppPkg) + "/files")
	os.RemoveAll(s.ppExt(ppPkg))
	run()
	check(ppPkg)
	if read(t, mine) != seed {
		t.Fatal("changed the other app's buttons")
	}
}
