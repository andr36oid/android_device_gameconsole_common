package main

import (
	"bytes"
	"errors"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"
)

func processStamp(pid string) string {
	if _, e := strconv.ParseUint(pid, 10, 32); e != nil {
		return ""
	}
	b, e := os.ReadFile("/proc/" + pid + "/stat")
	if e != nil {
		return ""
	}
	at := bytes.LastIndexByte(b, ')')
	if at < 0 {
		return ""
	}
	f := strings.Fields(string(b[at+1:]))
	if len(f) < 20 || f[0] == "Z" {
		return ""
	}
	return f[19]
}
func startupRecord(path string) (map[string]string, error) {
	s, e := os.Lstat(path)
	if e != nil {
		return nil, e
	}
	if !s.Mode().IsRegular() || s.Size() > 2048 {
		return nil, errors.New("startup_record")
	}
	b, e := os.ReadFile(path)
	if e != nil {
		return nil, e
	}
	out := map[string]string{}
	for _, line := range strings.Split(string(b), "\n") {
		k, v, ok := strings.Cut(line, "=")
		if !ok {
			continue
		}
		if _, ok = out[k]; ok {
			return nil, errors.New("startup_duplicate")
		}
		out[k] = v
	}
	return out, nil
}
func bootstrapRunning(after uint64) bool {
	entries, e := os.ReadDir("/proc")
	if e != nil {
		return false
	}
	for _, p := range entries {
		if !p.IsDir() {
			continue
		}
		stamp := processStamp(p.Name())
		n, e := strconv.ParseUint(stamp, 10, 64)
		if e != nil || n < after {
			continue
		}
		b, e := os.ReadFile("/proc/" + p.Name() + "/cmdline")
		if e != nil {
			continue
		}
		a := bytes.Split(b, []byte{0})
		if len(a) >= 3 && string(a[1]) == "/system/etc/andr36oid-subsystem.sh" && string(a[2]) == "launch-prop" {
			return true
		}
	}
	return false
}
func startupGuard(state, broker string) error {
	b, e := os.ReadFile("/proc/sys/kernel/random/boot_id")
	if e != nil {
		return e
	}
	boot := strings.TrimSpace(string(b))
	deadline := time.Now().Add(45 * time.Second)
	var deadAt time.Time
	for time.Now().Before(deadline) {
		r, e := startupRecord(filepath.Join(state, "startup"))
		if e != nil {
			return errors.New("startup_record_unavailable")
		}
		if r["boot"] != boot || r["mode"] == "android" {
			return nil
		}
		if r["mode"] != "preparing" && r["mode"] != "admitted" {
			return errors.New("startup_mode")
		}
		pid, _ := os.ReadFile(filepath.Join(broker, "session.lock/pid"))
		stamp, _ := os.ReadFile(filepath.Join(broker, "session.lock/start_time"))
		ownerBoot, _ := os.ReadFile(filepath.Join(broker, "session.lock/boot_id"))
		p := strings.TrimSpace(string(pid))
		s := strings.TrimSpace(string(stamp))
		if strings.TrimSpace(string(ownerBoot)) == boot && s != "" && processStamp(p) == s {
			return nil
		}
		after, stampErr := strconv.ParseUint(r["controller_start"], 10, 64)
		if stampErr != nil || after == 0 {
			return errors.New("startup_controller_identity")
		}
		if r["mode"] == "admitted" && after > 0 && bootstrapRunning(after) {
			return nil
		}
		if processStamp(r["controller_pid"]) != r["controller_start"] {
			if deadAt.IsZero() {
				deadAt = time.Now()
			}
			if time.Since(deadAt) > 2*time.Second {
				return errors.New("startup_controller_ended")
			}
		}
		// Independent safety observation only; this process never gates startup.
		time.Sleep(100 * time.Millisecond)
	}
	return errors.New("startup_controller_stalled")
}

func stopNetwork(args []string) error {
	if len(args) != 3 && (len(args) != 4 || args[3] != "handoff") {
		return errors.New("network_worker_identity")
	}
	b, e := os.ReadFile("/proc/sys/kernel/random/boot_id")
	if e != nil {
		return e
	}
	if strings.TrimSpace(string(b)) != args[2] {
		return nil
	}
	// Keep accepting the old "handoff" argument, but never retain native
	// networking processes. The framework's HAL can reset the adapter.
	signal := syscall.SIGTERM
	pid, e := strconv.Atoi(args[0])
	if e != nil || pid <= 1 || pid == os.Getpid() {
		return errors.New("network_worker_pid")
	}
	if processStamp(args[0]) != args[1] {
		return nil
	}
	raw, _, errno := syscall.Syscall(434, uintptr(pid), 0, 0)
	if errno == 0 {
		fd := int(raw)
		defer syscall.Close(fd)
		if processStamp(args[0]) != args[1] {
			return nil
		}
		_, _, errno = syscall.Syscall6(424, uintptr(fd), uintptr(signal), 0, 0, 0, 0)
		if errno != 0 && errno != syscall.ESRCH {
			return errors.New("network_worker_signal")
		}
	} else {
		if errno != syscall.ENOSYS && errno != syscall.EINVAL {
			return errors.New("network_worker_pidfd")
		}
		if processStamp(args[0]) != args[1] {
			return nil
		}
		if e = syscall.Kill(pid, signal); e != nil && e != syscall.ESRCH {
			return errors.New("network_worker_signal")
		}
	}
	deadline := time.Now().Add(8 * time.Second)
	for processStamp(args[0]) == args[1] {
		if time.Now().After(deadline) {
			return errors.New("network_worker_did_not_release_resources")
		}
		time.Sleep(20 * time.Millisecond)
	}
	return nil
}
