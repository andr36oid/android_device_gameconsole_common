package main

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"
)

const catalogCacheFormat = 2

const catalogPrefix = "sys.andr36oid.subsystem."

var catalogFields = []string{"ready", "image", "format", "resolved", "active", "resolve_state", "resolve_selection", "resolve_prefer"}
var catalogContextKeys = []string{"ro.build.version.incremental", "ro.boot.boot_devices", "persist.sys.andr36oid.subsystem.selected", "persist.sys.andr36oid.subsystem.prefer_erofs", "sys.andr36oid.easyroms.ready", "sys.andr36oid.easyroms.id", "sys.andr36oid.easyroms.device"}

type catalogSnapshot struct {
	Format int               `json:"format"`
	Input  string            `json:"input"`
	Values map[string]string `json:"values"`
}
type catalogCache struct {
	root, state, control string
	get                  func([]string) (map[string]string, error)
	set                  func([][2]string) error
	bootStamp            func(map[string]string) (string, error)
}
type catalogStat struct {
	Path   string `json:"path"`
	Size   int64  `json:"size"`
	Time   int64  `json:"mtime_ns"`
	Change int64  `json:"ctime_ns"`
	Inode  uint64 `json:"inode"`
	Mode   uint32 `json:"mode"`
	Gone   bool   `json:"missing,omitempty"`
	Link   string `json:"link,omitempty"`
}

func (c catalogCache) path(p string) string {
	if c.root == "" {
		return p
	}
	return filepath.Join(c.root, p)
}
func readProperties(keys []string) (map[string]string, error) {
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, "/system/bin/andr36oid-guest", "--properties", "get")
	cmd.Stdin = strings.NewReader(strings.Join(keys, "\n") + "\n")
	b, e := cmd.Output()
	if e != nil {
		return nil, e
	}
	out := map[string]string{}
	for _, line := range strings.Split(strings.TrimSuffix(string(b), "\n"), "\n") {
		parts := strings.SplitN(line, "\t", 2)
		if len(parts) != 2 {
			return nil, errors.New("catalog property reply")
		}
		out[parts[0]] = parts[1]
	}
	if len(out) != len(keys) {
		return nil, errors.New("catalog property count")
	}
	return out, nil
}
func catalogPublish(rows [][2]string) error {
	var b strings.Builder
	for _, row := range rows {
		if len(row[1]) > 91 || strings.ContainsAny(row[1], "\t\r\n") {
			return errors.New("catalog property value")
		}
		fmt.Fprintf(&b, "%s\t%s\n", row[0], row[1])
	}
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, "/system/bin/andr36oid-guest", "--properties", "set")
	cmd.Stdin = strings.NewReader(b.String())
	return cmd.Run()
}
func catalogSmall(path string, limit int64) ([]byte, error) {
	f, e := os.OpenFile(path, os.O_RDONLY|syscall.O_NOFOLLOW, 0)
	if e != nil {
		return nil, e
	}
	defer f.Close()
	s, e := f.Stat()
	if e != nil || !s.Mode().IsRegular() || s.Size() > limit {
		return nil, errors.New("catalog record size or type")
	}
	b, e := io.ReadAll(io.LimitReader(f, limit+1))
	if int64(len(b)) > limit {
		return nil, errors.New("catalog record grew")
	}
	return b, e
}
func catalogBootFiles(dir string) (string, error) {
	h := sha256.New()
	for _, name := range []string{"andr36oid-darkosen.json", "andr36oid-layout.txt"} {
		b, e := catalogSmall(filepath.Join(dir, name), 1<<20)
		if os.IsNotExist(e) {
			b = []byte("absent")
		} else if e != nil {
			return "", e
		}
		fmt.Fprintf(h, "%s:%d:", name, len(b))
		h.Write(b)
	}
	return hex.EncodeToString(h.Sum(nil)), nil
}
func (c catalogCache) preparedStamp(p map[string]string) (string, error) {
	controller := p["ro.boot.boot_devices"]
	if controller != "ff370000.dwmmc" && controller != "ff390000.dwmmc" {
		return "", errors.New("catalog boot controller")
	}
	base := c.path("/dev/block/platform/" + controller + "/by-name")
	system, e := filepath.EvalSymlinks(filepath.Join(base, "system"))
	if e != nil {
		return "", e
	}
	name := filepath.Base(system)
	if !strings.HasPrefix(name, "mmcblk") || !strings.HasSuffix(name, "p2") {
		return "", errors.New("catalog system geometry")
	}
	disk := strings.TrimSuffix(system, "p2")
	if _, e = os.Stat(disk + "p14"); os.IsNotExist(e) {
		return "no-partition", nil
	} else if e != nil {
		return "", e
	}
	boot, e := filepath.EvalSymlinks(filepath.Join(base, "BOOT"))
	if e != nil || boot != disk+"p1" {
		return "", errors.New("catalog BOOT geometry")
	}
	// Same non-waiting ownership protocol as the shell helpers. A busy BOOT
	// falls back to the full scanner; it never waits for another user's mount.
	lock := c.path("/dev/andr36oid-boot.lock")
	if e = os.Mkdir(lock, 0700); e != nil {
		return "", e
	}
	defer os.RemoveAll(lock)
	if e = os.WriteFile(filepath.Join(lock, "pid"), []byte(strconv.Itoa(os.Getpid())), 0600); e != nil {
		return "", e
	}
	mounts, e := os.ReadFile(c.path("/proc/mounts"))
	if e != nil {
		return "", e
	}
	for _, line := range strings.Split(string(mounts), "\n") {
		f := strings.Fields(line)
		if len(f) > 1 && (f[0] == boot || strings.HasSuffix(f[1], "-boot") && strings.HasPrefix(f[1], "/mnt/andr36oid-")) {
			return "", errors.New("catalog BOOT already mounted")
		}
	}
	point := c.path("/mnt/andr36oid-catalog-boot")
	if e = os.MkdirAll(point, 0755); e != nil {
		return "", e
	}
	if e = syscall.Mount(boot, point, "vfat", syscall.MS_RDONLY|syscall.MS_NODEV|syscall.MS_NOSUID|syscall.MS_NOEXEC|syscall.MS_NOATIME, ""); e != nil {
		return "", e
	}
	stamp, e := catalogBootFiles(point)
	if u := syscall.Unmount(point, 0); u != nil {
		syscall.Unmount(point, syscall.MNT_DETACH)
		return "", u
	}
	return stamp, e
}
func (c catalogCache) fingerprint(p map[string]string) (string, error) {
	var items []catalogStat
	var track func(string, int) error
	track = func(path string, depth int) error {
		if len(items) > 8192 {
			return errors.New("catalog metadata count")
		}
		s, e := os.Lstat(c.path(path))
		if os.IsNotExist(e) {
			items = append(items, catalogStat{Path: path, Gone: true})
			return nil
		}
		if e != nil {
			return e
		}
		item := catalogStat{Path: path, Size: s.Size(), Time: s.ModTime().UnixNano(), Mode: uint32(s.Mode())}
		if stat, ok := s.Sys().(*syscall.Stat_t); ok {
			item.Change = stat.Ctim.Sec*1e9 + stat.Ctim.Nsec
			item.Inode = stat.Ino
		}
		if s.Mode()&os.ModeSymlink != 0 {
			item.Link, e = os.Readlink(c.path(path))
			if e != nil {
				return e
			}
			items = append(items, item)
			target, e := os.Stat(c.path(path))
			if os.IsNotExist(e) {
				items = append(items, catalogStat{Path: path + ":target", Gone: true})
				return nil
			}
			if e != nil || !target.Mode().IsRegular() {
				return errors.New("catalog link target")
			}
			linked := catalogStat{Path: path + ":target", Size: target.Size(), Time: target.ModTime().UnixNano(), Mode: uint32(target.Mode())}
			if stat, ok := target.Sys().(*syscall.Stat_t); ok {
				linked.Change = stat.Ctim.Sec*1e9 + stat.Ctim.Nsec
				linked.Inode = stat.Ino
			}
			items = append(items, linked)
			return nil
		}
		if s.IsDir() {
			item.Size = 0
			item.Time = 0
			item.Change = 0
		}
		items = append(items, item)
		if s.IsDir() && depth > 0 {
			entries, e := os.ReadDir(c.path(path))
			if e != nil {
				return e
			}
			for _, entry := range entries {
				if e = track(filepath.Join(path, entry.Name()), depth-1); e != nil {
					return e
				}
			}
		}
		return nil
	}
	mounts, e := os.ReadFile(c.path("/proc/mounts"))
	if e != nil {
		return "", e
	}
	if len(mounts) > 1<<20 {
		return "", errors.New("catalog mount table size")
	}
	for _, line := range strings.Split(string(mounts), "\n") {
		fields := strings.Fields(line)
		if len(fields) >= 4 && strings.HasPrefix(fields[1], "/mnt/media_rw/") {
			items = append(items, catalogStat{Path: "mount:" + line})
		}
	}
	for _, key := range catalogContextKeys {
		items = append(items, catalogStat{Path: "property:" + key + "=" + p[key]})
	}
	for _, path := range []string{c.state + "/containers.tsv", c.state + "/images.tsv", c.state + "/release.txt"} {
		if e := track(path, 0); e != nil {
			return "", e
		}
	}
	for _, spec := range []struct {
		p     string
		depth int
	}{{c.control + "/containers", 1}, {c.control + "/ready", 1}, {c.control + "/versions", 1}, {c.control + "/unusable", 1}, {c.control + "/removals", 2}} {
		if e := track(spec.p, spec.depth); e != nil {
			return "", e
		}
	}
	// A system may live in a folder of its own beside subsystem/darkosen.
	parents := []string{"/data/media/0/subsystem"}
	dirs := []string{"/data/media/0/subsystem/darkosen", "/data/subsystem/darkosen"}
	volumes, e := os.ReadDir(c.path("/mnt/media_rw"))
	if e != nil && !os.IsNotExist(e) {
		return "", e
	}
	for _, v := range volumes {
		parents = append(parents, "/mnt/media_rw/"+v.Name()+"/subsystem")
		dirs = append(dirs, "/mnt/media_rw/"+v.Name()+"/subsystem/darkosen")
	}
	for _, parent := range parents {
		folders, e := os.ReadDir(c.path(parent))
		if e != nil && !os.IsNotExist(e) {
			return "", e
		}
		for _, folder := range folders {
			if folder.IsDir() && !strings.EqualFold(folder.Name(), "darkosen") {
				dirs = append(dirs, parent+"/"+folder.Name())
			}
		}
	}
	for _, dir := range dirs {
		if e = track(dir, 1); e != nil {
			return "", e
		}
	}
	background := c.path("/data/misc/andr36oid-containers/containers")
	entries, e := os.ReadDir(background)
	if e != nil && !os.IsNotExist(e) {
		return "", e
	}
	for _, entry := range entries {
		if !entry.IsDir() {
			continue
		}
		for _, name := range []string{"descriptor", "run/state"} {
			if e = track("/data/misc/andr36oid-containers/containers/"+entry.Name()+"/"+name, 0); e != nil {
				return "", e
			}
		}
	}
	// Inspect only the tiny catalog and known private-content metadata; never
	// open an image, extracted root, overlay tree or the shared games folders.
	rows, e := catalogSmall(c.path(c.state+"/containers.tsv"), 1<<20)
	if e != nil {
		return "", e
	}
	for _, line := range strings.Split(string(rows), "\n") {
		f := strings.Split(line, "\t")
		if len(f) < 19 {
			continue
		}
		if !descriptorID.MatchString(f[0]) || !descriptorID.MatchString(f[18]) {
			return "", errors.New("catalog identity")
		}
		content := c.state + "/images/" + f[0] + "/" + f[18] + "/native1/content"
		for _, name := range []string{"size.bytes", "generation", "manifest.tsv", "roms/tools/PortMaster.sh", "roms/tools/PortMaster/PortMaster.sh"} {
			if e = track(content+"/"+name, 0); e != nil {
				return "", e
			}
		}
	}
	boot := c.bootStamp
	if boot == nil {
		boot = c.preparedStamp
	}
	stamp, e := boot(p)
	if e != nil {
		return "", e
	}
	items = append(items, catalogStat{Path: "BOOT-record:" + stamp})
	b, e := json.Marshal(items)
	if e != nil {
		return "", e
	}
	h := sha256.Sum256(b)
	return hex.EncodeToString(h[:]), nil
}
func (c catalogCache) run(save bool) error {
	keys := append([]string{}, catalogContextKeys...)
	for _, field := range append(append([]string{}, catalogFields...), "resolve_seq", "resolve_guard", "operation", "session", "request", "dirty", "direct_exec_failed", "opt_error", "opt_state") {
		keys = append(keys, catalogPrefix+field)
	}
	keys = append(keys, "sys.boot_completed", "sys.andr36oid.framework.allowed", "persist.andr36oid.subsystem.dirty")
	p, e := c.get(keys)
	if e != nil {
		return e
	}
	if p[catalogPrefix+"dirty"] == "1" || p["persist.andr36oid.subsystem.dirty"] == "1" {
		return errors.New("catalog requires recovery")
	}
	var locks []*os.File
	release := func() {
		for _, f := range locks {
			f.Close()
		}
		locks = nil
	}
	defer release()
	if !save {
		if p["sys.boot_completed"] != "1" || p["sys.andr36oid.framework.allowed"] != "1" || p[catalogPrefix+"operation"] != "" || p[catalogPrefix+"session"] == "running" {
			return errors.New("catalog refresh busy")
		}
		if request := p[catalogPrefix+"request"]; request != "" && request != "scan" {
			return errors.New("catalog request busy")
		}
		if _, e = os.Stat(c.path("/dev/.andr36oid-subsystem-boot")); e != nil {
			return errors.New("catalog boot decision pending")
		}
		if p[catalogPrefix+"direct_exec_failed"] == "1" {
			if _, e = os.Stat(c.path("/dev/.andr36oid-subsystem-boot/exec-failure-recorded")); e != nil {
				return errors.New("catalog boot failure record pending")
			}
		}
		if _, e = os.Stat(c.path(c.state + "/session.lock")); !os.IsNotExist(e) {
			return errors.New("catalog session journal")
		}
		for _, name := range []string{"owned", "storage", "virtual"} {
			if _, e = os.Lstat(c.path("/data/misc/andr36oid-usb-drive/" + name)); !os.IsNotExist(e) {
				return errors.New("catalog storage needs recovery")
			}
		}
		if p[catalogPrefix+"opt_error"] == "io_error" {
			return errors.New("catalog optimize cleanup pending")
		}
		switch p[catalogPrefix+"opt_state"] {
		case "preparing", "converting", "verifying", "committing":
			return errors.New("catalog optimize reconciliation pending")
		}
		pending, e := os.ReadDir(c.path(c.control + "/removals"))
		if e != nil && !os.IsNotExist(e) {
			return e
		}
		if len(pending) > 0 {
			return errors.New("catalog removal cleanup pending")
		}
		for _, path := range []string{"/data/misc/andr36oid-storage.lock", c.control + "/operation.lock", c.control + "/resolve.lock"} {
			f, e := os.OpenFile(c.path(path), os.O_CREATE|os.O_RDWR|syscall.O_NOFOLLOW, 0600)
			if e != nil {
				return e
			}
			locks = append(locks, f)
			if e = syscall.Flock(int(f.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); e != nil {
				return e
			}
		}
	}
	// Save runs under its broker's operation lock; check owns these locks.
	// No other cache writer can be live here, including after SIGKILL.
	if e := c.cleanTemps(); e != nil {
		return e
	}
	input, e := c.fingerprint(p)
	if e != nil {
		return e
	}
	file := c.path(c.control + "/catalog-cache.json")
	if save {
		seq := p[catalogPrefix+"resolve_seq"]
		n, parseError := strconv.ParseUint(seq, 10, 31)
		if parseError != nil || n == 0 || seq != p[catalogPrefix+"resolve_guard"] {
			return errors.New("catalog publication incomplete")
		}
		snapshot := catalogSnapshot{Format: catalogCacheFormat, Input: input, Values: map[string]string{}}
		for _, field := range catalogFields {
			snapshot.Values[field] = p[catalogPrefix+field]
		}
		b, e := json.Marshal(snapshot)
		if e != nil {
			return e
		}
		tmp, e := os.CreateTemp(filepath.Dir(file), ".catalog-cache-")
		if e != nil {
			return e
		}
		defer os.Remove(tmp.Name())
		if _, e = tmp.Write(b); e == nil {
			e = tmp.Sync()
		}
		if closeErr := tmp.Close(); e == nil {
			e = closeErr
		}
		if e != nil {
			return e
		}
		return os.Rename(tmp.Name(), file)
	}
	b, e := catalogSmall(file, 1<<20)
	if e != nil {
		return e
	}
	var snapshot catalogSnapshot
	if e = json.Unmarshal(b, &snapshot); e != nil {
		return e
	}
	if snapshot.Format != catalogCacheFormat || snapshot.Input != input || len(snapshot.Values) != len(catalogFields) {
		return errors.New("catalog inputs changed")
	}
	if e = catalogValidate(snapshot.Values); e != nil {
		return e
	}
	seq, e := strconv.ParseUint(p[catalogPrefix+"resolve_seq"], 10, 31)
	if e != nil {
		seq = 0
	}
	if seq >= 2147483646 {
		seq = 0
	}
	previous := strconv.FormatUint(seq, 10)
	next := strconv.FormatUint(seq+1, 10)
	rows := [][2]string{{catalogPrefix + "resolve_guard", previous + ":writing"}}
	for _, field := range catalogFields {
		value, ok := snapshot.Values[field]
		if !ok || strings.ContainsAny(value, "\t\r\n") {
			return errors.New("catalog cached value")
		}
		rows = append(rows, [2]string{catalogPrefix + field, value})
	}
	if p[catalogPrefix+"request"] == "scan" {
		rows = append(rows, [2]string{catalogPrefix + "request", ""})
	}
	rows = append(rows, [2]string{catalogPrefix + "resolve_seq", next}, [2]string{catalogPrefix + "resolve_guard", next})
	// Clearing scan lets the UI start immediately. Release storage ownership
	// before publishing that readiness, including cold-publication cache hits.
	release()
	return c.set(rows)
}
func (c catalogCache) cleanTemps() error {
	entries, e := os.ReadDir(c.path(c.control))
	if os.IsNotExist(e) {
		return nil
	}
	if e != nil {
		return e
	}
	for _, entry := range entries {
		if !strings.HasPrefix(entry.Name(), ".catalog-cache-") {
			continue
		}
		info, e := entry.Info()
		if e != nil {
			return e
		}
		stat, ok := info.Sys().(*syscall.Stat_t)
		if !ok || !info.Mode().IsRegular() || stat.Uid != uint32(os.Geteuid()) {
			continue
		}
		if e = os.Remove(c.path(filepath.Join(c.control, entry.Name()))); e != nil {
			return e
		}
	}
	return nil
}

func catalogValidate(values map[string]string) error {
	if values["image"] == "1" {
		switch values["format"] {
		case "btrfs", "ext4", "erofs":
		default:
			return errors.New("catalog root format")
		}
	}
	for _, key := range []string{"ready", "image"} {
		if values[key] != "0" && values[key] != "1" {
			return errors.New("catalog availability")
		}
	}
	switch values["resolve_state"] {
	case "ready_plain", "ready_erofs", "fallback_plain":
		if values["image"] != "1" || !descriptorID.MatchString(values["resolved"]) {
			return errors.New("catalog resolved root")
		}
	case "no_image", "selected_missing", "invalid_image":
		if values["image"] != "0" {
			return errors.New("catalog unavailable root")
		}
	default:
		return errors.New("catalog resolver state")
	}
	return nil
}
func catalogCacheCommand(args []string) error {
	if len(args) != 1 || (args[0] != "check" && args[0] != "save") {
		return errors.New("catalog-cache check|save")
	}
	state := os.Getenv("A36_STATE")
	if state == "" {
		state = "/data/local/tmp/portmaster"
	}
	control := os.Getenv("A36_CONTROL")
	if control == "" {
		control = "/data/misc/andr36oid-subsystem"
	}
	c := catalogCache{state: state, control: control, get: readProperties, set: catalogPublish}
	return c.run(args[0] == "save")
}
