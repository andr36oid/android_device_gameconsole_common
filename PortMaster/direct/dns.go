package main

import (
	"context"
	"fmt"
	"net"
	"os"
	"os/exec"
	"strings"
	"time"
)

// The full-screen and background guests share this source of Android's current
// default-link DNS. Querying it is bounded and never blocks direct boot's Wi-Fi.
func androidDNS(snapshot string) []string {
	active := ""
	for _, line := range strings.Split(snapshot, "\n") {
		if strings.Contains(line, "Active default network:") {
			f := strings.Fields(line)
			if len(f) > 0 {
				active = f[len(f)-1]
			}
			break
		}
	}
	if active == "" {
		return nil
	}
	for _, line := range strings.Split(snapshot, "\n") {
		if !strings.Contains(line, "network{"+active+"}") {
			continue
		}
		_, tail, ok := strings.Cut(line, "DnsAddresses:")
		if !ok {
			continue
		}
		_, tail, ok = strings.Cut(tail, "[")
		if !ok {
			continue
		}
		tail, _, ok = strings.Cut(tail, "]")
		if !ok {
			continue
		}
		return validDNS(strings.Fields(strings.NewReplacer(",", " ", "/", " ").Replace(tail)))
	}
	return nil
}
func validDNS(values []string) []string {
	var out []string
	seen := map[string]bool{}
	for _, value := range values {
		ip := net.ParseIP(value)
		if ip == nil || ip.IsLoopback() || ip.IsUnspecified() || ip.IsMulticast() || ip.IsLinkLocalUnicast() {
			continue
		}
		value = ip.String()
		if !seen[value] {
			out = append(out, value)
			seen[value] = true
		}
	}
	return out
}
func resolvDNS(data string) []string {
	var values []string
	for _, line := range strings.Split(data, "\n") {
		f := strings.Fields(line)
		if len(f) >= 2 && f[0] == "nameserver" {
			values = append(values, f[1])
		}
	}
	return validDNS(values)
}
func collectDNS(query func(string, ...string) string, read func(string) ([]byte, error)) string {
	var dns []string
	nativeFallback := false
	if query("getprop", "init.svc.zygote") == "running" {
		snapshot := query("dumpsys", "-t", "1", "connectivity", "--short")
		dns = androidDNS(snapshot)
		nativeFallback = snapshot == ""
		// Older builds publish properties; never invent a public resolver.
		if len(dns) == 0 {
			for _, key := range []string{"net.dns1", "net.dns2", "net.dns3", "net.dns4"} {
				dns = append(dns, validDNS([]string{query("getprop", key)})...)
			}
		}
	} else {
		nativeFallback = true
	}
	if len(dns) == 0 && nativeFallback {
		for _, path := range []string{"/data/misc/andr36oid-subsystem/direct/resolv.conf", "/data/local/tmp/portmaster/resolv.conf"} {
			data, e := read(path)
			if e == nil {
				dns = resolvDNS(string(data))
				if len(dns) > 0 {
					break
				}
			}
		}
	}
	if len(dns) == 0 {
		for _, path := range []string{"/etc/resolv.conf", "/system/etc/resolv.conf"} {
			data, e := read(path)
			if e == nil {
				dns = resolvDNS(string(data))
				if len(dns) > 0 {
					break
				}
			}
		}
	}
	var result strings.Builder
	for _, ip := range validDNS(dns) {
		fmt.Fprintf(&result, "nameserver %s\n", ip)
	}
	result.WriteString("options timeout:2 attempts:2\n")
	return result.String()
}
func dnsSnapshot() {
	// One shared deadline bounds all Binder/property fallback work, not each query.
	ctx, cancel := context.WithTimeout(context.Background(), 1500*time.Millisecond)
	defer cancel()
	query := func(name string, args ...string) string {
		b, _ := exec.CommandContext(ctx, "/system/bin/"+name, args...).Output()
		return strings.TrimSpace(string(b))
	}
	fmt.Print(collectDNS(query, os.ReadFile))
}
