package main

import (
	"bytes"
	"context"
	"encoding/hex"
	"errors"
	"fmt"
	"net"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"strings"
	"syscall"
	"time"
)

func command(ctx context.Context, args ...string) error {
	if len(args) == 0 {
		return errors.New("command")
	}
	return exec.CommandContext(ctx, args[0], args[1:]...).Run()
}
func prop(key string) string {
	b, _ := exec.Command("/system/bin/getprop", key).Output()
	return strings.TrimSpace(string(b))
}
func control(ctx context.Context, cmd string) (string, error) {
	local := &net.UnixAddr{Name: fmt.Sprintf("@a36-direct-%d-%d", os.Getpid(), time.Now().UnixNano()), Net: "unixgram"}
	c, e := net.DialUnix("unixgram", local, &net.UnixAddr{Name: "/dev/socket/wpa_wlan0", Net: "unixgram"})
	if e != nil {
		return "", e
	}
	defer c.Close()
	deadline := time.Now().Add(time.Second)
	if d, ok := ctx.Deadline(); ok && d.Before(deadline) {
		deadline = d
	}
	c.SetDeadline(deadline)
	if _, e = c.Write([]byte(cmd)); e != nil {
		return "", e
	}
	b := make([]byte, 8192)
	n, e := c.Read(b)
	return strings.TrimSpace(string(b[:n])), e
}
func requestAssociation(ctx context.Context, exchange func(context.Context, string) (string, error)) error {
	// Android suppresses the upstream initial scan in driver_init. Adding a
	// configured interface alone therefore leaves it DISCONNECTED indefinitely.
	result, e := exchange(ctx, "IFNAME=wlan0 REASSOCIATE")
	if e != nil || result != "OK" {
		return errors.New("wifi_association_request_failed")
	}
	return nil
}

// Stop native protocol ownership even when preserving a link once looked safe.
// A framework HAL reset invalidates this process's nl80211/EAPOL descriptors.
func releaseNativeSupplicant(exchange func(context.Context, string) (string, error), run func(context.Context, ...string) error, attached bool) {
	cleanup, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	if attached {
		exchange(cleanup, "INTERFACE_REMOVE wlan0")
	}
	run(cleanup, "/system/bin/setprop", "ctl.stop", "wpa_supplicant")
}

func wifiRuntimePurge(dir string) error {
	if e := os.Remove(filepath.Join(dir, "network.conf")); e != nil && !os.IsNotExist(e) {
		return errors.New("wifi_stale_config_cleanup")
	}
	return nil
}
func wifiRun() (result error) {
	const dir = "/data/vendor/wifi/wpa/andr36oid-direct"
	// Purge a killed/abandoned worker's credential copy even if Wi-Fi is now off,
	// Android is running, or reading the saved settings fails.
	if e := wifiRuntimePurge(dir); e != nil {
		return e
	}
	defer wifiRuntimePurge(dir)
	lastState, lastDHCP := "", ""
	statePath := os.Getenv("A36_STATE")
	if statePath == "" {
		statePath = "/data/local/tmp/portmaster"
	}
	attemptID := os.Getenv("A36_ATTEMPT_ID")
	if attemptID != "" {
		attemptCommand([]string{"step", statePath, attemptID, "7", "begin", "starting"})
	}
	fmt.Printf("direct Wi-Fi: boot=%s attempt=%s start_ms=%d\n", attemptBoot(), os.Getenv("A36_ATTEMPT_ID"), uptimeMS())
	command(context.Background(), "/system/bin/setprop", "sys.andr36oid.subsystem.direct_network", "starting")
	defer func() {
		if result != nil || prop("sys.andr36oid.subsystem.direct_network") != "ready" {
			command(context.Background(), "/system/bin/setprop", "sys.andr36oid.subsystem.direct_network", "failed")
			code := "network_start_failed"
			if result != nil && (result.Error() == "wifi_disabled" || result.Error() == "no_supported_saved_network") {
				code = "network_offline"
			}
			if id := os.Getenv("A36_ATTEMPT_ID"); id != "" {
				state := os.Getenv("A36_STATE")
				if state == "" {
					state = "/data/local/tmp/portmaster"
				}
				attemptCommand([]string{"step", state, id, "7", "end", "note"})
				attemptCommand([]string{"note", state, id, code})
				if lastState != "" {
					attemptCommand([]string{"note", state, id, "Wi-Fi state: " + lastState})
				}
				if lastDHCP != "" {
					attemptCommand([]string{"note", state, id, "DHCP: " + lastDHCP})
				}
			}
		}
	}()
	// SIGUSR1 is accepted for old brokers, but now releases ownership exactly
	// like TERM. Android must never inherit the native supplicant's driver fds.
	ctx, cancel := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT, syscall.SIGUSR1)
	defer cancel()
	var active *dhcpLease
	var expires time.Time

	if prop("sys.andr36oid.subsystem.direct") != "1" {
		return errors.New("direct_network_not_owned")
	}
	if exec.Command("/system/bin/pidof", "system_server").Run() == nil {
		return errors.New("framework_already_running")
	}
	enabled, e := setting("/data/system/users/0/settings_global.xml", "wifi_on")
	if e != nil || enabled != "1" {
		return errors.New("wifi_disabled")
	}
	if e = os.MkdirAll(dir, 0700); e != nil {
		return errors.New("wifi_runtime_directory")
	}
	cfg := filepath.Join(dir, "network.conf")
	paths := []string{"/data/misc/apexdata/com.android.wifi/WifiConfigStore.xml", "/data/misc_ce/0/apexdata/com.android.wifi/WifiConfigStore.xml", "/data/misc/wifi/WifiConfigStore.xml", "/data/misc_ce/0/wifi/WifiConfigStore.xml"}
	data, count, e := wifiConfig(paths, filepath.Join(dir, "sockets"))
	if e != nil {
		return e
	}
	data, savedMAC, e := nativeProfile(paths, data)
	if e != nil {
		return e
	}
	if _, e = net.InterfaceByName("wlan0"); e != nil {
		helper := os.Getenv("A36_DIRECT_WIFI_HELPER")
		if helper == "" {
			helper = "/vendor/bin/andr36oid-wifi-start"
		}
		load, done := context.WithTimeout(ctx, 20*time.Second)
		loader := exec.CommandContext(load, helper)
		loader.Env = append(os.Environ(), "LD_LIBRARY_PATH=/vendor/lib64:/system/lib64")
		loader.Stderr = os.Stderr
		err := loader.Run()
		done()
		if err != nil {
			return errors.New("wifi_driver_start_failed")
		}
	}
	nic, e := net.InterfaceByName("wlan0")
	if e != nil {
		return errors.New("wifi_interface_unavailable")
	}
	originalMAC := append(net.HardwareAddr(nil), nic.HardwareAddr...)
	if savedMAC != nil && !bytes.Equal(originalMAC, savedMAC) {
		if e = command(ctx, "/system/bin/ip", "link", "set", "wlan0", "down"); e != nil {
			return errors.New("wifi_interface_down")
		}
		if e = command(ctx, "/system/bin/ip", "link", "set", "wlan0", "address", savedMAC.String()); e != nil {
			return errors.New("wifi_saved_mac_apply")
		}
		defer func() {
			cleanup, c := context.WithTimeout(context.Background(), 2*time.Second)
			defer c()
			command(cleanup, "/system/bin/ip", "link", "set", "wlan0", "down")
			command(cleanup, "/system/bin/ip", "link", "set", "wlan0", "address", originalMAC.String())
		}()
	}
	if e = os.WriteFile(cfg, data, 0600); e != nil {
		return errors.New("wifi_runtime_config")
	}
	// Only the privileged Wi-Fi service and root can read this runtime copy.
	if e = os.Chown(dir, 1010, 1010); e != nil {
		return e
	}
	if e = os.Chown(cfg, 1010, 1010); e != nil {
		return e
	}
	label, e := exec.Command("/system/bin/stat", "-c", "%C", "/data/vendor/wifi/wpa").Output()
	if e != nil {
		return errors.New("wifi_runtime_label")
	}
	if e = command(ctx, "/system/bin/chcon", strings.TrimSpace(string(label)), dir, cfg); e != nil {
		return errors.New("wifi_runtime_label")
	}
	if e = command(ctx, "/system/bin/setprop", "ctl.start", "wpa_supplicant"); e != nil {
		return e
	}
	attached := false
	defer func() { releaseNativeSupplicant(control, command, attached) }()
	// This readiness loop belongs solely to the background worker. It never gates
	// storage, the init action queue, or the first guest frame.
	end := time.Now().Add(8 * time.Second)
	for !attached && time.Now().Before(end) && ctx.Err() == nil {
		r, err := control(ctx, "INTERFACE_ADD wlan0\t"+cfg+"\tnl80211\t"+filepath.Join(dir, "sockets"))
		if err == nil && r == "OK" {
			attached = true
			break
		}
		select {
		case <-ctx.Done():
			return nil
		case <-time.After(100 * time.Millisecond):
		}
	}
	if !attached {
		return errors.New("supplicant_interface_unavailable")
	}
	if e = requestAssociation(ctx, control); e != nil {
		return e
	}
	fmt.Printf("direct Wi-Fi: supported_networks=%d; associating in background\n", count)
	defer func() {
		if active != nil {
			removeLease("wlan0", *active)
		}
	}()
	for ctx.Err() == nil {
		if active != nil && time.Now().After(expires) {
			removeLease("wlan0", *active)
			active = nil
		}
		r, e := control(ctx, "IFNAME=wlan0 STATUS")
		state := "control_unavailable"
		if e == nil {
			for _, line := range strings.Split(r, "\n") {
				if strings.HasPrefix(line, "wpa_state=") {
					state = strings.TrimPrefix(line, "wpa_state=")
				}
			}
		}
		if state != lastState {
			fmt.Printf("direct Wi-Fi: state=%s uptime_ms=%d\n", state, uptimeMS())
			lastState = state
		}
		if e == nil && strings.Contains("\n"+r+"\n", "\nwpa_state=COMPLETED\n") {
			lease, e := acquireDHCP(ctx, "wlan0")
			if e != nil && e.Error() != lastDHCP {
				fmt.Printf("direct Wi-Fi: DHCP error=%s uptime_ms=%d\n", e.Error(), uptimeMS())
				lastDHCP = e.Error()
			}
			if e == nil {
				if active != nil && (!active.address.Equal(lease.address) || !active.mask.Equal(lease.mask)) {
					removeLease("wlan0", *active)
					active = nil
				}
				if e = applyLease(ctx, "wlan0", lease); e != nil {
					return errors.New("dhcp_apply_failed")
				}
				active = &lease
				expires = time.Now().Add(time.Duration(lease.seconds) * time.Second)
				command(ctx, "/system/bin/setprop", "sys.andr36oid.subsystem.direct_network", "ready")
				if id := os.Getenv("A36_ATTEMPT_ID"); id != "" {
					state := os.Getenv("A36_STATE")
					if state == "" {
						state = "/data/local/tmp/portmaster"
					}
					attemptCommand([]string{"step", state, id, "7", "end", "ok"})
				}
				fmt.Println("direct Wi-Fi: DHCP ready")
				expiry := time.NewTimer(time.Duration(lease.seconds/2) * time.Second)
				select {
				case <-ctx.Done():
					expiry.Stop()
					return nil
				case <-expiry.C:
				}
			}
		}
		select {
		case <-ctx.Done():
			return nil
		case <-time.After(time.Second):
		}
	}
	return nil
}

// Android stores a stable randomized MAC per saved network. Reuse it for the
// selected profile so DHCP/adbd do not unexpectedly acquire a different identity.
// The initial native worker selects one supported profile; other profiles remain
// in Android's store and are never rewritten.
func nativeProfile(paths []string, data []byte) ([]byte, net.HardwareAddr, error) {
	if selected, mac, ok := rememberedProfile(data); ok {
		return selected, mac, nil
	}
	text := string(data)
	start := strings.Index(text, "network={\n")
	if start < 0 {
		return nil, nil, errors.New("wifi_profile")
	}
	end := strings.Index(text[start:], "}\n")
	if end < 0 {
		return nil, nil, errors.New("wifi_profile")
	}
	end += start + 2
	selected := text[:start] + text[start:end]
	var wanted []byte
	for _, line := range strings.Split(text[start:end], "\n") {
		if strings.HasPrefix(line, "ssid=") {
			wanted, _ = hex.DecodeString(strings.TrimPrefix(line, "ssid="))
		}
	}
	for _, path := range paths {
		doc, e := readXML(path)
		if os.IsNotExist(e) {
			continue
		}
		if e != nil {
			return nil, nil, errors.New("wifi_profile_store")
		}
		for _, n := range networks(doc) {
			m := entries(n)
			ssid, e := ssidBytes(value(m["SSID"]))
			if e != nil || !bytes.Equal(ssid, wanted) {
				continue
			}
			mode := value(m["MacRandomizationSetting"])
			if mode == "" || mode == "0" {
				return []byte(selected), nil, nil
			}
			if mode != "1" {
				return nil, nil, errors.New("wifi_mac_policy_unsupported")
			}
			mac, e := net.ParseMAC(value(m["RandomizedMacAddress"]))
			if e != nil || len(mac) != 6 || mac[0]&1 != 0 || bytes.Equal(mac, []byte{2, 0, 0, 0, 0, 0}) {
				return nil, nil, errors.New("wifi_saved_mac_unavailable")
			}
			return []byte(selected), mac, nil
		}
	}
	return nil, nil, errors.New("wifi_profile_missing")
}

func profileCheck() error {
	paths := []string{"/data/misc/apexdata/com.android.wifi/WifiConfigStore.xml", "/data/misc_ce/0/apexdata/com.android.wifi/WifiConfigStore.xml", "/data/misc/wifi/WifiConfigStore.xml", "/data/misc_ce/0/wifi/WifiConfigStore.xml"}
	data, count, e := wifiConfig(paths, "/private")
	if e != nil {
		return e
	}
	_, mac, e := nativeProfile(paths, data)
	if e != nil {
		return e
	}
	if mac == nil {
		fmt.Printf("supported_profiles=%d mac_policy=factory\n", count)
		return nil
	}
	nic, e := net.InterfaceByName("wlan0")
	if e != nil {
		return errors.New("wifi_interface_unavailable")
	}
	fmt.Printf("supported_profiles=%d saved_mac_matches_current=%t\n", count, bytes.Equal(mac, nic.HardwareAddr))
	return nil
}
