package achievements

import (
	"crypto/hmac"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"net/http"
	"regexp"
	"strings"
	"time"
)

const ListenAddress = "127.0.0.1:47673"
const localURL = "http://" + ListenAddress

var localTokenPattern = regexp.MustCompile(`^[A-Za-z0-9_-]{1,31}$`)

func LocalProfileToken(key []byte) string {
	mac := hmac.New(sha256.New, key)
	mac.Write([]byte("andr36oid-local-cheevos-v1"))
	// RetroArch stores the token in a 32-byte array, including its terminator.
	return hex.EncodeToString(mac.Sum(nil)[:15])
}

type ConfigBackup map[string][]string

type configField struct{ key, value string }

func localFields(token string) []configField {
	return []configField{
		{"cheevos_custom_host", localURL}, {"cheevos_username", localUser},
		{"cheevos_token", token}, {"cheevos_password", ""},
		{"cheevos_enable", "true"}, {"cheevos_hardcore_mode_enable", "false"},
		{"cheevos_test_unofficial", "false"}, {"cheevos_start_active", "false"},
	}
}

func parseField(line string) (string, string, bool) {
	key, value, ok := strings.Cut(strings.TrimSpace(line), "=")
	return strings.TrimSpace(key), strings.TrimSpace(value), ok
}

func EnableConfig(config []byte, token string) ([]byte, ConfigBackup, error) {
	if !localTokenPattern.MatchString(token) {
		return nil, nil, errors.New("Invalid local achievements profile")
	}
	keys := make(map[string]bool)
	fields := localFields(token)
	for _, field := range fields {
		keys[field.key] = true
	}
	saved := make(ConfigBackup)
	var kept []string
	for _, line := range strings.Split(strings.TrimSuffix(string(config), "\n"), "\n") {
		if strings.HasPrefix(strings.TrimSpace(line), "#include") {
			return nil, nil, errors.New("RetroArch config includes another config file")
		}
		key, value, ok := parseField(line)
		if !ok || !keys[key] {
			kept = append(kept, line)
			continue
		}
		switch key {
		case "cheevos_custom_host", "cheevos_username", "cheevos_token", "cheevos_password":
			if value != `""` && value != "" {
				return nil, nil, errors.New("RetroArch already has an achievements host or account configured")
			}
		}
		saved[key] = append(saved[key], line)
	}
	for _, field := range fields {
		kept = append(kept, field.key+` = "`+field.value+`"`)
	}
	return []byte(strings.Join(kept, "\n") + "\n"), saved, nil
}

// DisableConfig restores the original values for fields still under our control.
func DisableConfig(config []byte, saved ConfigBackup, token string) []byte {
	managed := make(map[string]string)
	for _, field := range localFields(token) {
		managed[field.key] = field.value
	}
	restored := make(map[string]bool)
	var kept []string
	for _, line := range strings.Split(strings.TrimSuffix(string(config), "\n"), "\n") {
		key, value, ok := parseField(line)
		match, owned := managed[key]
		if !ok || !owned || value != `"`+match+`"` && value != match {
			kept = append(kept, line)
			continue
		}
		if !restored[key] {
			kept = append(kept, saved[key]...)
			restored[key] = true
		}
	}
	return []byte(strings.Join(kept, "\n") + "\n")
}

func ActiveConfig(config []byte, token string) bool {
	values := make(map[string]string)
	for _, line := range strings.Split(string(config), "\n") {
		if key, value, ok := parseField(line); ok {
			values[key] = strings.Trim(value, `"`)
		}
	}
	return values["cheevos_custom_host"] == localURL && values["cheevos_username"] == localUser && values["cheevos_token"] == token
}

func (s *Service) Server() *http.Server {
	return &http.Server{Addr: ListenAddress, Handler: s, ReadHeaderTimeout: 3 * time.Second,
		ReadTimeout: 5 * time.Second, WriteTimeout: 10 * time.Second, IdleTimeout: 15 * time.Second, MaxHeaderBytes: 8192}
}
