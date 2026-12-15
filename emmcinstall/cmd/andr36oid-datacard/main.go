// andr36oid-datacard: an eMMC install that keeps Android's data on an SD card waits
// here for that card before /data is mounted.
//
// init runs it synchronously at early-fs on an eMMC start. It checks both GPT
// copies before publishing /dev/block/by-name/a36data. Ordinary internal data
// needs a valid ordinary table and readable BOOT without a card record. Either protected copy requires the named
// SD card and a non-formattable fstab. A lost BOOT note is repaired followed by
// a restart; an unprotected legacy install first migrates through a native,
// CID-bound maintenance restart. No filesystem contents are used as a marker.
//
// While a required card is missing the native picture shows the 3-minute
// countdown. It turns off afterwards, without returning to an unmounted /data.
// Init also enforces an independent 245 s shutdown deadline for a stuck helper.
//
// With --recovery (init.recovery.common.rc) it only links the card: recovery has no
// boot animation, and without the card it gives up after the 3 minutes and leaves
// the console on, so recovery stays usable.
//
// The wait itself is waiter (wait.go), which the host tests run with a fake clock.
package main

import (
	"context"
	"errors"
	"fmt"
	"log"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
	"time"

	"andr36oid/emmcinstall/internal/datacard"
	"andr36oid/emmcinstall/internal/emmc"
)

const (
	link      = "/dev/block/by-name/a36data"
	waitProp  = "sys.andr36oid.datacard_wait"
	timeout   = 3 * time.Minute
	pollEvery = 500 * time.Millisecond
	// retryOff is between power-off attempts that didn't turn the console off
	retryOff = 10 * time.Second
	// initOff is how long init gets for sys.powerctl before the power-off is
	// done here directly
	initOff = 20 * time.Second
	// propTimeout bounds a setprop: init's property service must not keep the
	// power-off from happening
	propTimeout = 5 * time.Second
)

func main() {
	log.SetFlags(0)
	log.SetPrefix("andr36oid-datacard: ")
	if w, err := os.OpenFile("/dev/kmsg", os.O_WRONLY, 0); err == nil {
		log.SetOutput(w)
	}
	// A stale device link must never outlive a failed classification.
	if err := os.Remove(link); err != nil && !errors.Is(err, os.ErrNotExist) {
		log.Fatal(err)
	}
	cmdline, err := os.ReadFile("/proc/cmdline")
	if err != nil {
		log.Fatal(err)
	}
	if bootArg(string(cmdline), "androidboot.boot_devices") != "ff390000.dwmmc" {
		return
	}
	recovery := len(os.Args) > 1 && os.Args[1] == "--recovery"
	cfg := emmc.DefaultConfig()
	want := bootArg(string(cmdline), "androidboot.datacard")
	err = cfg.LocateNativeEmmc("/sys/block", "/dev/block")
	if !recovery && bootArg(string(cmdline), "androidboot.datacard_maintenance") == "1" {
		showDataNotice("protect")
	}
	var decision emmc.NativeDataStart
	if err == nil {
		decision, err = cfg.NativeDataGuard(want, recovery)
	}
	if err != nil {
		stopUnsafeData(cfg, err, recovery)
		return
	}

	if decision.Restart {
		showDataNotice(decision.Notice)
		time.Sleep(3 * time.Second)
		setprop("sys.powerctl", "reboot")
		time.Sleep(initOff)
		// Only this program's per-file/block flushes are needed. Never call
		// host-wide sync from helpers that also run in host tests.
		if err := syscall.Reboot(syscall.LINUX_REBOOT_CMD_RESTART); err != nil {
			log.Fatal(err)
		}
		os.Exit(1)
	}
	if decision.Internal != "" {
		if !dataFstabAllowed(bootArg(string(cmdline), "androidboot.fstab_suffix"), false) {
			stopUnsafeData(cfg, &emmc.DataProblem{Code: "layout", Cause: errors.New("internal data is not allowed by this start's fstab")}, recovery)
			return
		}
		if err := datacard.Link(decision.Internal, link); err != nil {
			log.Fatal(err)
		}
		return
	}
	want = decision.UUID
	if !recovery && !dataFstabAllowed(bootArg(string(cmdline), "androidboot.fstab_suffix"), true) {
		stopUnsafeData(cfg, &emmc.DataProblem{Code: "layout", Cause: errors.New("a data card requires the non-formattable card fstab")}, false)
		return
	}
	if recovery {
		// The boot note may have been lost. Recovery must use the card fstab,
		// never the ordinary eMMC fstab's formattable /data entry.
		raw, err := os.ReadFile("/system/etc/recovery.fstab.emmcsd")
		if err != nil {
			log.Fatal(err)
		}
		if err := os.WriteFile("/system/etc/recovery.fstab", raw, 0644); err != nil {
			log.Fatal(err)
		}
	}

	guid, err := datacard.GUIDBytes(want)
	pictureStarted := false
	w := &waiter{
		want:     want,
		guidErr:  err,
		recovery: len(os.Args) > 1 && os.Args[1] == "--recovery",
		timeout:  timeout,
		poll:     pollEvery,
		retry:    retryOff,
		now:      time.Now,
		sleep:    time.Sleep,
		find: func() (string, error) {
			return datacard.FindExcept("/sys/block", "/dev/block", guid, filepath.Base(cfg.EmmcDev))
		},
		link: func(dev string) error { return datacard.Link(dev, link) },
		setprop: func(name, value string) {
			if name == waitProp && value != "0" && !pictureStarted && !recovery {
				waitPicture()
				pictureStarted = true
			}
			setprop(name, value)
		},
		powerOff: powerOff,
		logf:     log.Printf,
	}
	if w.run() == poweredOff {
		os.Exit(1)
	}
}

func bootArg(cmdline, key string) string {
	value := ""
	for _, field := range strings.Fields(cmdline) {
		if strings.HasPrefix(field, key+"=") {
			value = strings.TrimPrefix(field, key+"=")
		}
	}
	return value
}

// setprop sets an init property, giving up after propTimeout.
func setprop(name, value string) {
	ctx, cancel := context.WithTimeout(context.Background(), propTimeout)
	defer cancel()
	if err := exec.CommandContext(ctx, "/system/bin/setprop", name, value).Run(); err != nil {
		log.Printf("setprop %s: %v", name, err)
	}
}

// powerOff asks init to shut down (init handles sys.powerctl right away, also
// while it waits for this exec); if the console is still on after initOff (init
// busy, or the property never got through), it turns off itself. Only /metadata
// and /cache are mounted at this point. It returns only when neither worked.
func powerOff() error {
	setprop("sys.powerctl", "shutdown")
	time.Sleep(initOff)
	syscall.Sync()
	err := syscall.Reboot(syscall.LINUX_REBOOT_CMD_POWER_OFF)
	if err == nil {
		// the kernel is turning off; don't let the caller take this for a failure
		time.Sleep(initOff)
		err = errors.New("reboot(POWER_OFF) returned")
	}
	return fmt.Errorf("sys.powerctl and reboot(POWER_OFF) both left the console on: %w", err)
}

// The healthy path never starts Android graphics. While init waits here, ctl
// commands can start the native picture without zygote or /data. Each property
// call is bounded and the independent service deadline remains in force.
func waitPicture() {
	for _, service := range []string{"servicemanager", "hwservicemanager", "gralloc-2-0", "vendor.hwcomposer-2-1", "hwcomposer-2-1", "surfaceflinger", "bootanim"} {
		setprop("ctl.start", service)
	}
}

func dataFstabAllowed(suffix string, card bool) bool {
	if card {
		return suffix == "emmcsd"
	}
	return suffix == "emmc" || suffix == "emmcguard"
}

// The return value is also host-tested with a failed BOOT write. Recovery
// never restarts itself. No unverified "reboot,recovery" request is used.
func dataStopTarget(recovery bool, arm func() error) string {
	if recovery {
		return "stay"
	}
	if arm() != nil {
		return "poweroff"
	}
	return "recovery"
}
func stopUnsafeData(cfg *emmc.Config, reason error, recovery bool) {
	log.Printf("cannot choose data safely: %v", reason)
	setprop("sys.andr36oid.datacard_error", emmc.DataProblemCode(reason))
	target := dataStopTarget(recovery, cfg.ArmDataRecovery)
	if target == "stay" {
		return
	}
	setprop("sys.andr36oid.datacard_action", target)
	waitPicture()
	time.Sleep(10 * time.Second)
	if target == "poweroff" {
		log.Printf("could not save a one-shot recovery request; start from the andr36oid SD card and open eMMC Installation")
		if err := powerOff(); err != nil {
			log.Print(err)
		}
		os.Exit(1)
	}
	// boot.ini consumes the fixed-size marker before selecting recovery.
	setprop("sys.powerctl", "reboot")
	time.Sleep(initOff)
	if err := syscall.Reboot(syscall.LINUX_REBOOT_CMD_RESTART); err != nil {
		log.Fatal(err)
	}
	os.Exit(1)
}

func showDataNotice(notice string) {
	setprop("sys.andr36oid.datacard_notice", notice)
	waitPicture()
}
