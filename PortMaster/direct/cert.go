package main

import (
	"bytes"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"os"
	"path/filepath"
	"strings"
)

const certPath = "/metadata/andr36oid/direct-ready"

func dataBlock() (string, error) {
	return dataBlockWithProps(prop)
}

func dataBlockWithProps(get func(string) string) (string, error) {
	suffix := get("ro.boot.fstab_suffix")
	var p string
	switch suffix {
	case "emmcsd", "emmcguard", "emmc":
		p = "/dev/block/by-name/a36data"
	case "", "rk30board":
		controller := get("ro.boot.boot_devices")
		if controller == "" {
			controller = "ff370000.dwmmc"
		}
		if controller != "ff370000.dwmmc" && controller != "ff390000.dwmmc" {
			return "", errors.New("data_controller")
		}
		p = "/dev/block/platform/" + controller + "/by-name/userdata"
	default:
		return "", errors.New("data_layout")
	}
	p, e := filepath.EvalSymlinks(p)
	if e != nil {
		return "", e
	}
	base := filepath.Base(p)
	if !strings.HasPrefix(p, "/dev/block/") || !strings.HasPrefix(base, "mmcblk") || strings.ContainsAny(base, "/\r\n") {
		return "", errors.New("data_block")
	}
	return p, nil
}
func filesystemUUID(path string) (string, error) {
	f, e := os.Open(path)
	if e != nil {
		return "", e
	}
	defer f.Close()
	b := make([]byte, 512)
	if _, e = f.ReadAt(b, 1024); e != nil {
		return "", e
	}
	var uuid []byte
	if binary.LittleEndian.Uint32(b[:4]) == 0xf2f52010 {
		uuid = b[108:124]
	} else if binary.LittleEndian.Uint16(b[56:58]) == 0xef53 {
		uuid = b[104:120]
	} else {
		return "", errors.New("data_filesystem")
	}
	if bytes.Equal(uuid, make([]byte, 16)) {
		return "", errors.New("data_uuid")
	}
	return hex.EncodeToString(uuid), nil
}
func certContent(get func(string) string) (string, error) {
	block, e := dataBlockWithProps(get)
	if e != nil {
		return "", e
	}
	uuid, e := filesystemUUID(block)
	if e != nil {
		return "", e
	}
	build := get("ro.andr36oid.version") + "|" + get("ro.build.version.incremental")
	if len(build) < 3 || len(build) > 256 || strings.ContainsAny(build, "\r\n") {
		return "", errors.New("data_build")
	}
	return "format=1\nuuid=" + uuid + "\nbuild=" + build + "\n", nil
}
func certified() error {
	s, e := os.Lstat(certPath)
	if e != nil {
		return e
	}
	if !s.Mode().IsRegular() || s.Size() > 1024 {
		return errors.New("setup_certificate")
	}
	get := prop
	keys := []string{"ro.boot.fstab_suffix", "ro.boot.boot_devices", "ro.andr36oid.version", "ro.build.version.incremental"}
	if values, err := readProperties(keys); err == nil {
		get = func(key string) string { return strings.TrimSpace(values[key]) }
	}
	want, e := certContent(get)
	if e != nil {
		return e
	}
	data, e := os.ReadFile(certPath)
	if e != nil {
		return e
	}
	if string(data) != want {
		return errors.New("setup_certificate_stale")
	}
	return nil
}
func certify() error {
	defer func() { _ = rememberNetwork() }()
	// Only the existing setup worker can establish this current-boot milestone.
	if prop("sys.andr36oid.firstboot.done") != "1" {
		return errors.New("setup_not_confirmed")
	}
	if e := policy("/"); e != nil {
		return e
	}
	data, e := certContent(prop)
	if e != nil {
		return e
	}
	dir := filepath.Dir(certPath)
	if e = os.MkdirAll(dir, 0700); e != nil {
		return e
	}
	f, e := os.CreateTemp(dir, ".direct-ready.")
	if e != nil {
		return e
	}
	name := f.Name()
	defer os.Remove(name)
	if _, e = f.WriteString(data); e == nil {
		e = f.Sync()
	}
	if closeErr := f.Close(); e == nil {
		e = closeErr
	}
	if e != nil {
		return e
	}
	if e = os.Rename(name, certPath); e != nil {
		return e
	}
	d, e := os.Open(dir)
	if e != nil {
		return e
	}
	defer d.Close()
	return d.Sync()
}
