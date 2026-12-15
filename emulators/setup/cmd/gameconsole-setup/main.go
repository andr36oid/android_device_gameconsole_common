// gameconsole-setup is andr36oid's first-start and every-start setup (it was
// gameconsole-emu.sh). init starts it:
//
//	gameconsole-setup early     post-fs-data, before system_server: Daijishou's folder access
//	gameconsole-setup main      boot_completed: everything else
//	gameconsole-setup apps      the setup's app page was left with Next
//	gameconsole-setup players   Settings > Controllers changed who is player 1 in RetroArch
//	gameconsole-setup reconcile-ports  refresh just the Ports library after PortMaster
//	gameconsole-setup sync-library     merge ES/Daijishou library state after a subsystem
//	gameconsole-setup sync-retroarch   share core options and video settings after a subsystem
//	gameconsole-setup magisk    the boot animation is up: root as new as the Magisk app
//	gameconsole-setup available-cores  Yasaburo asked: list RetroArch's cores for its players
//
// All but early go through one worker (package worker): a start that finds another one
// working leaves its request and exits, and the worker runs it next. So no two of them
// ever work at the same time, whatever the card's speed.
package main

import (
	"context"
	"fmt"
	"os"
	"os/exec"
	"os/signal"
	"syscall"
	"time"

	"andr36oid/gcsetup/internal/magisk"
	"andr36oid/gcsetup/internal/setup"
	"andr36oid/gcsetup/internal/worker"
)

const (
	queueDir  = "/dev/gameconsole-setup"
	queueLock = "/dev/gameconsole-setup.lock"
)

func main() {
	if len(os.Args) != 2 {
		fmt.Fprintln(os.Stderr, "usage: gameconsole-setup early|main|apps|players|magisk|available-cores|reconcile-ports|reconcile-platforms|watch-platforms|sync-library|sync-retroarch|repair-retroarch|firstboot|achievements-enable|achievements-disable|achievements-status|achievements-fetch|achievements-sync")
		os.Exit(2)
	}
	s := setup.New()
	job := os.Args[1]
	switch job {
	case "achievements-serve", "achievements-status", "achievements-fetch", "achievements-sync":
		var err error
		switch job {
		case "achievements-serve":
			err = s.ServeAchievements()
		case "achievements-status":
			err = s.AchievementsStatus(os.Stdout)
		default:
			err = s.OnlineAchievements(context.Background(), job, os.Stdin, os.Stdout)
		}
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
		return
	case "watch-yasaburo-sync":
		ctx, cancel := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
		defer cancel()
		executable, err := os.Executable()
		if err != nil { s.Log("frontend watcher: %v", err); return }
		s.WatchYasaburoSync(ctx, func() {
			if err := exec.CommandContext(ctx, executable, "sync-yasaburo").Run(); err != nil && ctx.Err() == nil { s.Log("frontend sync request: %v", err) }
		})
		return
	case "watch-config":
		if err := s.NativeWatchConfig(os.Stdout); err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
		return
	case "watch-platforms":
		if nativeWatcherEnabled(s.Props.Get, os.Getenv("A36_PLATFORM_WATCH_LEGACY")) {
			const native = "/system/bin/gameconsole-platform-watch"
			if err := syscall.Exec(native, []string{native}, os.Environ()); err != nil {
				s.Log("native ROM watcher unavailable; using Go: %v", err)
			}
		}
		ctx, cancel := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
		defer cancel()
		executable, err := os.Executable()
		if err != nil {
			s.Log("ROM watcher: %v", err)
			return
		}
		s.WatchPlatforms(ctx, func() {
			// A separate client joins the same flock-backed worker as boot/setup
			// and subsystem jobs; the watcher never writes the live databases.
			if err := exec.CommandContext(ctx, executable, "reconcile-platforms").Run(); err != nil && ctx.Err() == nil {
				s.Log("requesting ROM rescan failed: %v", err)
			}
		})
		return
	case "early":
		s.Early()
		return
	case "magisk":
		// the boot animation also runs while the console shuts down: only while it starts
		if s.Props.Get("sys.boot_completed") == "1" || s.Props.Get("sys.powerctl") != "" {
			return
		}
		done, err := magisk.New(s.Log, s.Props.Set).Check()
		if err != nil {
			s.Log("magisk: rebuild failed, root stays as it was: %v", err)
		}
		if done {
			// the new root only starts with a new start
			s.Props.Set("sys.powerctl", "reboot,magisk")
		}
		return
	case "main", "apps", "reconcile-ports", "reconcile-platforms", "sync-library", "sync-retroarch", "repair-retroarch", "reset-player", "firstboot", "sync-yasaburo", "restore-yasaburo-sync", "available-cores", "achievements-enable", "achievements-disable":
	case "players":
		if s.Props.Get("sys.boot_completed") != "1" {
			return
		}
		// RetroArch writes its old values back when it quits: wait for that outside the
		// worker, so nothing else waits on it
		for s.RetroArchRunning() {
			time.Sleep(5 * time.Second)
		}
	default:
		fmt.Fprintln(os.Stderr, "unknown job", job)
		os.Exit(2)
	}
	q := worker.New(queueDir, queueLock)
	if _, err := q.Serve(job, func(q *worker.Queue) { Work(s, q) }); err != nil {
		s.Log("setup worker: %v", err)
		os.Exit(1)
	}
}

func nativeWatcherEnabled(get func(string) string, legacy string) bool {
	return legacy != "1" && get("persist.andr36oid.ram.native_platform_watch") != "0"
}

// Work runs every requested job, the main one first, until none is left. Between long
// steps (and while waiting for EASYROMS) it takes the requests that came in meanwhile, so
// the app page's installs don't wait for the cores or the cheats.
func Work(s *setup.Setup, q *worker.Queue) {
	s.Prepare()
	pmUp := false
	ready := func() bool {
		if !pmUp {
			pmUp = s.WaitPackageManager()
		}
		return pmUp
	}
	inline := false
	s.Poll = func() {
		if inline {
			return
		}
		inline = true
		defer func() { inline = false }()
		sidePoll(q, ready, func(job string) { run(s, job) })
	}
	drain(q, ready, func() {
		s.Main()
		if s.EasyromsLate() {
			s.RunEasyromsLate()
		}
	}, func(job string) { run(s, job) })
	s.Poll = nil
}

// sidePoll runs the quick app-page jobs (installs, player 1) that came in between the
// main job's long steps. It takes a request only once the package manager is up, so a
// request made during a still-degraded boot stays pending for a later retry instead of
// being taken and dropped.
func sidePoll(q *worker.Queue, ready func() bool, runJob func(job string)) {
	for _, job := range []string{"apps", "players"} {
		if !q.Has(job) {
			continue
		}
		if !ready() {
			return
		}
		q.Take(job)
		runJob(job)
	}
}

// drain runs every requested job, the main one first, until none is left. It takes a
// request only once ready() reports the package manager is up; if it never comes up,
// drain returns with the requests still pending so the work is retried (by the worker's
// own re-lock, or a later start) rather than taken and silently lost.
func drain(q *worker.Queue, ready func() bool, runMain func(), runJob func(job string)) {
	for {
		pending := q.Pending()
		if len(pending) == 0 {
			return
		}
		if !ready() {
			return
		}
		if q.Has("main") {
			q.Take("main")
			runMain()
			continue
		}
		for _, job := range pending {
			q.Take(job)
			runJob(job)
		}
	}
}

func run(s *setup.Setup, job string) {
	switch job {
	case "achievements-enable", "achievements-disable":
		if err := s.ConfigureAchievements(job == "achievements-enable"); err != nil {
			fmt.Fprintln(os.Stderr, err)
			s.Log("offline achievements: %v", err)
		}
	case "available-cores":
		s.AvailableJob()
	case "sync-yasaburo":
		s.SyncYasaburo()
	case "restore-yasaburo-sync":
		s.RestoreYasaburoSync()
	case "firstboot":
		s.FirstBootRecord()
	case "apps":
		s.AppsJob()
	case "players":
		s.Players()
	case "reconcile-ports":
		s.ReconcilePorts()
	case "reconcile-platforms":
		s.ReconcilePlatforms()
	case "sync-library":
		s.ReconcilePlatforms()
		s.SyncLibrary()
	case "sync-retroarch":
		s.SyncRetroArch()
	case "repair-retroarch":
		s.RepairRetroArchJob()
	case "reset-player":
		s.ResetPlayerJob()
	}
}
