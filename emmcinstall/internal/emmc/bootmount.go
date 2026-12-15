package emmc

import (
	"fmt"
	"os"
	"runtime"
	"strings"
	"syscall"
	"time"
)

func execPrivateInstaller(binary string, args, env []string) error {
	// Namespace membership is per thread. Re-exec on this thread before any
	// installer work so every thread in the new Go runtime sees the same mounts.
	runtime.LockOSThread()
	if err := syscall.Unshare(syscall.CLONE_NEWNS); err != nil {
		runtime.UnlockOSThread()
		return fmt.Errorf("create installer mount namespace: %w", err)
	}
	// Keep Android's vold mount and unmount events visible, including when
	// releaseSlot2 ejects a volume before reusing that card.
	if err := syscall.Mount("", "/", "", syscall.MS_REC|syscall.MS_SLAVE, ""); err != nil {
		return fmt.Errorf("isolate installer mounts: %w", err)
	}
	return syscall.Exec(binary, args, env)
}

func installerBootMount(mountInfo, point string) (bool, error) {
	found := false
	for _, line := range strings.Split(mountInfo, "\n") {
		mount, filesystem, _ := strings.Cut(line, " - ")
		fields, fs := strings.Fields(mount), strings.Fields(filesystem)
		if len(fields) < 6 || fields[4] != point {
			continue
		}
		if found || fields[3] != "/" || len(fs) < 3 || fs[0] != "vfat" {
			return false, fmt.Errorf("unexpected mount at %s", point)
		}
		found = true
	}
	return found, nil
}

func cleanInstallerBootMount(mountInfo, point string, unmount func(string, int) error) error {
	found, err := installerBootMount(mountInfo, point)
	if err != nil || !found {
		return err
	}
	if err := unmount(point, 0); err != nil {
		return fmt.Errorf("previous installer BOOT mount: %w", err)
	}
	return nil
}

// ExecWithPrivateBootMounts retires legacy mounts in the original namespace.
// The new namespace drops all of the installer's mounts at process exit, even
// after SIGKILL. Android and the updater never inherit them.
func (c *Config) ExecWithPrivateBootMounts(args []string) error {
	raw, err := os.ReadFile(c.Mountinfo)
	if err != nil {
		return err
	}
	found, err := installerBootMount(string(raw), c.BootMnt)
	if err != nil {
		return err
	}
	if found {
		err = withBootLock(c.BootLock, 30*time.Second, func() error {
			current, err := os.ReadFile(c.Mountinfo)
			if err != nil {
				return err
			}
			return cleanInstallerBootMount(string(current), c.BootMnt, syscall.Unmount)
		})
		if err != nil {
			return err
		}
	}
	binary, err := os.Executable()
	if err != nil {
		return err
	}
	return execPrivateInstaller(binary, args, os.Environ())
}
