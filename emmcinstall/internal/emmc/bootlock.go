package emmc

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"
)

// Same mkdir + pid protocol as ktweaks, hotfix, report and dtbhint. Never
// steal a live lock, including our own pid in another goroutine.
func withBootLock(path string, wait time.Duration, fn func() error) error {
	deadline := time.Now().Add(wait)
	for {
		err := os.Mkdir(path, 0700)
		if err == nil {
			break
		}
		if !errors.Is(err, os.ErrExist) {
			return err
		}
		raw, _ := os.ReadFile(filepath.Join(path, "pid"))
		pid, pe := strconv.Atoi(strings.TrimSpace(string(raw)))
		if pe == nil && pid > 0 && errors.Is(syscall.Kill(pid, 0), syscall.ESRCH) {
			// Missing pid may be a holder between mkdir and publication: wait.
			if err := os.RemoveAll(path); err != nil {
				return err
			}
			continue
		}
		if !time.Now().Before(deadline) {
			return errors.New("BOOT is busy; try again in a moment")
		}
		time.Sleep(min(200*time.Millisecond, time.Until(deadline)))
	}
	defer os.RemoveAll(path)
	if err := os.WriteFile(filepath.Join(path, "pid"), []byte(strconv.Itoa(os.Getpid())), 0600); err != nil {
		return err
	}
	// Match the shell helpers' abandoned-mount cleanup before another FAT mount.
	if path == "/dev/andr36oid-boot.lock" {
		raw, err := os.ReadFile("/proc/mounts")
		if err != nil {
			return err
		}
		for _, line := range strings.Split(string(raw), "\n") {
			f := strings.Fields(line)
			if len(f) < 3 || !strings.HasPrefix(f[1], "/mnt/andr36oid-") || !strings.HasSuffix(f[1], "-boot") {
				continue
			}
			if err := syscall.Unmount(f[1], 0); err != nil {
				return fmt.Errorf("previous BOOT mount is still busy: %w", err)
			}
		}
	}
	return fn()
}
