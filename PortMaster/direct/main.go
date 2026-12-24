package main

import (
	"context"
	"encoding/hex"
	"encoding/xml"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

type node struct {
	XMLName  xml.Name
	Attr     []xml.Attr `xml:",any,attr"`
	Text     string     `xml:",chardata"`
	Children []node     `xml:",any"`
}

func (n node) attr(key string) string {
	for _, a := range n.Attr {
		if a.Name.Local == key {
			return a.Value
		}
	}
	return ""
}
func readXML(path string) (node, error) {
	var n node
	f, e := os.Open(path)
	if e != nil {
		return n, e
	}
	defer f.Close()
	s, e := f.Stat()
	if e != nil {
		return n, e
	}
	if !s.Mode().IsRegular() || s.Size() > 16<<20 {
		return n, errors.New("invalid XML file")
	}
	d := xml.NewDecoder(io.LimitReader(f, 16<<20))
	e = d.Decode(&n)
	return n, e
}
func entries(n node) map[string]node {
	out := map[string]node{}
	var walk func(node)
	walk = func(x node) {
		if k := x.attr("name"); k != "" {
			out[k] = x
		}
		for _, c := range x.Children {
			walk(c)
		}
	}
	walk(n)
	return out
}
func value(n node) string {
	if v := n.attr("value"); v != "" {
		return v
	}
	return n.Text
}
func setting(path, key string) (string, error) {
	n, e := readXML(path)
	if e != nil {
		return "", e
	}
	return value(entries(n)[key]), nil
}
func policy(root string) error {
	// AUTOAPK reclamation deletes apps-done. Require it only while the app
	// source is actually present, not forever on an already prepared console.
	needsApps := false
	for _, p := range []string{"dev/block/by-name/AUTOAPK", "dev/block/platform/ff370000.dwmmc/by-name/AUTOAPK", "dev/block/platform/ff390000.dwmmc/by-name/AUTOAPK"} {
		if _, e := os.Lstat(filepath.Join(root, p)); e == nil {
			needsApps = true
		}
	}
	if files, e := os.ReadDir(filepath.Join(root, "mnt/andr36oid-apps")); e == nil && len(files) > 0 {
		needsApps = true
	}
	if needsApps {
		if s, e := os.Lstat(filepath.Join(root, "metadata/andr36oid/apps-done")); e != nil || !s.Mode().IsRegular() {
			return errors.New("apps_incomplete")
		}
	}
	for _, f := range []string{"data/misc/gameconsole/firststart.done", "data/misc/gameconsole/preparation-library-ready"} {
		s, e := os.Lstat(filepath.Join(root, f))
		if e != nil || !s.Mode().IsRegular() {
			return errors.New("setup_incomplete")
		}
	}
	for _, p := range []struct{ path, key string }{{"data/system/users/0/settings_global.xml", "device_provisioned"}, {"data/system/users/0/settings_secure.xml", "user_setup_complete"}} {
		v, e := setting(filepath.Join(root, p.path), p.key)
		if e != nil || v != "1" {
			return errors.New("setup_incomplete")
		}
	}
	v, e := setting(filepath.Join(root, "data/system/users/0/settings_global.xml"), "andr36oid_parental_controls")
	if e != nil || (v != "" && v != "0") {
		return errors.New("parental_policy")
	}
	for _, p := range []struct{ path, key string }{{"data/user_de/0/org.andr36oid.playtime/shared_prefs/parental.xml", "on"}, {"data/user_de/0/org.andr36oid.playtime/shared_prefs/org.andr36oid.playtime_preferences.xml", "break_minutes"}, {"data/user/0/org.andr36oid.playtime/shared_prefs/org.andr36oid.playtime_preferences.xml", "break_minutes"}} {
		n, e := readXML(filepath.Join(root, p.path))
		if os.IsNotExist(e) {
			continue
		}
		if e != nil {
			return errors.New("parental_policy_unknown")
		}
		v := value(entries(n)[p.key])
		if v != "" && v != "false" && v != "0" {
			return errors.New("parental_policy")
		}
	}
	return nil
}
func networks(n node) []node {
	var out []node
	var walk func(node)
	walk = func(x node) {
		if x.XMLName.Local == "Network" {
			out = append(out, x)
			return
		}
		for _, c := range x.Children {
			walk(c)
		}
	}
	walk(n)
	return out
}
func hasElement(n node, key string) bool {
	if n.XMLName.Local == key {
		return true
	}
	for _, c := range n.Children {
		if hasElement(c, key) {
			return true
		}
	}
	return false
}
func ssidBytes(s string) ([]byte, error) {
	if strings.HasPrefix(s, "\"") {
		v, e := strconv.Unquote(s)
		return []byte(v), e
	}
	return hex.DecodeString(s)
}

// Export only supported plaintext records. Unsupported credentials are never
// decrypted, logged, or replaced in Android's store.
func wifiConfig(paths []string, ctrl string) ([]byte, int, error) {
	var out strings.Builder
	fmt.Fprintf(&out, "ctrl_interface=%s\nupdate_config=0\nap_scan=1\n", ctrl)
	seen := map[string]bool{}
	count := 0
	for _, p := range paths {
		doc, e := readXML(p)
		if os.IsNotExist(e) {
			continue
		}
		if e != nil {
			return nil, 0, errors.New("wifi_store_invalid")
		}
		for _, n := range networks(doc) {
			if hasElement(n, "EncryptedData") {
				continue
			}
			m := entries(n)
			ssid, e := ssidBytes(value(m["SSID"]))
			if e != nil || len(ssid) == 0 || len(ssid) > 32 {
				continue
			}
			psk := value(m["PreSharedKey"])
			keyMgmt := strings.TrimSpace(value(m["AllowedKeyMgmt"]))
			var key string
			switch keyMgmt {
			case "01":
				if m["PreSharedKey"].XMLName.Local != "null" && psk != "" {
					continue
				}
				key = "key_mgmt=NONE\n"
			case "02", "12":
				if strings.HasPrefix(psk, "\"") {
					// WifiConfigStore holds the raw wpa quoted passphrase,
					// not a Go string literal. Backslashes/quotes are data.
					if len(psk) < 2 || !strings.HasSuffix(psk, "\"") {
						continue
					}
					v := psk[1 : len(psk)-1]
					if len(v) < 8 || len(v) > 63 || strings.ContainsAny(v, "\r\n\x00") {
						continue
					}
					key = "key_mgmt=WPA-PSK\npsk=" + psk + "\n"
				} else {
					b, e := hex.DecodeString(psk)
					if e != nil || len(b) != 32 {
						continue
					}
					key = "key_mgmt=WPA-PSK\npsk=" + strings.ToLower(psk) + "\n"
				}
			default:
				continue
			}
			signature := string(ssid) + "\x00" + key
			if seen[signature] {
				continue
			}
			seen[signature] = true
			fmt.Fprintf(&out, "network={\nssid=%s\n%s", hex.EncodeToString(ssid), key)
			if value(m["HiddenSSID"]) == "true" {
				out.WriteString("scan_ssid=1\n")
			}
			out.WriteString("}\n")
			count++
		}
	}
	if count == 0 {
		return nil, 0, errors.New("no_supported_saved_network")
	}
	return []byte(out.String()), count, nil
}
func main() {
	if len(os.Args) < 2 {
		fmt.Fprintln(os.Stderr, "direct helper: command required")
		os.Exit(2)
	}
	var e error
	switch os.Args[1] {
	case "mounts":
		e = mountCommand(os.Args[2:])
	case "estheme-index":
		e = esThemeIndex(os.Args[2:], os.Stdout)
	case "estheme-extract":
		e = esThemeExtract(os.Args[2:])
	case "estheme-prune":
		e = esThemePrune(os.Args[2:])
	case "gamelist-merge":
		e = gamelistMerge(os.Args[2:], os.Stdin, os.Stdout)
	case "gamelist-move":
		e = gamelistMove(os.Args[2:])
	case "gamelist-settle":
		e = gamelistSettle(os.Args[2:])
	case "catalog-cache":
		e = catalogCacheCommand(os.Args[2:])
	case "content-prepare", "content-configure", "content-refresh", "content-pm-before", "content-es", "content-mcpe-mount", "content-mcpe-unmount", "content-mcpe-delete", "content-mcpe-reset":
		e = contentCommand(os.Args[1], os.Args[2:])
	case "descriptor-label":
		e = descriptorLabel(os.Stdin)
	case "descriptor-cache":
		e = descriptorCache(os.Args[2:], os.Stdin)
	case "setup-publish":
		e = setupPublish(os.Args[2:], os.Stdin)
	case "descriptor-read":
		if len(os.Args) != 4 {
			e = errors.New("descriptor-read needs a file and container id")
		} else {
			e = descriptorRead(os.Args[2], os.Args[3])
		}
	case "attempt":
		e = attemptCommand(os.Args[2:])
	case "history-begin":
		if len(os.Args) != 3 {
			e = errors.New("history-begin needs a state directory")
		} else {
			e = historyBegin(os.Args[2])
		}
	case "dhcp-probe":
		ctx, cancel := context.WithTimeout(context.Background(), 12*time.Second)
		_, e = acquireDHCP(ctx, "wlan0")
		cancel()
		if e == nil {
			fmt.Println("DHCP offer and acknowledgement verified; no address or route applied")
		}
	case "policy":
		root := "/"
		if len(os.Args) == 3 {
			root = os.Args[2]
		}
		e = policy(root)
		if e == nil {
			fmt.Println("ready")
		}
	case "wifi-config":
		if len(os.Args) < 5 {
			e = errors.New("wifi-config OUTPUT CONTROL STORE...")
			break
		}
		var data []byte
		var count int
		data, count, e = wifiConfig(os.Args[4:], os.Args[3])
		if e == nil {
			e = os.WriteFile(os.Args[2], data, 0600)
			if e == nil {
				fmt.Printf("supported_networks=%d\n", count)
			}
		}
	case "certified":
		e = certified()
	case "certify":
		e = certify()
	case "dns-snapshot":
		dnsSnapshot()
	case "stop-network":
		e = stopNetwork(os.Args[2:])
	case "startup-guard":
		if len(os.Args) != 4 {
			e = errors.New("startup-guard STATE BROKER")
		} else {
			e = startupGuard(os.Args[2], os.Args[3])
		}
	case "remember-network":
		e = rememberNetwork()
	case "wifi-profile-check":
		e = profileCheck()
	case "wifi-run":
		e = wifiRun()
	default:
		e = errors.New("unknown direct helper command")
	}
	if e != nil {
		fmt.Fprintln(os.Stderr, e)
		os.Exit(1)
	}
}
