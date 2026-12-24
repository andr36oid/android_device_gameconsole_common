package setup

import (
	"os"
	"time"

	"andr36oid/gcsetup/internal/sys"
)

// The jobs the worker runs. Only one runs at a time (see package worker), so no step ever
// races another: two installs, two copies of the example music or two writes of
// retroarch.cfg can't overlap, however slow the card is.

// Early runs from post-fs-data, before system_server: the folder access for Daijishou.
// init waits for it, and nothing else runs that early.
func (s *Setup) Early() {
	_ = os.MkdirAll(s.State, 0o700)
	s.RecoverYasaburoSync()
	s.DaijishouGrants()
}

// Prepare is the start of every boot-time job: the log and whether the setup screen
// shows our progress.
func (s *Setup) Prepare() {
	_ = os.MkdirAll(s.State, 0o700)
	s.LogTrim()
	s.Progress.Enabled = s.Props.Get("persist.andr36oid.setup_done") != "1"
	s.Progress.Tick()
}

// measureCard reads the start of the APKs once for the card's speed (the screen's first time
// left), in every job that installs: the app page's job runs in a process of its own.
func (s *Setup) measureCard() {
	if s.Progress.Enabled && s.Progress.cardSpeed() == 0 {
		s.Progress.CardSpeed(MeasureCard(s.apksOnAutoapk(), 16<<20, s.Now))
	}
}

// WaitPackageManager waits up to two minutes for the package manager (boot_completed is
// set, but it may need a moment).
func (s *Setup) WaitPackageManager() bool {
	for i := 0; ; i++ {
		if _, err := s.R.Run("pm", "path", "android"); err == nil {
			return true
		}
		if i >= 60 {
			s.Log("package manager not up, giving up")
			return false
		}
		s.Sleep(2 * time.Second)
	}
}

// AppsJob: the setup's app page was left with Next, install what was picked. On a card
// written without the apps ("Get the apps") the main job had no RetroArch: its cores,
// settings and cheats are done here then.
func (s *Setup) AppsJob() {
	s.Log("installing the apps picked in the setup")
	// no other job between these steps either (SeedCores polls)
	s.appsJob = true
	defer func() { s.appsJob = false }()
	// The app page only comes once, in the first setup, and the setup screen waits for these
	// installs: report them even when the first setup already counts as done (the main job
	// often finishes while the wizard is still open)
	if !s.Progress.Enabled {
		s.Progress.Enabled = true
		s.Progress.Tick()
	}
	late := !sys.IsDir(s.raData())
	if late {
		s.preparingAgain()
	}
	s.measureCard()
	if late {
		s.Estimate()
	}
	s.Progress.Stage("apps")
	s.InstallAPKs()
	s.ApplyBootPolicies()
	s.SeedCromiteSearch()
	s.Progress.Stage("appsettings")
	s.SeedFirstrun()
	s.SeedExampleMusic()
	if late {
		s.Progress.Stage("cores")
		s.SeedCores()
		s.WriteAvailable()
		s.Progress.Stage("cheats")
		s.SeedCheats()
		s.workDone()
	}
	s.AppsDone()
	if !sys.Exists(s.AppsDoneFile) {
		// the next start tries what is left again, the setup screen doesn't wait for that
		s.preparationReady()
	}
}

// preparingAgain: a start without the apps told the setup screen that all is ready. While
// that screen is still there it waits again, now for the apps.
func (s *Setup) preparingAgain() {
	if sys.Exists(s.AppsDoneFile) || s.Settings.Get("global", "andr36oid_daijishou_ready") != "1" || s.installedVC(fsPkg) == "" {
		return
	}
	if err := s.Settings.Put("global", "andr36oid_daijishou_ready", "0"); err != nil {
		s.Log("couldn't tell the guide to wait for the apps")
	}
}

// seedEmulator: an emulator's settings right after its install, before the other apps. Opened
// without them it writes its own, and ours never come then.
func (s *Setup) seedEmulator(pkg string) {
	switch pkg {
	case raPkg:
		s.SeedRetroArch()
		if s.appsJob {
			s.lateRetroArch()
		}
	case ppPkg, ppPkg2:
		s.seedPPSSPP(pkg)
		if s.appsJob {
			s.PPSSPPControls()
			s.PPSSPPGameConfigs()
		}
	}
}

// lateRetroArch: the main job's other steps for RetroArch's settings.
func (s *Setup) lateRetroArch() {
	s.SeedAzaharOverride()
	s.SeedCoreOptions()
	s.NestopiaPicture()
	s.SeedGameOptions()
	s.SeedLook()
	if s.RetroArchRunning() {
		return // it writes its settings back when it quits: the next start does these
	}
	s.RefreshRate()
	s.RAFonts()
	// Look for EASYROMS without changing what a main job around this one found. A bios folder
	// made before the ROM folders would keep them from being made: the main job does it then.
	easyroms, noroms, waits := s.easyroms, s.noroms, s.easyromsLate
	s.FindEasyroms(0)
	if s.noroms || (s.easyroms != "" && sys.Exists(s.state("rom-folders."+baseOf(s.easyroms)))) {
		s.BIOSFolder()
	}
	s.easyroms, s.noroms, s.easyromsLate = easyroms, noroms, waits
	s.RetroArchPlayers(false)
	s.RAHotkeys()
}

// workDone: nothing of the planned work is left.
func (s *Setup) workDone() {
	for _, part := range []string{"apps", "cores", "cheats"} {
		s.Progress.Done(part)
	}
}

// Players: the player 1 choice in Settings > Controllers changed. The caller waits until
// RetroArch is closed (it writes its old values back when it quits).
func (s *Setup) Players() {
	s.RetroArchPlayers(true)
}

// Main is every start's work, after boot_completed.
func (s *Setup) Main() {
	if s.Progress.Enabled {
		s.measureCard()
		s.Estimate()
	}
	s.Progress.Stage("apps")
	s.SeedCromiteGamepad()
	s.SeedNetTraffic()
	s.FirstStart()
	s.InstallAPKs()
	s.ApplyBootPolicies()
	// after the installs: the browsers are normal apps installed by InstallAPKs
	s.SeedCromiteSearch()
	s.poll()
	s.Progress.Stage("controls")
	s.SeedPPSSPP()
	s.SeedRetroArch()
	s.SeedAzaharOverride()
	s.SeedCoreOptions()
	s.NestopiaPicture()
	s.Progress.Stage("cores")
	s.SeedCores()
	// Yasaburo's players follow the cores that are there now
	s.WriteAvailable()
	s.SeedGameOptions()
	s.SeedLook()
	s.poll()
	s.Progress.Stage("storage")
	s.FindEasyroms(time.Minute)
	s.RefreshRate()
	s.RAFonts()
	s.Progress.Stage("folders")
	s.MakeRomFolders()
	s.HotfixFolder()
	// stand-alone apps' first-start settings, after the installs
	s.Progress.Stage("appsettings")
	s.SeedFirstrun()
	s.SeedExampleMusic()
	s.AppsDone()
	s.RomNomedia()
	// after the ROM folders: they are only made on a card without any of them
	s.BIOSFolder()
	s.poll()
	// after the cores and ROM folders: a platform needs both
	s.Progress.Stage("library")
	s.SeedDaijishou()
	s.ReconcilePlatforms()
	s.ReconcilePorts()
	if s.syncEnabled("at_boot", true) {
		s.SyncLibrary()
		s.SyncRetroArch()
	}
	s.DJNewGames()
	s.RetroArchPlayers(false)
	s.RAHotkeys()
	// PPSSPP isn't running this early; it writes controls.ini back when it quits
	s.PPSSPPControls()
	s.PPSSPPGameConfigs()
	// last: the first unpack takes a while
	s.Progress.Stage("cheats")
	s.SeedCheats()
	s.DaijishouReady()
	// the cards held back for the first start can be mounted now (the late EASYROMS
	// steps do this themselves when they finish)
	if !s.easyromsLate {
		s.ReleaseCards()
	}
	s.workDone()
	s.Progress.MainDone()
}
