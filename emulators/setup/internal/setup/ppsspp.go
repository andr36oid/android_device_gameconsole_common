package setup

import (
	"os"
	"path/filepath"
	"regexp"
	"strings"

	"andr36oid/gcsetup/internal/fsx"
	"andr36oid/gcsetup/internal/sys"
)

const (
	ppPkg = "org.ppsspp.ppsspp"
	// PPSSPP 2.0 (experimental) installs beside 1.x and gets the same setup, with its own
	// memory stick so the two never share (and throw away) each other's shader caches.
	ppPkg2 = "org.ppsspp.ppsspp.v2"
)

var ppPkgs = []string{ppPkg, ppPkg2}

func ppExtPublic(pkg string) string { return "/storage/emulated/0/Android/data/" + pkg + "/files" }

func (s *Setup) ppData(pkg string) string { return s.AppData + "/" + pkg }
func (s *Setup) ppExt(pkg string) string  { return s.Media + "/Android/data/" + pkg + "/files" }

// SeedPPSSPP: PPSSPP asks for a folder on its first start. Its memory stick is set to its
// own folder on the internal storage instead (memstick_dir.txt), with our ppsspp.ini,
// controls.ini and compat.ini in PSP/SYSTEM. Only while PPSSPP has no memory stick yet.
func (s *Setup) SeedPPSSPP() {
	for _, pkg := range ppPkgs {
		s.seedPPSSPP(pkg)
	}
}

func (s *Setup) seedPPSSPP(pkg string) {
	s.ensurePPSSPPGraphics(pkg)
	data := s.ppData(pkg)
	if !sys.IsDir(data) || sys.Exists(data+"/files/memstick_dir.txt") ||
		!sys.IsFile(s.Base+"/ppsspp/ppsspp.ini") || !s.androidData() {
		return
	}
	owner, err := fsx.OwnerOf(data)
	if err != nil {
		return
	}
	ext := s.ppExt(pkg)
	// its folder the way vold makes it, then PSP/SYSTEM like PPSSPP makes them
	for _, dir := range []string{dirOf(ext), ext, ext + "/PSP", ext + "/PSP/SYSTEM"} {
		if sys.IsDir(dir) {
			continue
		}
		if err := fsx.MkdirAs(dir, extOwner(owner), extDirMode); err != nil {
			s.Log("making %s failed", dir)
			return
		}
	}
	for _, f := range []string{"ppsspp.ini", "controls.ini", "compat.ini"} {
		src := s.Base + "/ppsspp/" + f
		dest := ext + "/PSP/SYSTEM/" + f
		if !sys.IsFile(src) || sys.Exists(dest) {
			continue
		}
		if err := fsx.CopyAtomic(src, dest); err != nil {
			s.Log("writing PPSSPP's %s failed", f)
			return
		}
		if f == "ppsspp.ini" && s.hasVulkan() {
			// The seed asks for OpenGL, which every image has. With a Vulkan driver
			// PPSSPP runs about twice as fast on Vulkan (47 % against 90 % of full
			// speed in a heavy scene), so the copy asks for that.
			if b, err := os.ReadFile(dest); err == nil {
				n := ppBackendRe.ReplaceAllString(string(b), "GraphicsBackend = 3 (VULKAN)")
				if n != string(b) && fsx.WriteFileAtomic(dest, []byte(n)) == nil {
					s.Log("PPSSPP draws with Vulkan")
				}
			}
		}
		_ = fsx.SetOwnerMode(dest, extOwner(owner), 0o660)
		s.Log("seeded PPSSPP's %s", f)
	}
	s.restorecon(true, dirOf(ext))
	s.fixupAppDir(ppExtPublic(pkg))

	// last, so a failure above leaves PPSSPP asking as usual. No newline: PPSSPP uses the
	// whole file as the path.
	files := data + "/files"
	if !sys.IsDir(files) {
		if err := fsx.MkdirAs(files, owner, 0o771); err != nil {
			s.Log("making PPSSPP's files folder failed")
			return
		}
	}
	ms := files + "/memstick_dir.txt"
	if err := fsx.WriteFileAtomic(ms, []byte(ppExtPublic(pkg))); err != nil {
		s.Log("writing PPSSPP's memstick_dir.txt failed")
		return
	}
	_ = fsx.SetOwnerMode(ms, owner, 0o600)
	s.restorecon(true, files)
	s.ppForget(pkg)
	s.Log("%s keeps its data in %s", pkg, ppExtPublic(pkg))
}

// ppForget: the app's files are new (first start, or its data was deleted), so what is done once per memory stick
// is due again. Without this the seed's buttons stayed as they are in the seed: Cross and Circle the other way round.
func (s *Setup) ppForget(pkg string) {
	marks, _ := filepath.Glob(s.state("ppsspp-*"))
	for _, m := range marks {
		b, err := os.ReadFile(m)
		if err != nil {
			continue
		}
		keep := ""
		for _, l := range splitLines(string(b)) {
			if l != "" && !strings.HasPrefix(l, s.ppExt(pkg)+"/") {
				keep += l + "\n"
			}
		}
		if keep != string(b) {
			_ = fsx.WriteFileAtomic(m, []byte(keep))
		}
	}
}

// ppsspp memory stick as root sees it, "" if unknown or not a folder.
func (s *Setup) ppMemstick(pkg string) string {
	b, err := os.ReadFile(s.ppData(pkg) + "/files/memstick_dir.txt")
	if err != nil {
		return ""
	}
	dir := strings.TrimRight(string(b), "\n")
	switch {
	case strings.HasPrefix(dir, "content://com.android.externalstorage.documents/tree/"):
		// tree/primary%3APSP or tree/1234-ABCD%3Agames%2Fpsp
		d := dir[strings.Index(dir, "/tree/")+len("/tree/"):]
		d = strings.NewReplacer("%3A", ":", "%3a", ":", "%2F", "/", "%2f", "/", "%20", " ").Replace(d)
		d = strings.ReplaceAll(d, "%25", "%")
		vol, rel, _ := strings.Cut(d, ":")
		if vol == "primary" {
			dir = s.Media + "/" + rel
		} else {
			dir = s.MediaRW + "/" + vol + "/" + rel
		}
	case strings.HasPrefix(dir, "/storage/emulated/0/"):
		dir = s.Media + "/" + strings.TrimPrefix(dir, "/storage/emulated/0/")
	case strings.HasPrefix(dir, "/storage/"):
		dir = s.MediaRW + "/" + strings.TrimPrefix(dir, "/storage/")
	case strings.HasPrefix(dir, "/"):
	default:
		return ""
	}
	if !sys.IsDir(dir) {
		return ""
	}
	return strings.TrimSuffix(dir, "/")
}

// PPSSPP's pad device is 10; 96/97/99/100 are BUTTON_A/B/X/Y.
var ppFace = []struct {
	name     string
	from, to string
}{
	{"Cross", "10-96", "10-97"},
	{"Circle", "10-97", "10-96"},
	{"Square", "10-99", "10-100"},
	{"Triangle", "10-100", "10-99"},
}

func ppFaceRe(name, code string) *regexp.Regexp {
	return regexp.MustCompile(`^(` + name + ` *=.*[= ,])` + code + `(,.*|.?)$`)
}

// PPSSPPControls: PSP buttons by position on the built-in pad. PPSSPP's Android default
// puts Cross on BUTTON_A, the bottom button on Xbox and PlayStation pads but the right
// one on this console, which sends the printed letter. Once PPSSPP has written its
// controls.ini, and only while the four face buttons are still PPSSPP's default, they move
// to Cross = B, Circle = A, Square = Y, Triangle = X, like the PSP. Once per controls.ini
// (State/ppsspp-controls), so a mapping the user makes later stays.
func (s *Setup) PPSSPPControls() {
	for _, pkg := range ppPkgs {
		s.ppssppControls(pkg)
	}
}

func (s *Setup) ppssppControls(pkg string) {
	root := s.ppMemstick(pkg)
	if root == "" {
		return
	}
	ini := root + "/PSP/SYSTEM/controls.ini"
	if !sys.IsFile(ini) {
		return
	}
	done := s.state("ppsspp-controls")
	if b, err := os.ReadFile(done); err == nil {
		for _, l := range splitLines(string(b)) {
			if l == ini {
				return
			}
		}
	}
	b, err := os.ReadFile(ini)
	if err != nil {
		return
	}
	lines := splitLines(string(b))
	all := true
	for _, f := range ppFace {
		re := ppFaceRe(f.name, f.from)
		found := false
		for _, l := range lines {
			if re.MatchString(l) {
				found = true
				break
			}
		}
		all = all && found
	}
	recordDone := true
	if all {
		for i, l := range lines {
			for _, f := range ppFace {
				if re := ppFaceRe(f.name, f.from); re.MatchString(l) {
					lines[i] = re.ReplaceAllString(l, "${1}"+f.to+"${2}")
					break
				}
			}
		}
		if err := writeInPlace(ini, []byte(strings.Join(lines, "\n")+"\n")); err == nil {
			s.Log("PPSSPP: face buttons by position (Cross = B) in %s", ini)
		} else {
			// A power cut can truncate controls.ini mid-write. Don't mark it done,
			// so the next boot retries (PPSSPP regenerates a default ini meanwhile);
			// otherwise the remap is silently lost forever.
			s.Log("PPSSPP: writing %s failed, will retry next boot: %v", ini, err)
			recordDone = false
		}
	} else {
		s.Log("PPSSPP: face buttons in %s already changed, left alone", ini)
	}
	if !recordDone {
		return
	}
	f, err := os.OpenFile(done, os.O_WRONLY|os.O_APPEND|os.O_CREATE, 0o600)
	if err == nil {
		_, _ = f.WriteString(ini + "\n")
		f.Close()
	}
}

// God of War: Chains of Olympus asks for 30 frames a second, which this chip cannot
// deliver in battles, so the whole game runs in slow motion and the sound breaks up. With
// the emulated PSP's processor at 150 MHz the game drops to 20 by itself and stays at
// full speed, as it did on a real PSP.
var ppSlowCPUGames = []string{"UCAS40198", "UCUS98653", "UCES00842", "ULJM05438"}

// hasVulkan requires both a nonempty driver property and its actual shared library.
func (s *Setup) hasVulkan() bool {
	hw := s.Props.Get("ro.hardware.vulkan")
	vendor := s.Vendor
	if vendor == "" {
		vendor = "/vendor"
	}
	return hw != "" && sys.IsFile(vendor+"/lib64/hw/vulkan."+hw+".so")
}

var ppBackendRe = regexp.MustCompile(`(?m)^GraphicsBackend *=.*$`)

var ppCPUSpeedRe = regexp.MustCompile(`^CPUSpeed *=.*$`)

// PPSSPPGameConfigs gives the games above their own settings file. PPSSPP takes every
// per-game setting from such a file and its defaults for what is missing, so the file is
// a copy of the present ppsspp.ini with only the processor speed changed. Once per memory
// stick (State/ppsspp-gameini): a game config the user deletes or changes later stays.
func (s *Setup) PPSSPPGameConfigs() {
	for _, pkg := range ppPkgs {
		s.ppssppGameConfigs(pkg)
		s.ppssppPresets(pkg, "jit", ppJITGames, "CPU", "CPUCore", "3", "1")
		s.ppssppPresets(pkg, "force30", ppForce30Games, "Graphics", "Force30FPS", "False", "True")
		if pkg == ppPkg { // measured on 1.x only
			s.ppssppPresets(pkg, "wipeout-force30", ppWipEoutGames, "Graphics", "Force30FPS", "False", "True")
		}
		s.ppssppGameButtons(pkg)
		s.ppssppHardwareLinesOnce(pkg)
	}
}

// ppssppHardwareLinesOnce: owner 2026-12-19 (DavPSP round), Vulkan hardware lines on by default. A console that
// ran PPSSPP 1.x before keeps the False 1.x wrote into ppsspp.ini (the option was not in its menu, nobody chose
// it), and game configs copied from it carry the same. Turned on once per memory stick (State/ppsspp-hwlines);
// a later choice by the player stays.
func (s *Setup) ppssppHardwareLinesOnce(pkg string) {
	root := s.ppMemstick(pkg)
	if root == "" {
		return
	}
	dir := root + "/PSP/SYSTEM"
	done := s.state("ppsspp-hwlines")
	if b, err := os.ReadFile(done); err == nil {
		for _, l := range splitLines(string(b)) {
			if l == dir {
				return
			}
		}
	}
	global := dir + "/ppsspp.ini"
	b, err := os.ReadFile(global)
	if err != nil {
		return
	}
	// Wait for PPSSPP to finish its initial setup.
	if _, _, ok := ppSetting(splitLines(string(b)), "CPU", "CPUCore"); !ok {
		return
	}
	owner, err := fsx.OwnerOf(global)
	if err != nil {
		return
	}
	files := []string{global}
	if games, err := filepath.Glob(dir + "/*_ppsspp.ini"); err == nil {
		files = append(files, games...)
	}
	for _, file := range files {
		data, err := os.ReadFile(file)
		if err != nil {
			continue
		}
		lines := splitLines(string(data))
		if v, _, ok := ppSetting(lines, "Graphics", "VulkanHardwareLines"); !ok || !strings.EqualFold(v, "False") {
			continue
		}
		lines = ppSet(lines, "Graphics", "VulkanHardwareLines", "True")
		if err := fsx.WriteFileAtomic(file, []byte(strings.Join(lines, "\n")+"\n")); err != nil {
			s.Log("PPSSPP hardware lines for %s failed: %v", file, err)
			return
		}
		if err := fsx.SetOwnerMode(file, owner, 0o660); err != nil {
			return
		}
		s.restorecon(false, file)
		s.Log("PPSSPP %s: VulkanHardwareLines = True (once, owner default)", filepath.Base(file))
	}
	f, err := os.OpenFile(done, os.O_WRONLY|os.O_APPEND|os.O_CREATE, 0o600)
	if err == nil {
		_, _ = f.WriteString(dir + "\n")
		f.Close()
	}
}

func (s *Setup) ppssppGameConfigs(pkg string) {
	root := s.ppMemstick(pkg)
	if root == "" {
		return
	}
	sysDir := root + "/PSP/SYSTEM"
	ini := sysDir + "/ppsspp.ini"
	if !sys.IsFile(ini) {
		return
	}
	done := s.state("ppsspp-gameini")
	if b, err := os.ReadFile(done); err == nil {
		for _, l := range splitLines(string(b)) {
			if l == sysDir {
				return
			}
		}
	}
	b, err := os.ReadFile(ini)
	if err != nil {
		return
	}
	lines := splitLines(string(b))
	found := false
	for i, l := range lines {
		if ppCPUSpeedRe.MatchString(l) {
			lines[i] = "CPUSpeed = 150"
			found = true
		}
	}
	if !found {
		// PPSSPP has not written its settings yet, next boot
		return
	}
	owner, err := fsx.OwnerOf(ini)
	if err != nil {
		return
	}
	lines = ppButtons(sysDir, ppInherited(lines))
	data := []byte(strings.Join(lines, "\n") + "\n")
	for _, id := range ppSlowCPUGames {
		dest := sysDir + "/" + id + "_ppsspp.ini"
		if sys.Exists(dest) {
			continue
		}
		if err := fsx.WriteFileAtomic(dest, data); err != nil {
			s.Log("PPSSPP: writing %s failed, next boot: %v", dest, err)
			return
		}
		_ = fsx.SetOwnerMode(dest, owner, 0o660)
		s.Log("PPSSPP: %s runs with the PSP's processor at 150 MHz", id)
	}
	s.restorecon(true, sysDir)
	f, err := os.OpenFile(done, os.O_WRONLY|os.O_APPEND|os.O_CREATE, 0o600)
	if err == nil {
		_, _ = f.WriteString(sysDir + "\n")
		f.Close()
	}
}

// Retail Chains of Olympus and Ghost of Sparta IDs from the existing PSP compatibility list.
var ppJITGames = []string{
	"UCAS40198", "UCUS98653", "UCES00842", "ULJM05438", "ULJM05348", "UCKS45084",
	"NPUG80325", "NPEG00023", "NPHG00027", "NPHG00028", "NPJH50170", "UCET00844",
	"UCUS98737", "UCAS40323", "NPHG00092", "NPEG00044", "NPEG00045", "NPJG00120",
	"NPUG80508", "UCJS10114", "UCES01401", "UCES01473",
}

// Retail discs measured below full speed on the Ultra. Keep the list disc-specific.
var ppForce30Games = []string{"UCES00842", "NPHG00092", "ULUS10160"}

// WipEout Pure (US), measured on the Ultra with a steered drive: 49 % of full speed without frame skipping, 90 % with the
// automatic frame skipping of our seed, 99 % with Force 30 FPS as well, which also shows more pictures.
// A preset of its own, because consoles that already had "force30" never run that one again.
var ppWipEoutGames = []string{"UCUS98612"}

// ppSetting returns the effective value and the line to edit, or the end of
// the section when the key is absent. A negative index means no section.
func ppSetting(lines []string, section, key string) (string, int, bool) {
	in, value, at, found := false, "", -1, false
	for i, l := range lines {
		t := strings.TrimSpace(strings.TrimPrefix(l, "\ufeff"))
		if strings.HasPrefix(t, "[") {
			in = strings.EqualFold(t, "["+section+"]")
		}
		if !in {
			continue
		}
		if !found {
			at = i + 1
		}
		k, v, ok := strings.Cut(t, "=")
		if ok && strings.EqualFold(strings.TrimSpace(k), key) {
			value, at, found = strings.TrimSpace(v), i, true
		}
	}
	return value, at, found
}

func ppSet(lines []string, section, key, value string) []string {
	_, i, found := ppSetting(lines, section, key)
	if i < 0 {
		lines = append(lines, "["+section+"]")
		i = len(lines)
	}
	if !found {
		lines = append(lines, "")
		copy(lines[i+1:], lines[i:])
	}
	lines[i] = key + " = " + value
	return lines
}

// An absent game key follows the global unlock switch until the player overrides it.
func ppInherited(lines []string) []string {
	for {
		_, at, exists := ppSetting(lines, "Graphics", "UnlockFrameRate")
		if !exists {
			return lines
		}
		lines = append(lines[:at], lines[at+1:]...)
	}
}

// The buttons PPSSPP 1.x and 2.0 write when nobody chose any (Core/KeyMapDefaults.cpp, the pad's part).
const ppStockButtons = `Up = 10-4033,10-19
Down = 10-4032,10-20
Left = 10-4031,10-21
Right = 10-4030,10-22
Circle = 10-97
Cross = 10-96
Square = 10-99
Triangle = 10-100
Start = 10-108
Select = 10-109
L = 10-102
R = 10-103
An.Up = 10-4003
An.Down = 10-4002
An.Left = 10-4001
An.Right = 10-4000
Fast-forward = 10-4036,10-105,10-4044
Pause = 10-4034,10-104,10-4046`

// ppButtonLines: where the lines under [ControlMapping] begin and end, -1 without that section.
func ppButtonLines(lines []string) (int, int) {
	from := -1
	for i, l := range lines {
		l = strings.TrimSpace(strings.TrimPrefix(l, "\ufeff"))
		if from >= 0 && strings.HasPrefix(l, "[") {
			return from, i
		}
		if strings.EqualFold(l, "[ControlMapping]") {
			from = i + 1
		}
	}
	return from, len(lines)
}

// ppButtons: PPSSPP takes a game's buttons from its game file too, and its own default ones when the file has none
// (KeyMap::LoadFromIni): Cross and Circle change places and the Select combinations are gone. So the file gets the
// console's present buttons.
func ppButtons(dir string, game []string) []string {
	if at, _ := ppButtonLines(game); at >= 0 {
		return game
	}
	b, err := os.ReadFile(dir + "/controls.ini")
	if err != nil {
		return game
	}
	own := splitLines(string(b))
	at, end := ppButtonLines(own)
	if at < 0 {
		return game
	}
	return append(append(game, "[ControlMapping]"), own[at:end]...)
}

// ppssppGameButtons: the game files written here before 2026-12-23 had no buttons. One that was not played yet gets them
// now. One that was played has PPSSPP's own defaults, line by line: those are replaced once per memory stick
// (State/ppsspp-gamebuttons), anything the player changed stays.
func (s *Setup) ppssppGameButtons(pkg string) {
	root := s.ppMemstick(pkg)
	if root == "" {
		return
	}
	dir := root + "/PSP/SYSTEM"
	if !sys.IsFile(dir + "/controls.ini") {
		return
	}
	done := s.state("ppsspp-gamebuttons")
	if b, err := os.ReadFile(done); err == nil {
		for _, l := range splitLines(string(b)) {
			if l == dir {
				return
			}
		}
	}
	for _, list := range [][]string{ppSlowCPUGames, ppJITGames, ppForce30Games, ppWipEoutGames} {
		for _, id := range list {
			file := dir + "/" + id + "_ppsspp.ini"
			b, err := os.ReadFile(file)
			if err != nil {
				continue
			}
			game := splitLines(string(b))
			if at, end := ppButtonLines(game); at >= 0 {
				if strings.TrimSpace(strings.Join(game[at:end], "\n")) != ppStockButtons {
					continue
				}
				game = append(append([]string{}, game[:at-1]...), game[end:]...)
			}
			text := strings.Join(ppButtons(dir, game), "\n") + "\n"
			if text == string(b) {
				continue
			}
			owner, err := fsx.OwnerOf(file)
			if err != nil {
				return
			}
			if err := fsx.WriteFileAtomic(file, []byte(text)); err != nil {
				s.Log("PPSSPP: buttons for %s failed, next boot: %v", id, err)
				return
			}
			_ = fsx.SetOwnerMode(file, owner, 0o660)
			s.restorecon(false, file)
			s.Log("%s %s has the console's buttons", pkg, id)
		}
	}
	f, err := os.OpenFile(done, os.O_WRONLY|os.O_APPEND|os.O_CREATE, 0o600)
	if err == nil {
		_, _ = f.WriteString(dir + "\n")
		f.Close()
	}
}

// One upgrade per memory stick. Respect non-default global choices,
// explicit game overrides, and changes or deletions after the first pass.
func (s *Setup) ppssppPresets(pkg, name string, games []string, section, key, def, value string) {
	root := s.ppMemstick(pkg)
	if root == "" {
		return
	}
	dir := root + "/PSP/SYSTEM"
	done := s.state("ppsspp-preset-" + name)
	if b, err := os.ReadFile(done); err == nil {
		for _, l := range splitLines(string(b)) {
			if l == dir {
				return
			}
		}
	}
	global := dir + "/ppsspp.ini"
	b, err := os.ReadFile(global)
	if err != nil {
		return
	}
	lines := splitLines(string(b))
	v, _, exists := ppSetting(lines, section, key)
	// Wait for PPSSPP to finish its initial setup.
	if _, _, ok := ppSetting(lines, "CPU", "CPUCore"); !ok {
		return
	}
	owner, err := fsx.OwnerOf(global)
	if err != nil {
		return
	}
	if !exists || strings.EqualFold(v, def) {
		for _, id := range games {
			file := dir + "/" + id + "_ppsspp.ini"
			data, err := os.ReadFile(file)
			fresh := os.IsNotExist(err)
			if fresh {
				data = b
			} else if err != nil {
				return
			}
			game := splitLines(string(data))
			if fresh {
				game = ppInherited(game)
			}
			old, _, ok := ppSetting(game, section, key)
			if ok && !strings.EqualFold(old, def) {
				continue
			}
			game = ppSet(game, section, key, value)
			if key == "Force30FPS" {
				// Let an inherited Unlock override a default cap, while preserving manual choices.
				game = ppSet(game, "Graphics", "Force30FPSPreset", "True")
			}
			game = ppButtons(dir, game)
			if err := fsx.WriteFileAtomic(file, []byte(strings.Join(game, "\n")+"\n")); err != nil {
				s.Log("PPSSPP preset for %s failed: %v", id, err)
				return
			}
			if err := fsx.SetOwnerMode(file, owner, 0o660); err != nil {
				return
			}
			s.restorecon(false, file)
			s.Log("%s %s %s = %s", pkg, id, key, value)
		}
	}
	f, err := os.OpenFile(done, os.O_WRONLY|os.O_APPEND|os.O_CREATE, 0o600)
	if err == nil {
		_, _ = f.WriteString(dir + "\n")
		f.Close()
	}
}
