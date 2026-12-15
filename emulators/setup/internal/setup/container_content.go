package setup

import (
	"bufio"
	"encoding/hex"
	"os"
	"path/filepath"
	"strings"

	"andr36oid/gcsetup/internal/fsx"
)

func containerHexID(value string) bool {
	return len(value) == 64 && strings.Trim(value, "0123456789abcdef") == ""
}

func (s *Setup) containerDescriptor(id string) map[string]string {
	if s.SubsystemControl == "" || !containerHexID(id) {
		return nil
	}
	path := filepath.Join(s.SubsystemControl, "containers", id+".conf")
	info, err := os.Lstat(path)
	if err != nil || !info.Mode().IsRegular() || info.Size() > 16384 {
		return nil
	}
	data, err := os.ReadFile(path)
	if err != nil || len(data) > 16384 {
		return nil
	}
	fields := map[string]string{}
	for _, line := range strings.Split(strings.TrimSpace(string(data)), "\n") {
		key, value, ok := strings.Cut(line, "=")
		if _, exists := fields[key]; !ok || exists {
			return nil
		}
		fields[key] = value
	}
	if fields["format"] != "1" || fields["id"] != id || !containerHexID(fields["generation"]) {
		return nil
	}
	return fields
}

// Android's tool entries always describe the saved default, never the live
// root of a temporary full-screen start or retained files on the games card.
func (s *Setup) defaultContainerContent() (string, bool) {
	if s.SubsystemControl == "" {
		return "", false
	}
	id := s.Props.Get("persist.sys.andr36oid.subsystem.selected")
	if id == "" {
		data, err := os.ReadFile(filepath.Join(s.BrokerState, "containers.tsv"))
		if err != nil || len(data) > 524288 {
			return "", true
		}
		for _, line := range strings.Split(string(data), "\n") {
			fields := strings.Split(line, "\t")
			if len(fields) < 20 || fields[8] != "fullscreen" || fields[11] != "1" {
				continue
			}
			if id != "" {
				return "", true
			}
			id = fields[0]
		}
	}
	descriptor := s.containerDescriptor(id)
	if descriptor == nil || descriptor["kind"] != "fullscreen" {
		return "", true
	}
	generation := descriptor["generation"]
	content := filepath.Join(s.BrokerState, "images", id, generation, "native1/content")
	resolved, err := filepath.EvalSymlinks(content)
	if err != nil || resolved != content || fsx.ReadTrim(content+"/generation") != generation {
		return "", true
	}
	if info, err := os.Lstat(content + "/manifest.tsv"); err != nil || !info.Mode().IsRegular() {
		return "", true
	}
	return content, true
}

// The default's native ports are advertised beside shared user ports.
func (s *Setup) nativePortOwnership() (map[string]bool, map[string]bool) {
	owned := map[string]bool{}
	allowed := map[string]bool{}
	if s.SubsystemControl == "" {
		return owned, allowed
	}
	files, _ := filepath.Glob(filepath.Join(s.SubsystemControl, "content-inventories", "*.tsv"))
	for _, path := range files {
		f, e := os.Open(path)
		if e != nil {
			continue
		}
		scanner := bufio.NewScanner(f)
		for scanner.Scan() {
			v := strings.Split(scanner.Text(), "\t")
			if len(v) != 4 {
				continue
			}
			b, e := hex.DecodeString(v[1])
			name := string(b)
			if e == nil && strings.HasPrefix(name, "ports/") {
				rel := strings.TrimPrefix(name, "ports/")
				if !strings.Contains(rel, "/") && strings.HasSuffix(strings.ToLower(rel), ".sh") {
					owned[rel] = true
				}
			}
		}
		f.Close()
	}
	if content, managed := s.defaultContainerContent(); managed && content != "" {
		items, _ := os.ReadDir(filepath.Join(content, "ports-view"))
		for _, d := range items {
			if d.Type().IsRegular() {
				allowed[d.Name()] = true
			}
		}
	}
	return owned, allowed
}
