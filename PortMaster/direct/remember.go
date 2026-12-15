package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"net"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

const rememberedPath = "/metadata/andr36oid/direct-network.json"

type rememberedNetwork struct {
	Format   int    `json:"format"`
	DataUUID string `json:"data_uuid"`
	SSIDHash string `json:"ssid_sha256"`
	MAC      string `json:"mac"`
}

func currentDataUUID() (string, error) {
	b, e := dataBlock()
	if e != nil {
		return "", e
	}
	return filesystemUUID(b)
}
func profileBlocks(data []byte) (string, []string) {
	text := string(data)
	at := strings.Index(text, "network={\n")
	if at < 0 {
		return "", nil
	}
	header := text[:at]
	var blocks []string
	for at >= 0 {
		end := strings.Index(text[at:], "}\n")
		if end < 0 {
			return "", nil
		}
		end += at + 2
		blocks = append(blocks, text[at:end])
		next := strings.Index(text[end:], "network={\n")
		if next < 0 {
			break
		}
		at = end + next
	}
	return header, blocks
}
func blockSSID(block string) []byte {
	for _, line := range strings.Split(block, "\n") {
		if strings.HasPrefix(line, "ssid=") {
			b, _ := hex.DecodeString(strings.TrimPrefix(line, "ssid="))
			return b
		}
	}
	return nil
}
func rememberedProfile(data []byte) ([]byte, net.HardwareAddr, bool) {
	s, e := os.Lstat(rememberedPath)
	if e != nil || !s.Mode().IsRegular() || s.Size() > 2048 {
		return nil, nil, false
	}
	b, e := os.ReadFile(rememberedPath)
	if e != nil {
		return nil, nil, false
	}
	var r rememberedNetwork
	if json.Unmarshal(b, &r) != nil || r.Format != 1 {
		return nil, nil, false
	}
	uuid, e := currentDataUUID()
	if e != nil || r.DataUUID != uuid {
		return nil, nil, false
	}
	mac, e := net.ParseMAC(r.MAC)
	if e != nil || len(mac) != 6 || mac[0]&1 != 0 {
		return nil, nil, false
	}
	header, blocks := profileBlocks(data)
	for _, block := range blocks {
		h := sha256.Sum256(blockSSID(block))
		if hex.EncodeToString(h[:]) == r.SSIDHash {
			return []byte(header + block), mac, true
		}
	}
	return nil, nil, false
}
func rememberNetwork() error {
	if prop("sys.andr36oid.subsystem.direct") == "1" {
		return errors.New("Android_network_not_owned")
	}
	paths := []string{"/data/misc/apexdata/com.android.wifi/WifiConfigStore.xml", "/data/misc_ce/0/apexdata/com.android.wifi/WifiConfigStore.xml", "/data/misc/wifi/WifiConfigStore.xml", "/data/misc_ce/0/wifi/WifiConfigStore.xml"}
	data, _, e := wifiConfig(paths, "/private")
	if e != nil {
		return e
	}
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	status, e := control(ctx, "IFNAME=wlan0 STATUS")
	if e != nil {
		return errors.New("Android_wifi_status_unavailable")
	}
	var ssid []byte
	completed := false
	for _, line := range strings.Split(status, "\n") {
		if line == "wpa_state=COMPLETED" {
			completed = true
		}
		if strings.HasPrefix(line, "ssid=") {
			text := strings.TrimPrefix(line, "ssid=")
			decoded, err := strconv.Unquote("\"" + text + "\"")
			if err != nil {
				return errors.New("Android_ssid_encoding")
			}
			ssid = []byte(decoded)
		}
	}
	if !completed || len(ssid) == 0 {
		return errors.New("Android_wifi_not_connected")
	}
	_, blocks := profileBlocks(data)
	supported := false
	for _, block := range blocks {
		if bytes.Equal(blockSSID(block), ssid) {
			supported = true
			break
		}
	}
	if !supported {
		return errors.New("Android_current_profile_unsupported")
	}
	nic, e := net.InterfaceByName("wlan0")
	if e != nil || len(nic.HardwareAddr) != 6 {
		return errors.New("Android_wifi_interface")
	}
	uuid, e := currentDataUUID()
	if e != nil {
		return e
	}
	h := sha256.Sum256(ssid)
	r := rememberedNetwork{1, uuid, hex.EncodeToString(h[:]), nic.HardwareAddr.String()}
	encoded, e := json.Marshal(r)
	if e != nil {
		return e
	}
	dir := filepath.Dir(rememberedPath)
	if e = os.MkdirAll(dir, 0700); e != nil {
		return e
	}
	f, e := os.CreateTemp(dir, ".direct-network.")
	if e != nil {
		return e
	}
	name := f.Name()
	defer os.Remove(name)
	if _, e = f.Write(encoded); e == nil {
		e = f.Sync()
	}
	if closeErr := f.Close(); e == nil {
		e = closeErr
	}
	if e != nil {
		return e
	}
	return os.Rename(name, rememberedPath)
}
