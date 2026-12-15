package main

import (
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"syscall"
)

const mcpeVersions = "/roms/ports/mcpe_launcher/versions"
const mcpeSourceTag = "andr36oid-mcpe"

func mcpeGuest(c contentConfig) contentConfig {
	c.Content = "/run/andr36oid-content"
	c.Card = "/run/andr36oid-shared-roms"
	return c
}
func mcpePatch(c contentConfig) error {
	base := filepath.Join(c.Content, "ports-view")
	launcher := filepath.Join(base, "McpeLauncher.sh")
	if _, e := os.Stat(launcher); os.IsNotExist(e) {
		return nil
	}
	failure := filepath.Join(c.Content, "mcpe-adapter.error")
	bad := func() error {
		return contentAtomic(failure, []byte("This container's Minecraft launcher changed; its compatibility layer must be updated.\n"), 0644)
	}
	setup := filepath.Join(base, "mcpe_launcher/SetupMcpe.sh")
	b, e := os.ReadFile(setup)
	if e != nil {
		return bad()
	}
	text := string(b)
	if !strings.Contains(text, "# andr36oid-mcpe-setup-v1") {
		old := `VERDIR="$GAMEDIR/versions/$MCVER"`
		after := `rm -f "$VERDIR/.unzip_err"`
		if strings.Count(text, old) != 1 || strings.Count(text, after) != 1 {
			return bad()
		}
		text = strings.Replace(text, old, "# andr36oid-mcpe-setup-v1\n/run/andr36oid-content-helper content-mcpe-reset /run/andr36oid-content \"$MCVER\" || exit 1\nVERDIR=\"/roms/.andr36oid-shared/ports/mcpe_launcher/versions/$MCVER\"", 1)
		text = strings.Replace(text, after, after+"\n/run/andr36oid-content-helper content-mcpe-mount /run/andr36oid-content || exit 1\nVERDIR=\"$GAMEDIR/versions/$MCVER\"", 1)
		if e = contentAtomic(setup, []byte(text), 0755); e != nil {
			return e
		}
	}
	menu := filepath.Join(base, "mcpe_launcher/menu/main.lua")
	b, e = os.ReadFile(menu)
	if e != nil {
		return bad()
	}
	text = string(b)
	if !strings.Contains(text, "-- andr36oid-mcpe-delete-v1") {
		old := `os.execute("rm -rf '"..VERDIR.."/"..cur.."'")`
		if strings.Count(text, old) != 1 {
			return bad()
		}
		replacement := `-- andr36oid-mcpe-delete-v1
        local encoded = cur:gsub('.', function(ch) return string.format('%02x', string.byte(ch)) end)
        os.execute("/run/andr36oid-content-helper content-mcpe-delete /run/andr36oid-content "..encoded)`
		text = strings.Replace(text, old, replacement, 1)
		if e = contentAtomic(menu, []byte(text), 0644); e != nil {
			return e
		}
	}
	b, e = os.ReadFile(launcher)
	if e != nil {
		return e
	}
	text = string(b)
	if !strings.Contains(text, "# andr36oid-mcpe-launch-v1") {
		at := strings.IndexByte(text, '\n')
		if at < 0 {
			return bad()
		}
		text = text[:at+1] + "# andr36oid-mcpe-launch-v1\n/run/andr36oid-content-helper content-mcpe-mount /run/andr36oid-content || exit 1\n" + text[at+1:]
		if e = contentAtomic(launcher, []byte(text), 0755); e != nil {
			return e
		}
	}
	if e = os.Remove(failure); e != nil && !os.IsNotExist(e) {
		return e
	}
	return nil
}
func mcpeUnescape(s string) string {
	return strings.NewReplacer(`\040`, " ", `\011`, "\t", `\012`, "\n", `\134`, "\\").Replace(s)
}

type mcpeMount struct{ path, kind, source string }

func mcpeMounts() ([]mcpeMount, error) {
	b, e := os.ReadFile("/proc/self/mountinfo")
	if e != nil {
		return nil, e
	}
	var out []mcpeMount
	for _, line := range strings.Split(string(b), "\n") {
		f := strings.Fields(line)
		for i := 6; i+3 < len(f); i++ {
			if f[i] == "-" {
				out = append(out, mcpeMount{mcpeUnescape(f[4]), f[i+1], mcpeUnescape(f[i+2])})
				break
			}
		}
	}
	return out, nil
}
func mcpeUnmount(c contentConfig) error {
	mounts, e := mcpeMounts()
	if e != nil {
		return e
	}
	var own []mcpeMount
	for _, m := range mounts {
		if m.source == mcpeSourceTag && m.kind == "overlay" && (strings.HasPrefix(m.path, mcpeVersions+"/") || strings.HasPrefix(m.path, filepath.Join(c.Content, "mcpe-overlays")+"/")) {
			own = append(own, m)
		}
	}
	sort.Slice(own, func(i, j int) bool {
		a := strings.HasPrefix(own[i].path, mcpeVersions+"/")
		b := strings.HasPrefix(own[j].path, mcpeVersions+"/")
		if a != b {
			return a
		}
		return len(own[i].path) > len(own[j].path)
	})
	for _, m := range own {
		if e = syscall.Unmount(m.path, 0); e != nil && e != syscall.EINVAL {
			return errors.New("Minecraft libraries are still in use; close the game before setup or removal")
		}
	}
	// Fail-closed empty views have no raw card reference and can be identified by inode.
	blocked := filepath.Join(c.Content, "mcpe-overlays/blocked")
	dirs, _ := os.ReadDir(mcpeVersions)
	for _, v := range dirs {
		if !v.IsDir() {
			continue
		}
		path := filepath.Join(mcpeVersions, v.Name(), "lib")
		var a, b syscall.Stat_t
		if syscall.Stat(blocked, &a) == nil && syscall.Stat(path, &b) == nil && a.Dev == b.Dev && a.Ino == b.Ino {
			if e = syscall.Unmount(path, 0); e != nil {
				return e
			}
		}
	}
	return nil
}
func mcpeCopyStubs(c contentConfig, lower, upper string) error {
	native := filepath.Join(c.Content, "ports-view/mcpe_launcher/mcpelauncher/lib")
	return filepath.WalkDir(lower, func(path string, d fs.DirEntry, e error) error {
		if e != nil {
			return e
		}
		if d.Type()&os.ModeSymlink != 0 {
			return errors.New("Minecraft library folders cannot contain links")
		}
		if d.IsDir() {
			return nil
		}
		base := d.Name()
		if base != "libc.so" && base != "libm.so" {
			return nil
		}
		rel, _ := filepath.Rel(lower, path)
		abi := ""
		for _, part := range strings.Split(rel, string(filepath.Separator)) {
			if part == "armeabi-v7a" || part == "arm64-v8a" {
				abi = part
				break
			}
		}
		if abi == "" {
			return nil
		}
		source := filepath.Join(native, abi, base)
		if _, e = os.Stat(source); e != nil {
			return fmt.Errorf("this container has no Minecraft compatibility library for %s", abi)
		}
		dest := filepath.Join(upper, rel)
		if contentHash(dest) == contentHash(source) {
			return nil
		}
		return contentCopy(source, dest)
	})
}
func mcpePrivateVersion(c contentConfig, version string) string {
	sum := sha256.Sum256([]byte(version))
	return filepath.Join(c.Content, "mcpe-overlays", hex.EncodeToString(sum[:]))
}
func mcpeReset(c contentConfig, version string) error {
	if !contentSafe(version) || strings.Contains(version, "/") {
		return errors.New("invalid Minecraft version folder")
	}
	if e := mcpeUnmount(c); e != nil {
		return e
	}
	base := mcpePrivateVersion(c, version)
	mounts, e := mcpeMounts()
	if e != nil {
		return e
	}
	for _, m := range mounts {
		if m.path == base || strings.HasPrefix(m.path, base+"/") {
			return errors.New("Minecraft libraries are still mounted")
		}
	}
	return os.RemoveAll(base)
}
func mcpeOverlay(c contentConfig, version string) error {
	if !contentSafe(version) || strings.Contains(version, "/") {
		return errors.New("invalid Minecraft version folder")
	}
	lower := filepath.Join(c.Card, "ports/mcpe_launcher/versions", version, "lib")
	target := filepath.Join(mcpeVersions, version, "lib")
	if st, e := os.Lstat(lower); os.IsNotExist(e) {
		return nil
	} else if e != nil {
		return e
	} else if !st.IsDir() || st.Mode()&os.ModeSymlink != 0 {
		return errors.New("invalid Minecraft library folder")
	}
	// A previous failed preparation hides foreign stubs behind an empty view.
	// Remove only our own empty view so a corrected private layer can be retried.
	var blocked, current syscall.Stat_t
	if syscall.Stat(filepath.Join(c.Content, "mcpe-overlays/blocked"), &blocked) == nil && syscall.Stat(target, &current) == nil && blocked.Dev == current.Dev && blocked.Ino == current.Ino {
		if e := syscall.Unmount(target, 0); e != nil {
			return e
		}
	}
	mounts, e := mcpeMounts()
	if e != nil {
		return e
	}
	for _, m := range mounts {
		if m.path == target {
			if m.kind == "overlay" && m.source == mcpeSourceTag {
				return nil
			}
			return errors.New("Minecraft library path is already mounted")
		}
	}
	base := mcpePrivateVersion(c, version)
	upper, work, merged := filepath.Join(base, "upper"), filepath.Join(base, "work"), filepath.Join(base, "merged")
	for _, dir := range []string{upper, work, merged} {
		if e = os.MkdirAll(dir, 0755); e != nil {
			return e
		}
	}
	if e = mcpeCopyStubs(c, lower, upper); e != nil {
		return e
	}
	// Seed the current private stubs even on the first setup, before any copy was
	// made by the native installer. Only ABIs present in this user's APK exist.
	for _, abi := range []string{"armeabi-v7a", "arm64-v8a"} {
		if _, e = os.Stat(filepath.Join(lower, abi)); e != nil {
			continue
		}
		for _, name := range []string{"libc.so", "libm.so"} {
			source := filepath.Join(c.Content, "ports-view/mcpe_launcher/mcpelauncher/lib", abi, name)
			if _, e = os.Stat(source); e == nil {
				dest := filepath.Join(upper, abi, name)
				if contentHash(dest) != contentHash(source) {
					if e = contentCopy(source, dest); e != nil {
						return e
					}
				}
			}
		}
	}
	var fds []int
	defer func() {
		for _, fd := range fds {
			syscall.Close(fd)
		}
	}()
	for _, dir := range []string{lower, upper, work} {
		fd, err := syscall.Open(dir, syscall.O_RDONLY|syscall.O_DIRECTORY|syscall.O_NOFOLLOW|syscall.O_CLOEXEC, 0)
		if err != nil {
			return err
		}
		fds = append(fds, fd)
	}
	options := fmt.Sprintf("lowerdir=/proc/self/fd/%d,upperdir=/proc/self/fd/%d,workdir=/proc/self/fd/%d", fds[0], fds[1], fds[2])
	if e = syscall.Mount(mcpeSourceTag, merged, "overlay", 0, options+",index=off,metacopy=off"); e != nil {
		if e = syscall.Mount(mcpeSourceTag, merged, "overlay", 0, options); e != nil {
			return fmt.Errorf("cannot prepare private Minecraft libraries: %w", e)
		}
	}
	if e = contentBind(merged, target); e != nil {
		syscall.Unmount(merged, 0)
		return e
	}
	return nil
}
func mcpeMountAll(c contentConfig) error {
	if b, e := os.ReadFile(filepath.Join(c.Content, "mcpe-adapter.error")); e == nil {
		return errors.New(strings.TrimSpace(string(b)))
	}
	if _, e := os.Stat("/roms/ports/McpeLauncher.sh"); os.IsNotExist(e) {
		return nil
	}
	versions, e := os.ReadDir(filepath.Join(c.Card, "ports/mcpe_launcher/versions"))
	if os.IsNotExist(e) {
		return nil
	}
	if e != nil {
		return e
	}
	for _, v := range versions {
		if v.IsDir() {
			if e = mcpeOverlay(c, v.Name()); e != nil {
				return e
			}
		}
	}
	return nil
}
func mcpeBlock(c contentConfig) error {
	blocked := filepath.Join(c.Content, "mcpe-overlays/blocked")
	if e := os.MkdirAll(blocked, 0755); e != nil {
		return e
	}
	versions, _ := os.ReadDir(filepath.Join(c.Card, "ports/mcpe_launcher/versions"))
	for _, v := range versions {
		if !v.IsDir() {
			continue
		}
		target := filepath.Join(mcpeVersions, v.Name(), "lib")
		if _, e := os.Stat(target); os.IsNotExist(e) {
			continue
		}
		mounts, e := mcpeMounts()
		if e != nil {
			return e
		}
		mounted := false
		for _, m := range mounts {
			if m.path == target {
				mounted = true
			}
		}
		if !mounted {
			if e = contentBind(blocked, target); e != nil {
				return e
			}
		}
	}
	return nil
}
func mcpeDelete(c contentConfig, encoded string) error {
	bytes, e := hex.DecodeString(encoded)
	if e != nil {
		return e
	}
	version := string(bytes)
	if !contentSafe(version) || strings.Contains(version, "/") {
		return errors.New("invalid Minecraft version")
	}
	if e = mcpeUnmount(c); e != nil {
		return e
	}
	target := filepath.Join(mcpeVersions, version)
	mounts, e := mcpeMounts()
	if e != nil {
		return e
	}
	for _, m := range mounts {
		if m.path == target || strings.HasPrefix(m.path, target+"/") {
			return errors.New("Minecraft version is still mounted")
		}
	}
	if e = mcpeReset(c, version); e != nil {
		return e
	}
	// This command is called only by the native menu's existing confirmed delete.
	if e = os.RemoveAll(filepath.Join(c.Card, "ports/mcpe_launcher/versions", version)); e != nil {
		return e
	}
	return mcpeMountAll(c)
}
