package main

import (
	"bytes"
	"errors"
	"path/filepath"
	"sort"
	"strings"
)

// gamelistMove changes the metadata path. Its caller handles the ROM rename.
func gamelistMove(args []string) error {
	if len(args) != 4 || filepath.Base(args[0]) != "gamelist.xml" {
		return errors.New("gamelist-move LIST FOLDER OLD NEW")
	}
	path, folder := args[0], args[1]
	oldKey := listKey(args[2], folder)
	newName := listRelative(args[3], folder)
	newKey := strings.ToLower(newName)
	if oldKey == "" || newKey == "" {
		return errors.New("game path leaves its system folder")
	}
	l, err := readList(path, folder)
	if err != nil || l == nil || l.games[oldKey] == nil {
		return err // No metadata to carry, or this rename was already applied.
	}
	if l.duplicates[oldKey] || l.duplicates[newKey] {
		return errors.New("duplicate game path in list")
	}
	source := l.games[oldKey]
	want := source.mark
	count := l.count
	var data []byte
	if dest := l.games[newKey]; newKey == oldKey || dest == nil {
		span := source.pathText
		data = listReplace(l.data, span, []byte(listEscape("./"+newName)))
	} else {
		// The destination is the existing ES entry. Keep its non-shared
		// children, adding source-only children before removing the old entry.
		want = mergeList(l, map[string]listPeer{newKey: {Mark: source.mark}})[newKey]
		previous := dest.mark
		for i, field := range pictureFields(&want) {
			old := pictureFields(&previous)[i]
			if field.Set && field.Value != "" && *field != *old &&
				!safeListPicture(filepath.Dir(path), strings.TrimPrefix(field.Value, "./")) {
				*field = *old
			}
		}
		var extra []listSpan
		for tag, span := range source.tags {
			if _, found := dest.tags[tag]; !found {
				var shared listMark
				if !shared.readTag(tag, "", folder) {
					extra = append(extra, span)
				}
			}
		}
		sort.Slice(extra, func(i, j int) bool { return extra[i].from < extra[j].from })
		var children bytes.Buffer
		lead := l.data[:dest.firstAt]
		lead = lead[len(bytes.TrimRight(lead, " \t\r\n")):]
		for _, span := range extra {
			children.Write(lead)
			children.Write(l.data[span.from:span.to])
		}
		data = listReplace(l.data, source.span, nil)
		at := dest.lastEnd
		if source.span.from < at {
			at -= source.span.to - source.span.from
		}
		data = listReplace(data, listSpan{at, at}, children.Bytes())
		next, e := parseList(data, folder)
		if e != nil {
			return e
		}
		data = next.edit(map[string]listMark{newKey: want}, nil)
		count--
	}
	if bytes.Equal(data, l.raw) {
		return nil
	}
	return saveList(path, folder, l.raw, data, count, map[string]listMark{newKey: want})
}

func listReplace(data []byte, span listSpan, replacement []byte) []byte {
	out := make([]byte, 0, len(data)-(span.to-span.from)+len(replacement))
	out = append(out, data[:span.from]...)
	out = append(out, replacement...)
	return append(out, data[span.to:]...)
}
