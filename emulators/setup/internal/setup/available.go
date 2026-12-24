package setup

import (
	"bufio"
	"bytes"
	"encoding/json"
	"os"
	"path/filepath"
	"sort"
	"strings"

	"andr36oid/gcsetup/internal/fsx"
	"andr36oid/gcsetup/internal/sys"
)

// What Yasaburo (the home screen) reads to know which RetroArch cores this console has: the
// "available" file in State/yasaburo. Its "cores" list hides the players whose core is missing; "info"
// is what each core's info file says, so Yasaburo offers a player for cores it has none written for.
// "hide" is Yasaburo's (systems to leave out) and stays as it is.
const (
	availableFormat = "org.andr36oid.yasaburo.available"
	// Yasaburo sets a new value after RetroArch ran; the job answers with the same value
	coresRequestProp = "sys.andr36oid.cores.request"
	coresDoneProp    = "sys.andr36oid.cores"
	coreSuffix       = "_libretro_android.so"
)

func (s *Setup) availablePath() string { return s.state("yasaburo/available.json") }

// coreInfo is the part of a libretro info file Yasaburo uses.
type coreInfo struct {
	DisplayName         string   `json:"display_name,omitempty"`
	CoreName            string   `json:"corename,omitempty"`
	SystemName          string   `json:"systemname,omitempty"`
	SystemID            string   `json:"systemid,omitempty"`
	Database            []string `json:"database,omitempty"`
	SupportedExtensions []string `json:"supported_extensions,omitempty"`
	// RetroArch hands zip and 7z to such a core as they are; Yasaburo then accepts only its own extensions
	BlockExtract bool `json:"block_extract,omitempty"`
}

// readCoreInfo reads a libretro info file: key = "value" lines, lists split at "|".
func readCoreInfo(path string) (coreInfo, bool) {
	f, err := os.Open(path)
	if err != nil {
		return coreInfo{}, false
	}
	defer f.Close()
	var ci coreInfo
	list := func(v string) []string {
		var out []string
		for _, p := range strings.Split(v, "|") {
			if p = strings.TrimSpace(p); p != "" {
				out = append(out, p)
			}
		}
		return out
	}
	sc := bufio.NewScanner(f)
	for sc.Scan() {
		key, value, ok := strings.Cut(sc.Text(), "=")
		key = strings.TrimSpace(key)
		if !ok || key == "" || strings.HasPrefix(key, "#") {
			continue
		}
		value = strings.TrimSpace(value)
		if strings.HasPrefix(value, `"`) {
			if end := strings.LastIndexByte(value, '"'); end > 0 {
				value = value[1:end]
			} else {
				value = value[1:]
			}
		}
		switch key {
		case "display_name":
			ci.DisplayName = value
		case "corename":
			ci.CoreName = value
		case "systemname":
			ci.SystemName = value
		case "systemid":
			ci.SystemID = value
		case "database":
			ci.Database = list(value)
		case "supported_extensions":
			ci.SupportedExtensions = list(value)
		case "block_extract":
			ci.BlockExtract = value == "true"
		}
	}
	return ci, true
}

// WriteAvailable lists RetroArch's installed cores with their info for Yasaburo. Written only when
// it changed (Yasaburo reads it again on every write), readable by apps.
func (s *Setup) WriteAvailable() {
	data := s.raData()
	if !sys.IsDir(data) {
		return
	}
	sos, _ := filepath.Glob(data + "/cores/*" + coreSuffix)
	cores := []string{}
	info := map[string]coreInfo{}
	for _, so := range sos {
		if !sys.IsFile(so) {
			continue
		}
		name := strings.TrimSuffix(baseOf(so), coreSuffix)
		cores = append(cores, name)
		if ci, ok := readCoreInfo(data + "/info/" + name + "_libretro.info"); ok {
			info[name] = ci
		}
	}
	sort.Strings(cores)

	path := s.availablePath()
	old, _ := os.ReadFile(path)
	var prev map[string]json.RawMessage
	_ = json.Unmarshal(old, &prev)
	out, err := json.Marshal(struct {
		Format string              `json:"format"`
		Cores  []string            `json:"cores"`
		Hide   json.RawMessage     `json:"hide,omitempty"`
		Info   map[string]coreInfo `json:"info"`
	}{availableFormat, cores, prev["hide"], info})
	if err != nil {
		return
	}
	out = append(out, '\n')
	dir := dirOf(path)
	// init's umask is 077: the modes are set, not asked for
	if err := os.MkdirAll(dir, 0o755); err != nil {
		s.Log("making %s failed", dir)
		return
	}
	_ = os.Chmod(dir, 0o755)
	if bytes.Equal(old, out) {
		return
	}
	if err := fsx.WriteFileAtomic(path, out); err != nil {
		s.Log("writing %s failed", path)
		return
	}
	_ = os.Chmod(path, 0o644)
	s.Log("Yasaburo: %d RetroArch cores, %d with info", len(cores), len(info))
}

// AvailableJob: Yasaburo asked (after RetroArch ran, it may have new cores). Answers with the
// request's value once the file is written.
func (s *Setup) AvailableJob() {
	token := s.Props.Get(coresRequestProp)
	s.WriteAvailable()
	if token != "" {
		_ = s.Props.Set(coresDoneProp, token)
	}
}
