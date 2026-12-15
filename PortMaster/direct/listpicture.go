package main

import (
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"image"
	_ "image/jpeg"
	_ "image/png"
	"io"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"unicode/utf8"
)

const listCardMount = "/run/andr36oid-shared-roms"

func pictureFields(m *listMark) []*listValue[string] {
	return []*listValue[string]{&m.Image, &m.Thumbnail, &m.Marquee}
}

// A private view needs a guest-visible target even when it is assembled
// outside the guest. Keep the card's original scraper path on the card.
func linkCardPictures(m *listMark, card, view, folder string) error {
	for _, value := range pictureFields(m) {
		if !value.Set || value.Value == "" {
			continue
		}
		rel := strings.TrimPrefix(value.Value, "./")
		if !safeListPicture(card, rel) {
			*value = listValue[string]{}
			continue
		}
		if !listFileExists(filepath.Join(card, rel)) {
			if !strings.HasPrefix(rel, "images/") {
				*value = listValue[string]{}
			}
			continue
		}
		target := filepath.Join(listCardMount, folder, rel)
		name := filepath.Join("images", filepath.Base(rel))
		if strings.HasPrefix(rel, "images/") {
			name = rel
		}
		if e := contentSharedDir(view, filepath.Dir(filepath.Join(view, name))); e != nil {
			return e
		}
		ok, e := addPictureLink(filepath.Join(view, name), target)
		if e != nil {
			return e
		}
		if !ok {
			name = pictureCollisionName(name, listDigest([]byte(rel)))
			ok, e = addPictureLink(filepath.Join(view, name), target)
			if e != nil {
				return e
			}
		}
		if !ok {
			*value = listValue[string]{}
		} else {
			*value = listHas("./" + name)
		}
	}
	return nil
}

// Never replace a local picture or an unrelated link in a private view.
func addPictureLink(path, target string) (bool, error) {
	e := os.Symlink(target, path)
	if e == nil {
		return true, nil
	}
	if os.IsExist(e) {
		existing, _ := os.Readlink(path)
		return existing == target, nil
	}
	return false, e
}

func pictureCollisionName(name, digest string) string {
	ext := filepath.Ext(name)
	stem := strings.TrimSuffix(name, ext)
	suffix := "-" + digest[:12] + ext
	if maxBytes := 255 - len(suffix); len(stem) > maxBytes {
		stem = stem[:maxBytes]
		for len(stem) > 0 && !utf8.ValidString(stem) {
			stem = stem[:len(stem)-1]
		}
	}
	return stem + suffix
}

func privatePictureFile(view, card, folder, rel string) string {
	path := filepath.Join(view, rel)
	if safeListPicture(view, rel) && listFileExists(path) {
		return path
	}
	if !safeListPicture(view, filepath.Dir(rel)) {
		return ""
	}
	link, e := os.Readlink(path)
	if e != nil {
		return ""
	}
	prefix := filepath.Join(listCardMount, folder) + "/"
	name, fromCard := strings.CutPrefix(link, prefix)
	if fromCard && contentSafe(name) && safeListPicture(card, name) && listFileExists(filepath.Join(card, name)) {
		return filepath.Join(card, name)
	}
	return ""
}

// A newly selected private picture can be written to the card only after its
// PNG/JPEG is available there. Existing user files win name collisions.
func exportPrivatePicture(view, card, folder string, value listValue[string]) (listValue[string], error) {
	src := privatePictureFile(view, card, folder, strings.TrimPrefix(value.Value, "./"))
	if src == "" {
		return listValue[string]{}, nil
	}
	f, e := os.OpenFile(src, os.O_RDONLY|syscall.O_NOFOLLOW, 0)
	if e != nil {
		return listValue[string]{}, e
	}
	defer f.Close()
	_, format, e := image.DecodeConfig(f)
	if e != nil || format != "png" && format != "jpeg" {
		return listValue[string]{}, nil
	}
	sourceExt := strings.ToLower(filepath.Ext(src))
	if format == "png" && sourceExt != ".png" || format == "jpeg" && sourceExt != ".jpg" && sourceExt != ".jpeg" {
		return listValue[string]{}, nil
	}
	hash, e := openPictureHash(f)
	if e != nil {
		return listValue[string]{}, e
	}
	dir := filepath.Join(card, "images")
	if e := contentSharedDir(card, dir); e != nil {
		return listValue[string]{}, e
	}
	name := filepath.Base(src)
	for _, candidate := range []string{name, pictureCollisionName(name, hash)} {
		to := filepath.Join(dir, candidate)
		ok, e := copyNewPicture(f, to, hash)
		if e != nil {
			return listValue[string]{}, e
		}
		if ok {
			return listHas("./images/" + candidate), nil
		}
	}
	return listValue[string]{}, errors.New("shared picture names already occupied")
}

func openPictureHash(f *os.File) (string, error) {
	if _, e := f.Seek(0, io.SeekStart); e != nil {
		return "", e
	}
	h := sha256.New()
	_, e := io.Copy(h, f)
	return hex.EncodeToString(h.Sum(nil)), e
}

func copyNewPicture(source *os.File, path, digest string) (bool, error) {
	if _, e := source.Seek(0, io.SeekStart); e != nil {
		return false, e
	}
	target, e := os.OpenFile(path, os.O_CREATE|os.O_EXCL|os.O_WRONLY|syscall.O_NOFOLLOW, 0664)
	if os.IsExist(e) {
		st, e := os.Lstat(path)
		return e == nil && st.Mode().IsRegular() && contentHash(path) == digest, e
	}
	if e != nil {
		return false, e
	}
	h := sha256.New()
	if _, e = io.Copy(io.MultiWriter(target, h), source); e == nil {
		e = target.Sync()
	}
	if ce := target.Close(); e == nil {
		e = ce
	}
	if e == nil && hex.EncodeToString(h.Sum(nil)) != digest {
		e = errors.New("private picture changed while copying")
	}
	if e != nil {
		_ = os.Remove(path)
		return false, e
	}
	dir, e := os.Open(filepath.Dir(path))
	if e != nil {
		return false, e
	}
	defer dir.Close()
	e = dir.Sync()
	return e == nil, e
}
