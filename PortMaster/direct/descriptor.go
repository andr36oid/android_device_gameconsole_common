package main

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"syscall"
	"unicode"
	"unicode/utf8"
)

var descriptorID = regexp.MustCompile(`^[0-9a-f]{64}$`)
var descriptorVersion = regexp.MustCompile(`^[a-zA-Z0-9._+\-]*$`)
var descriptorHex = regexp.MustCompile(`^[0-9a-f]*$`)

func descriptorValidate(data []byte, id string) error {
	bad := errors.New("invalid container descriptor")
	if !descriptorID.MatchString(id) || len(data) > 16384 || strings.IndexByte(string(data), 0) >= 0 {
		return bad
	}
	fields := map[string]string{}
	for _, line := range strings.Split(string(data), "\n") {
		key, value, ok := strings.Cut(line, "=")
		if !ok {
			continue
		}
		if _, duplicate := fields[key]; duplicate {
			return bad
		}
		fields[key] = value
	}
	oneOf := func(key string, values ...string) bool {
		for _, v := range values {
			if fields[key] == v {
				return true
			}
		}
		return false
	}
	hexOK := func(key string, limit int) bool {
		v := fields[key]
		return len(v) <= limit && len(v)%2 == 0 && descriptorHex.MatchString(v)
	}
	if fields["format"] != "1" || fields["id"] != id || !descriptorID.MatchString(fields["generation"]) ||
		!oneOf("system", "darkos", "darkosre", "darkosen", "davos", "arkos", "arkos4clone", "darkos4clone", "mustardos", "openwrt", "debian", "other") ||
		!descriptorVersion.MatchString(fields["version"]) || !oneOf("transport", "file", "partition") ||
		!oneOf("default", "0", "1") || !oneOf("boot", "0", "1") || !oneOf("kind", "fullscreen", "background") ||
		!hexOK("source_path_hex", 8192) || !hexOK("name_hex", 512) {
		return bad
	}
	for key, allowed := range map[string][]string{
		"bg_network": {"none", "host", "nat"}, "bg_init": {"auto", "systemd", "procd", "openrc", "busybox", "sysv", "command"},
		"bg_removed": {"0", "1"}, "retroarch_sync": {"0", "1"},
	} {
		if fields[key] != "" && !oneOf(key, allowed...) {
			return bad
		}
	}
	for key, bounds := range map[string][2]int{"bg_cpu_shares": {2, 10240}, "bg_pids": {1, 2048}, "bg_stop_seconds": {1, 25}} {
		value := fields[key]
		if value == "" {
			continue
		}
		for _, c := range value {
			if c < '0' || c > '9' {
				return bad
			}
		}
		n, e := strconv.Atoi(value)
		if e != nil || n < bounds[0] || n > bounds[1] {
			return bad
		}
	}
	return nil
}

func descriptorBytes(path, id string) ([]byte, error) {
	// Never follow a descriptor link or block on a substituted FIFO/device.
	f, e := os.OpenFile(path, os.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0)
	if e != nil {
		return nil, e
	}
	defer f.Close()
	st, e := f.Stat()
	if e != nil {
		return nil, e
	}
	if !st.Mode().IsRegular() || st.Size() > 16384 {
		return nil, errors.New("invalid container descriptor file")
	}
	b, e := io.ReadAll(io.LimitReader(f, 16385))
	if e != nil {
		return nil, e
	}
	if e = descriptorValidate(b, id); e != nil {
		return nil, e
	}
	return b, nil
}
func descriptorRead(path, id string) error {
	b, e := descriptorBytes(path, id)
	if e != nil {
		return e
	}
	_, e = fmt.Fprintln(os.Stdout, strings.TrimRight(string(b), "\n"))
	return e
}

// A warm writer may reuse its exact previous result under the catalog lock.
// Any release input, path, generation or user descriptor edit invalidates it.
// This cache skips formatting only; root/completion/loop checks still run.
func descriptorCache(args []string, input io.Reader) error {
	if len(args) != 7 || (args[0] != "read" && args[0] != "remember") {
		return errors.New("invalid descriptor cache request")
	}
	b, e := descriptorBytes(args[1], args[2])
	if e != nil {
		return e
	}
	release, e := io.ReadAll(io.LimitReader(input, 16385))
	if e != nil {
		return e
	}
	if len(release) > 16384 {
		return errors.New("descriptor release record too large")
	}
	// Legacy own images can discover their version later from the staged root.
	// That external versions file is deliberately outside this formatting cache.
	// Keep the complete writer for those records so a new .VERSION is visible.
	localName := args[4]
	explicitVersion := false
	for _, line := range strings.Split(string(release), "\n") {
		if strings.HasPrefix(line, "source_name=") {
			localName = strings.TrimPrefix(line, "source_name=")
		}
		if strings.HasPrefix(line, "darkosen=") && len(strings.TrimPrefix(line, "darkosen=")) != 0 {
			explicitVersion = true
		}
	}
	if !explicitVersion && !regexp.MustCompile(`[0-9]{8}`).MatchString(args[4]) {
		return errors.New("descriptor version needs fresh discovery")
	}
	values := append(append([]string{}, args[2:]...), string(release), string(b))
	// Invalidate only guesses made before local DavOS support.
	if args[5] == "file" && strings.Contains(strings.ToLower(localName), "davos") {
		values = append(values, "local-davos-1")
	}
	encoded, _ := json.Marshal(values)
	sum := sha256.Sum256(encoded)
	key := fmt.Sprintf("2:%x\n", sum)
	path := args[1] + ".warm"
	if args[0] == "remember" {
		return contentAtomic(path, []byte(key), 0600)
	}
	f, e := os.OpenFile(path, os.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0)
	if e != nil {
		return e
	}
	defer f.Close()
	st, e := f.Stat()
	if e != nil {
		return e
	}
	if !st.Mode().IsRegular() || st.Size() > 128 {
		return errors.New("invalid descriptor cache file")
	}
	old, e := io.ReadAll(io.LimitReader(f, 129))
	if e != nil {
		return e
	}
	if string(old) != key {
		return errors.New("descriptor cache changed")
	}
	_, e = fmt.Fprintln(os.Stdout, strings.TrimRight(string(b), "\n"))
	return e
}

func descriptorLabel(reader io.Reader) error {
	data, e := io.ReadAll(io.LimitReader(reader, 16385))
	if e != nil {
		return e
	}
	if len(data) > 16384 {
		return errors.New("invalid container label record")
	}
	fields := map[string]string{}
	for _, line := range strings.Split(string(data), "\n") {
		key, value, ok := strings.Cut(line, "=")
		if ok {
			fields[key] = value
		}
	}
	plain := func(text string) string {
		return strings.TrimSpace(strings.Map(func(r rune) rune {
			if unicode.IsControl(r) {
				return ' '
			}
			return r
		}, strings.ToValidUTF8(text, "�")))
	}
	if raw, e := hex.DecodeString(fields["name_hex"]); e == nil && len(raw) <= 256 {
		if name := plain(string(raw)); name != "" {
			return descriptorEmitLabel(name)
		}
	}
	name := ""
	switch fields["system"] {
	case "darkos":
		name = "dArkOS"
	case "darkosre":
		name = "dArkOSRE"
	case "davos":
		name = "DavOS"
	case "darkosen":
		name = "dArkOSen"
	case "arkos":
		name = "ArkOS"
	case "arkos4clone":
		name = "ArkOS4Clone"
	case "darkos4clone":
		name = "dArkOS4Clone"
	case "mustardos":
		name = "MustardOS"
	case "openwrt":
		name = "OpenWrt"
	case "debian":
		name = "Debian"
	}
	if name != "" {
		if version := plain(fields["version"]); version != "" {
			name += " " + version
		}
	} else {
		if raw, e := hex.DecodeString(fields["source_path_hex"]); e == nil && len(raw) <= 4096 {
			name = plain(filepath.Base(string(raw)))
			if name == "." || name == "/" {
				name = ""
			}
		}
		if name == "" {
			name = "the chosen container"
		}
	}
	return descriptorEmitLabel(name)
}

func descriptorEmitLabel(name string) error {
	// This same label crosses Android's 91-byte property boundary. Keep Unicode
	// whole; the app's catalog still retains the full user-entered display name.
	if len(name) > 91 {
		name = name[:88]
		for !utf8.ValidString(name) {
			name = name[:len(name)-1]
		}
		name += "…"
	}
	_, e := fmt.Fprintln(os.Stdout, name)
	return e
}
