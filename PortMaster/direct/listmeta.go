package main

import (
	"bytes"
	"encoding/json"
	"encoding/xml"
	"math"
	"os"
	"path/filepath"
	"strconv"
	"strings"
)

// An absent field means the writer does not supply it. Zero, false and the empty
// string are valid values. A value type keeps marks comparable across read-back.
type listValue[T comparable] struct {
	Value T
	Set   bool
}

func listHas[T comparable](v T) listValue[T] { return listValue[T]{Value: v, Set: true} }

func (m listMark) MarshalJSON() ([]byte, error) {
	out := map[string]any{"fav": m.Fav, "count": m.Count, "last": m.Last}
	if m.Hidden.Set {
		out["hidden"] = m.Hidden.Value
	}
	if m.GameTime.Set {
		out["gametime"] = m.GameTime.Value
	}
	for i, field := range m.textFields() {
		if field.Set {
			out[listTextTags[i]] = field.Value
		}
	}
	return json.Marshal(out)
}

func (v *listValue[T]) UnmarshalJSON(b []byte) error {
	*v = listValue[T]{}
	if bytes.Equal(b, []byte("null")) {
		return nil
	}
	if err := json.Unmarshal(b, &v.Value); err != nil {
		return err
	}
	v.Set = true
	return nil
}

// Keep tag order stable for insertions. The fields and tags below are in the same order.
var listTextTags = [...]string{
	"name", "desc", "genre", "rating", "releasedate", "developer", "publisher",
	"players", "image", "thumbnail", "marquee", "emulator", "core",
}

func (m *listMark) textFields() [len(listTextTags)]*listValue[string] {
	return [...]*listValue[string]{
		&m.Name, &m.Desc, &m.Genre, &m.Rating, &m.ReleaseDate, &m.Developer, &m.Publisher,
		&m.Players, &m.Image, &m.Thumbnail, &m.Marquee, &m.Emulator, &m.Core,
	}
}

// The same order as pictureFields.
var pictureTags = [...]string{"image", "thumbnail", "marquee"}

func listPictureTag(tag string) bool { return tag == "image" || tag == "thumbnail" || tag == "marquee" }

// Reader accepts older in-folder scrapbook directories. The writer accepts
// new pictures in the shared images folder and keeps existing spellings intact.
func listPicture(value, folder string) listValue[string] {
	if value == "" {
		return listHas("")
	}
	if under, ok := strings.CutPrefix(value, listCardMount+"/"); ok {
		value = "/roms/" + under
	}
	relative := listRelative(value, folder)
	if relative == "" || strings.HasPrefix(relative, "~/") {
		return listValue[string]{}
	}
	return listHas("./" + relative)
}

func safeListPicture(root, relative string) bool {
	for _, part := range strings.Split(relative, "/") {
		root = filepath.Join(root, part)
		st, err := os.Lstat(root)
		if os.IsNotExist(err) {
			return true
		}
		if err != nil || st.Mode()&os.ModeSymlink != 0 {
			return false
		}
	}
	return true
}

func listFileExists(path string) bool {
	st, err := os.Stat(path)
	return err == nil && st.Mode().IsRegular()
}

func (m *listMark) cleanPeerPictures(root, folder string) {
	for _, field := range m.textFields() {
		// what XML cannot hold would not read back
		field.Value = strings.Map(func(r rune) rune {
			if r < ' ' && r != '\n' && r != '\t' || r == '\uFFFE' || r == '\uFFFF' {
				return ' '
			}
			return r
		}, strings.ToValidUTF8(strings.ReplaceAll(field.Value, "\r\n", "\n"), " "))
	}
	for _, field := range []*listValue[string]{&m.Image, &m.Thumbnail, &m.Marquee} {
		if !field.Set || field.Value == "" {
			continue
		}
		picture := listPicture(field.Value, folder)
		relative := strings.TrimPrefix(picture.Value, "./")
		// New pictures go into images; one the user put elsewhere in the folder may be named too.
		if !picture.Set || !safeListPicture(root, relative) ||
			!strings.HasPrefix(relative, "images/") && !listFileExists(filepath.Join(root, relative)) {
			*field = listValue[string]{}
			continue
		}
		*field = picture
	}
}

func (m *listMark) readTag(tag, text, folder string) bool {
	trimmed := strings.TrimSpace(text)
	switch tag {
	case "favorite":
		m.Fav = strings.EqualFold(trimmed, "true") || trimmed == "1"
	case "playcount":
		if n, e := strconv.Atoi(trimmed); e == nil && n > 0 && n < 1<<30 {
			m.Count = n
		}
	case "lastplayed":
		if listTime.MatchString(trimmed) && trimmed > "1971" {
			m.Last = trimmed
		}
	case "hidden":
		switch strings.ToLower(trimmed) {
		case "true", "1":
			m.Hidden = listHas(true)
		case "false", "0":
			m.Hidden = listHas(false)
		}
	case "gametime":
		if n, e := strconv.ParseInt(trimmed, 10, 64); e == nil && n >= 0 {
			m.GameTime = listHas(n)
		}
	default:
		for i, name := range listTextTags {
			if name != tag {
				continue
			}
			value := listHas(text)
			if listPictureTag(tag) {
				value = listPicture(trimmed, folder)
			}
			*m.textFields()[i] = value
			return true
		}
		return false
	}
	return true
}

func mergeText(es, peer, base listValue[string]) listValue[string] {
	// An empty tag says nothing unless it replaced a value both had.
	if es.Set && es != base && (es.Value != "" || base.Set) {
		return es
	}
	if peer.Set {
		return peer
	}
	if es.Set {
		return es
	}
	return base
}

func mergeHidden(es, peer, base listValue[bool], replaced bool) listValue[bool] {
	if !es.Set {
		if !replaced && base.Set {
			es = listHas(false) // ES omits its default hidden=false
		} else {
			es = base
		}
	}
	if !peer.Set || peer == base {
		return es
	}
	if !es.Set || es == base {
		return peer
	}
	return listHas(es.Value && peer.Value)
}

func mergeGameTime(es, peer, base listValue[int64]) listValue[int64] {
	if !es.Set && !peer.Set && !base.Set {
		return listValue[int64]{}
	}
	if !base.Set {
		// Totals before a first sync may include the same play history.
		return listHas(max(es.Value, peer.Value, 0))
	}
	return listHas(bothGains(es.Value, peer.Value, base.Value, math.MaxInt64))
}

// bothGains is the base and what each side added to it, never less than either has.
func bothGains(es, peer, base, limit int64) int64 {
	return addGain(max(es, base), peer-base, limit)
}

func addGain(total, gain, limit int64) int64 {
	gain = max(gain, 0)
	if total > limit-gain {
		return limit
	}
	return total + gain
}

// The largest play count that readTag takes.
const listCountMax = 1<<30 - 1

// addPlays: the same count at the same moment on both sides is one play that was copied
// over, not one on each.
func (m *listMark) addPlays(es, peer, base listMark) {
	if es.Last != "" && es.Last == peer.Last && es.Count == peer.Count {
		return
	}
	m.Count = int(bothGains(int64(es.Count), int64(peer.Count), int64(base.Count), listCountMax))
}

func (m *listMark) mergeMetadata(es, peer, base listMark, replaced bool) {
	m.Hidden = mergeHidden(es.Hidden, peer.Hidden, base.Hidden, replaced)
	m.GameTime = mergeGameTime(es.GameTime, peer.GameTime, base.GameTime)
	left, right, prior := es.textFields(), peer.textFields(), base.textFields()
	for i, field := range m.textFields() {
		*field = mergeText(*left[i], *right[i], *prior[i])
	}
}

type listTagValue struct {
	tag, value string
	set, same  bool
}

func (m *listMark) tagValues(old listMark) []listTagValue {
	last := listTagValue{"lastplayed", m.Last, m.Last != "", m.Last == old.Last}
	values := []listTagValue{
		{"favorite", "true", m.Fav, m.Fav == old.Fav},
		{"playcount", strconv.Itoa(m.Count), m.Count > 0, m.Count == old.Count},
		last,
		{"hidden", strconv.FormatBool(m.Hidden.Value), m.Hidden.Set, m.Hidden == old.Hidden},
		{"gametime", strconv.FormatInt(m.GameTime.Value, 10), m.GameTime.Set, m.GameTime == old.GameTime},
	}
	prior := old.textFields()
	for i, field := range m.textFields() {
		values = append(values, listTagValue{listTextTags[i], field.Value, field.Set, *field == *prior[i]})
	}
	return values
}

func listEscape(value string) string {
	var out bytes.Buffer
	xml.EscapeText(&out, []byte(value))
	return out.String()
}
