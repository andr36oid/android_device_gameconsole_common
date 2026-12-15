package setup

import (
	"os"
	"path/filepath"
	"regexp"
	"strings"

	"andr36oid/gcsetup/internal/fsx"
	"andr36oid/gcsetup/internal/sys"
)

// Reset one player's settings to our defaults, keeping saves (owner pick 2026-12-13). Yasaburo asks through
// GameComfort, which sets the request and starts gameconsole-player-reset:
//
//	sys.andr36oid.player_reset_request = <token>:retroarch:<core name>   (the folder under config/, e.g. Snes9x)
//	sys.andr36oid.player_reset_request = <token>:retroarch-core:<core file> (e.g. snes9x, as Yasaburo knows it)
//	sys.andr36oid.player_reset_request = <token>:ppsspp
//	sys.andr36oid.player_reset_result  = <token>:done|error
//
// A RetroArch core loses its options, overrides (core, folder and game) and button remaps; the files we seeded
// for it come back. PPSSPP gets our ppsspp.ini and controls.ini again and loses the games' own settings files.
// Saves and save states stay.
const (
	playerResetRequest = "sys.andr36oid.player_reset_request"
	playerResetResult  = "sys.andr36oid.player_reset_result"
)

var (
	resetCoreRe   = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9 ._+-]{0,79}$`)
	resetGameIni  = regexp.MustCompile(`^[A-Z0-9]{9}_ppsspp\.ini$`)
	resetCoreFile = regexp.MustCompile(`(?i)\.(cfg|opt|slangp|glslp)$`)
)

func (s *Setup) ResetPlayerJob() {
	token, player, ok := strings.Cut(s.Props.Get(playerResetRequest), ":")
	if !ok || !validRepairToken(token) {
		s.Log("invalid player reset request")
		return
	}
	code, err := s.ResetPlayer(player)
	if err != nil {
		s.Log("player reset %s: %v", player, err)
	}
	if err := s.Props.Set(playerResetResult, token+":"+code); err != nil {
		s.Log("player reset result: %v", err)
	}
}

// ResetPlayer returns "done", or "error" with what went wrong.
func (s *Setup) ResetPlayer(player string) (string, error) {
	if player == "ppsspp" {
		return s.resetPPSSPP()
	}
	if stem, ok := strings.CutPrefix(player, "retroarch-core:"); ok {
		// the core's file, as Yasaburo knows it: RetroArch's folder is the info file's corename
		if !regexp.MustCompile(`^[a-z0-9_]{1,60}$`).MatchString(stem) {
			return "error", os.ErrInvalid
		}
		name := cfgGet(s.raData()+"/info/"+stem+"_libretro.info", "corename")
		if name == "" {
			return "error", os.ErrNotExist
		}
		player = "retroarch:" + name
	}
	core, ok := strings.CutPrefix(player, "retroarch:")
	if !ok || !resetCoreRe.MatchString(core) || strings.Contains(core, "..") || strings.EqualFold(core, "remaps") {
		return "error", os.ErrInvalid
	}
	dir := s.raExt() + "/config/" + core
	if st, err := os.Lstat(dir); err != nil || !st.IsDir() {
		return "error", os.ErrNotExist
	}
	removeMatching(dir, resetCoreFile)
	remaps := cfgGet(s.raCfg(), "input_remapping_directory")
	if remaps == "" || remaps == "default" {
		// RetroArch keeps remaps in shared storage even when overrides live in Android/data.
		remaps = s.Media + "/RetroArch/config/remaps"
	} else if strings.HasPrefix(remaps, "/storage/emulated/0/") {
		remaps = s.Media + "/" + strings.TrimPrefix(remaps, "/storage/emulated/0/")
	}
	if strings.HasPrefix(filepath.Clean(remaps), s.Media+"/") {
		removeMatching(filepath.Clean(remaps)+"/"+core, regexp.MustCompile(`(?i)\.rmp$`))
	}
	// what we seeded for this core comes back: forget that we did
	m := s.raManifest()
	if sys.IsFile(m.path) {
		if err := m.dropContaining("/" + core + "/"); err != nil {
			return "error", err
		}
	}
	s.SeedGameOptions()
	s.SeedLook()
	s.SeedAzaharOverride()
	s.Log("reset RetroArch's %s to our defaults", core)
	return "done", nil
}

func (s *Setup) resetPPSSPP() (string, error) {
	reset := 0
	for _, pkg := range ppPkgs {
		memstick := s.ppMemstick(pkg)
		if memstick == "" {
			continue
		}
		system := memstick + "/PSP/SYSTEM"
		if !sys.IsDir(system) {
			continue
		}
		owner, _ := fsx.OwnerOf(system)
		for _, f := range []string{"ppsspp.ini", "controls.ini"} {
			src := s.Base + "/ppsspp/" + f
			if !sys.IsFile(src) {
				continue
			}
			b, err := os.ReadFile(src)
			if err != nil {
				return "error", err
			}
			if f == "ppsspp.ini" && s.hasVulkan() {
				b = []byte(ppBackendRe.ReplaceAllString(string(b), "GraphicsBackend = 3 (VULKAN)"))
			}
			dest := system + "/" + f
			if err := fsx.WriteFileAtomic(dest, b); err != nil {
				return "error", err
			}
			_ = fsx.SetOwnerMode(dest, owner, 0o660)
		}
		removeMatching(system, resetGameIni)
		s.restorecon(true, system)
		s.ppssppControls(pkg)
		s.ppssppGameConfigs(pkg)
		reset++
		s.Log("reset %s to our defaults", pkg)
	}
	if reset == 0 {
		return "error", os.ErrNotExist
	}
	return "done", nil
}

// removeMatching removes the regular files directly in dir whose names match; links and folders stay.
func removeMatching(dir string, name *regexp.Regexp) {
	entries, err := os.ReadDir(dir)
	if err != nil {
		return
	}
	for _, e := range entries {
		if e.Type().IsRegular() && name.MatchString(e.Name()) {
			_ = os.Remove(dir + "/" + e.Name())
		}
	}
}
