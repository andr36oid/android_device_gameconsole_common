package main

import (
	"bytes"
	"encoding/json"
	"encoding/xml"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"syscall"
	"time"
	"unicode"
	"unicode/utf8"
)

// The shared fields in EmulationStation's gamelist.xml, edited in place when
// merging Yasaburo's state or a container's private list.

// EmulationStation writes its lists when it exits. Until then each change is a small
// file in ~/.emulationstation/recovery, which it applies at its next start only if
// the list still has the same size. So nobody may change a list after a session
// before gamelist-settle has put those files into it.

const listMax = 16 << 20

// listMark is what is synced of a game. Last is 20240131T184500 in the game system's
// own time, "" for never: it is compared as text.
type listMark struct {
	Fav         bool              `json:"fav"`
	Count       int               `json:"count"`
	Last        string            `json:"last"`
	Hidden      listValue[bool]   `json:"hidden"`
	GameTime    listValue[int64]  `json:"gametime"`
	Name        listValue[string] `json:"name"`
	Desc        listValue[string] `json:"desc"`
	Genre       listValue[string] `json:"genre"`
	Rating      listValue[string] `json:"rating"`
	ReleaseDate listValue[string] `json:"releasedate"`
	Developer   listValue[string] `json:"developer"`
	Publisher   listValue[string] `json:"publisher"`
	Players     listValue[string] `json:"players"`
	Image       listValue[string] `json:"image"`
	Thumbnail   listValue[string] `json:"thumbnail"`
	Marquee     listValue[string] `json:"marquee"`
	Emulator    listValue[string] `json:"emulator"`
	Core        listValue[string] `json:"core"`
}

type listSpan struct{ from, to int }

type listGame struct {
	span     listSpan // <game>...</game>
	lastEnd  int      // where its last child ends
	firstAt  int      // where its first child starts
	tags     map[string]listSpan
	pathText listSpan
	mark     listMark
	// its image, thumbnail and marquee tags that lead outside the folder: the user's, never written
	elsewhere [len(pictureTags)]bool
}

type gameList struct {
	raw   []byte // the file
	data  []byte // the same, but <gameList/> opened
	end   int    // where </gameList> starts
	games map[string]*listGame
	count int
}

var errList = errors.New("not a game list this can edit")
var listTime = regexp.MustCompile(`^[0-9]{8}T[0-9]{6}$`)

// listKey is a game's path under its folder, as FAT compares names. "" for a path
// that leads elsewhere.
func listRelative(path, folder string) string {
	// Space around a path in the list is layout; a bare name may start with one (FAT keeps
	// leading spaces, never trailing ones), and "./ name" keeps it too
	p := strings.ReplaceAll(strings.TrimRightFunc(path, unicode.IsSpace), "\\", "/")
	if t := strings.TrimLeftFunc(p, unicode.IsSpace); strings.HasPrefix(t, "./") || strings.HasPrefix(t, "/") {
		p = t
	}
	if strings.HasPrefix(p, "/") {
		if strings.HasPrefix(folder, "/") {
			root, _, _ := strings.Cut(folder[1:], "/")
			if !collectionMountPrefix("/"+root) || !mountPathOK(folder[1:]) || !strings.HasPrefix(p, folder+"/") {
				return ""
			}
			return listRelative("./"+p[len(folder)+1:], "")
		}
		rel, ok := strings.CutPrefix(p, "/")
		if !ok || folder == "" || !contentSafe(folder) || !contentSafe(rel) {
			return ""
		}
		root, under, _ := strings.Cut(rel, "/")
		if !strings.EqualFold(root, "roms") && !strings.EqualFold(root, "roms2") ||
			!strings.HasPrefix(strings.ToLower(under), strings.ToLower(folder)+"/") {
			return ""
		}
		p = under[len(folder)+1:]
	}
	p = strings.TrimPrefix(p, "./")
	if !contentSafe(p) || strings.Contains(p, ":") {
		return ""
	}
	return p
}

func listKey(path, folder string) string { return strings.ToLower(listRelative(path, folder)) }

func parseList(data []byte, folder string) (*gameList, error) {
	if len(data) > listMax || !utf8.Valid(data) || bytes.IndexByte(data, 0) >= 0 {
		return nil, errList
	}
	raw := data
	l := &gameList{raw: raw, data: data, end: -1, games: map[string]*listGame{}}
	d := xml.NewDecoder(bytes.NewReader(data))
	d.Strict = false // a bare & is common in lists, and EmulationStation reads it
	var g *listGame
	var path, tag, text string
	var tagAt, tagTextAt, depth int
	var compactRoot bool
	var stack []xml.Name
	for {
		at := int(d.InputOffset())
		t, e := d.RawToken()
		if e == io.EOF {
			break
		}
		if e != nil {
			return nil, errList
		}
		switch t := t.(type) {
		case xml.StartElement:
			stack = append(stack, t.Name)
			depth++
			switch {
			case depth == 1 && (t.Name.Local != "gameList" || t.Name.Space != "" || l.end >= 0):
				return nil, errList
			case depth == 2 && t.Name.Local == "game":
				g, path = &listGame{span: listSpan{from: at}, tags: map[string]listSpan{}}, ""
				g.lastEnd = int(d.InputOffset())
			case depth == 3 && g != nil:
				tag, text, tagAt, tagTextAt = t.Name.Local, "", at, int(d.InputOffset())
				if g.firstAt == 0 {
					g.firstAt = at
				}
			}
		case xml.CharData:
			if depth == 0 && strings.TrimSpace(strings.TrimPrefix(string(t), "\ufeff")) != "" {
				return nil, errList
			}
			if depth == 3 && g != nil {
				text += string(t)
			}
		case xml.EndElement:
			if depth == 0 || stack[depth-1] != t.Name {
				return nil, errList
			}
			stack = stack[:depth-1]
			switch {
			case depth == 1:
				l.end = at
				compactRoot = at >= 2 && bytes.Equal(data[at-2:at], []byte("/>"))
			case depth == 2 && g != nil:
				g.span.to = int(d.InputOffset())
				// the decoder reports both halves of <game/> at one place
				if key := listKey(path, folder); key != "" && g.firstAt > 0 {
					l.games[key] = g // EmulationStation takes the last one too
				}
				l.count++
				g = nil
			case depth == 3 && g != nil:
				g.lastEnd = int(d.InputOffset())
				if tag == "path" {
					path = text
					g.pathText = listSpan{tagTextAt, at}
				}
				if _, twice := g.tags[tag]; !twice {
					g.mark.readTag(tag, text, folder)
					for i, field := range pictureFields(&g.mark) {
						if tag == pictureTags[i] {
							g.elsewhere[i] = !field.Set
						}
					}
					g.tags[tag] = listSpan{tagAt, g.lastEnd}
				} else if tag == "path" || tag == "favorite" || tag == "playcount" || tag == "lastplayed" {
					return nil, errList
				}
				// For other duplicate tags ES reads the first one.
			}
			depth--
		}
	}
	if depth != 0 || l.end < 0 {
		return nil, errList
	}
	if compactRoot {
		// Expand only the root's closing delimiter. Keep its attributes,
		// declaration and trailing comments from the original.
		at := l.end
		open := len(bytes.TrimRight(data[:at-2], " \t\r\n"))
		nl := listNewline(data)
		l.end = open + 1 + len(nl)
		close := ">" + nl + "</gameList>"
		if at == len(data) {
			close += nl
		}
		l.data = listReplace(data, listSpan{open, at}, []byte(close))
	} else if !bytes.HasPrefix(data[l.end:], []byte("</")) {
		return nil, errList
	}
	return l, nil
}

func listNewline(data []byte) string {
	if at := bytes.IndexByte(data, '\n'); at > 0 && data[at-1] == '\r' {
		return "\r\n"
	}
	return "\n"
}

// edit returns the list with these marks; names has the spelling for new games.
func (l *gameList) edit(want map[string]listMark, names map[string]string) []byte {
	type change struct {
		listSpan
		text string
	}
	var changes []change
	var keys []string
	for k := range want {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	var added strings.Builder
	newline := listNewline(l.data)
	for _, k := range keys {
		m, g := want[k], l.games[k]
		var prior listMark
		if g != nil {
			prior = g.mark
		}
		values := m.tagValues(prior)
		if g == nil {
			if m == (listMark{}) {
				continue
			}
			added.WriteString("\t<game>" + newline + "\t\t<path>" + listEscape("./"+names[k]) + "</path>" + newline)
			for _, v := range values {
				if v.set {
					added.WriteString("\t\t<" + v.tag + ">" + listEscape(v.value) + "</" + v.tag + ">" + newline)
				}
			}
			added.WriteString("\t</game>" + newline)
			continue
		}
		// New tags use the spacing of the game's first child.
		lead := l.data[:g.firstAt]
		lead = lead[len(bytes.TrimRight(lead, " \t\r\n")):]
		for _, v := range values {
			if v.same {
				continue
			}
			span, there := g.tags[v.tag]
			text := "<" + v.tag + ">" + listEscape(v.value) + "</" + v.tag + ">"
			switch {
			case there && v.set:
				changes = append(changes, change{span, text})
			case there:
				span.from = len(bytes.TrimRight(l.data[:span.from], " \t\r\n"))
				changes = append(changes, change{span, ""})
			case v.set:
				changes = append(changes, change{listSpan{g.lastEnd, g.lastEnd}, string(lead) + text})
			}
		}
	}
	if added.Len() > 0 {
		nodes := added.String()
		if at := bytes.LastIndexByte(l.data[:l.end], '\n'); at < 0 || len(bytes.TrimSpace(l.data[at:l.end])) > 0 {
			nodes = newline + nodes
		}
		changes = append(changes, change{listSpan{l.end, l.end}, nodes})
	}
	sort.SliceStable(changes, func(a, b int) bool {
		return changes[a].from < changes[b].from || changes[a].from == changes[b].from && changes[a].to > changes[b].to
	})
	var out bytes.Buffer
	at := 0
	for _, c := range changes {
		out.Write(l.data[at:c.from])
		out.WriteString(c.text)
		at = c.to
	}
	out.Write(l.data[at:])
	return out.Bytes()
}

// listPeer is the other copy's state of a game. Base is what both had after the last
// sync, nil before the first.
type listPeer struct {
	Path string    `json:"path"`
	Mark listMark  `json:"mark"`
	Base *listMark `json:"base,omitempty"`
}

// mergeList returns the marks both copies should have. What each side played since the
// base adds up, and the newer time wins. A favourite follows the side that changed it.
// EmulationStation never lowers a count or a time and drops a <game> that has only its
// default name left: a list that lost counts was replaced (a scraper, an old backup), and
// then what it lacks means nothing.
func mergeList(l *gameList, peers map[string]listPeer) map[string]listMark {
	counted, lost, favs, gone := 0, 0, 0, 0
	at := func(k string) listMark {
		if l != nil && l.games[k] != nil {
			return l.games[k].mark
		}
		return listMark{}
	}
	// an earlier time after one more play is a game system in another time zone
	less := func(a, b listMark) bool { return a.Count < b.Count || a.Count == b.Count && a.Last < b.Last }
	for k, p := range peers {
		if p.Base == nil {
			continue
		}
		m := at(k)
		if p.Base.Count > 0 || p.Base.Last != "" {
			counted++
			if less(m, *p.Base) {
				lost++
			}
		}
		if p.Base.Fav {
			favs++
			if !m.Fav {
				gone++
			}
		}
	}
	replaced := l == nil || lost > 0 && lost*2 >= counted || counted == 0 && favs > 2 && gone == favs
	out := map[string]listMark{}
	for k, p := range peers {
		m := at(k)
		r := listMark{Fav: m.Fav || p.Mark.Fav, Count: max(m.Count, p.Mark.Count), Last: max(m.Last, p.Mark.Last)}
		var base listMark
		if b := p.Base; b != nil {
			base = *b
			switch {
			case p.Mark.Fav != b.Fav:
				r.Fav = p.Mark.Fav
			case m.Fav || !replaced && !less(m, *b):
				r.Fav = m.Fav
			default:
				r.Fav = b.Fav
			}
		}
		r.mergeMetadata(m, p.Mark, base, replaced || l == nil || l.count == 0 || less(m, base))
		if p.Base != nil {
			r.addPlays(m, p.Mark, base)
		}
		if l != nil && l.games[k] != nil {
			for i, field := range pictureFields(&r) {
				if l.games[k].elsewhere[i] {
					*field = listValue[string]{}
				}
			}
		}
		out[k] = r
	}
	return out
}

// putMarks merges peers into the list at path and returns what both should have.
func putMarks(path, folder string, peers []listPeer) (map[string]listMark, error) {
	l, e := readList(path, folder)
	if e != nil {
		return nil, e
	}
	byKey, names := map[string]listPeer{}, map[string]string{}
	for _, p := range peers {
		name := listRelative(p.Path, folder)
		k := strings.ToLower(name)
		if k == "" || p.Mark.Count < 0 || p.Mark.Last != "" && !listTime.MatchString(p.Mark.Last) ||
			p.Mark.GameTime.Value < 0 || p.Base != nil && p.Base.GameTime.Value < 0 {
			continue
		}
		p.Mark.cleanPeerPictures(filepath.Dir(path), folder)
		if p.Base != nil {
			b := *p.Base
			for _, field := range []*listValue[string]{&b.Image, &b.Thumbnail, &b.Marquee} {
				if field.Set {
					*field = listPicture(field.Value, folder)
				}
			}
			p.Base = &b
		}
		byKey[k], names[k] = p, name
	}
	want := mergeList(l, byKey)
	addOnce(want, l, byKey, playsInList(path, l, byKey))
	update, e := prepareListMarks(folder, l, want, names)
	if e != nil {
		return want, e
	}
	return want, update.publish(path, folder, want, playsSent(byKey))
}

// Write the already merged marks, without merging counters a second time.
func writeMarks(path, folder string, l *gameList, want map[string]listMark, names map[string]string) error {
	update, e := prepareListMarks(folder, l, want, names)
	if e != nil {
		return e
	}
	return update.publish(path, folder, want, playsKept(path, update.before))
}

type listUpdate struct {
	before, after []byte
	count         int
}

func (u listUpdate) publish(path, folder string, want map[string]listMark, plays map[string]sentPlays) error {
	if bytes.Equal(u.after, u.before) {
		return nil
	}
	return saveListTransaction(path, folder, u.before, u.after, u.count, want, plays)
}

func prepareListMarks(folder string, l *gameList, want map[string]listMark, names map[string]string) (listUpdate, error) {
	var update listUpdate
	if l != nil {
		update.before = l.raw
	} else {
		var e error
		l, e = parseList([]byte("<?xml version=\"1.0\"?>\n<gameList>\n</gameList>\n"), folder)
		if e != nil {
			return update, e
		}
	}
	update.count = l.count
	update.after = l.edit(want, names)
	if bytes.Equal(update.after, l.data) {
		update.after = update.before
		return update, nil
	}
	for k, m := range want {
		if l.games[k] == nil && m != (listMark{}) {
			update.count++
		}
	}
	return update, nil
}

// gamelist-merge LIST FOLDER: peers as JSON on stdin, the merged ones on stdout, with
// Base set to what both have now.
func gamelistMerge(args []string, in io.Reader, out io.Writer) error {
	if len(args) != 2 || filepath.Base(args[0]) != "gamelist.xml" {
		return errors.New("gamelist-merge LIST FOLDER")
	}
	var peers []listPeer
	if e := json.NewDecoder(io.LimitReader(in, 64<<20)).Decode(&peers); e != nil {
		return e
	}
	want, e := putMarks(args[0], args[1], peers)
	if e != nil {
		return e
	}
	done := []listPeer{}
	for _, p := range peers {
		if m, ok := want[listKey(p.Path, args[1])]; ok {
			done = append(done, listPeer{Path: p.Path, Mark: m})
		}
	}
	return json.NewEncoder(out).Encode(done)
}

func fileOwner(st fs.FileInfo) (int, int) {
	if s, ok := st.Sys().(*syscall.Stat_t); ok {
		return int(s.Uid), int(s.Gid)
	}
	return -1, -1
}

// ---- after a session

// settler puts what the game systems still hold for themselves into the lists on the
// cards: pending recovery files, lists in a home folder, and the private lists of the
// folders that contentRefresh mixes.
type settler struct {
	state, control  string
	roms            map[string]string // "/roms" -> the card's folder
	out             map[string]bool   // those whose card isn't there now: known by name, never written
	mounts          string            // /proc/mounts
	collectionRoot  string            // guest root, for a broker-owned settle
	collectionPhase string            // entry or return, when the broker owns the lock
	easyROMs        string            // vold device ID of the primary games volume
	log             func(string, ...any)
}

// cardFolder finds a path like /roms/gba on the cards.
func (s *settler) cardFolder(path string) string {
	parts := strings.SplitN(strings.Trim(filepath.Clean(path), "/"), "/", 2)
	if len(parts) != 2 || !contentSafe(parts[1]) || s.roms["/"+parts[0]] == "" {
		return ""
	}
	best := "/" + parts[0]
	for prefix := range s.roms {
		if len(prefix) > len(best) && mountUnder(path, prefix) {
			best = prefix
		}
	}
	if s.out[best] {
		return ""
	}
	dir := filepath.Join(s.roms[best], strings.TrimPrefix(path, best))
	if s.mounts == "/proc/mounts" {
		root, rel := collectionRootFolder(dir)
		if _, err := mountInspect(mountCard{path: root}, rel); err != nil {
			return ""
		}
	}
	if st, e := os.Stat(dir); e != nil || !st.IsDir() {
		return ""
	}
	return dir
}

func listFolder(dir string) string { return filepath.Base(dir) }

// systemPaths reads a container's es_systems.cfg: system name -> /roms/folder.
func systemPaths(file string) map[string]string {
	out := map[string]string{}
	doc, e := readXML(file)
	if e != nil {
		return out
	}
	for i := range doc.Children {
		name, path := contentChild(&doc.Children[i], "name"), contentChild(&doc.Children[i], "path")
		if name != nil && path != nil {
			out[strings.TrimSpace(name.Text)] = strings.TrimSpace(path.Text)
		}
	}
	return out
}

// rescueList puts a list back that EmulationStation was replacing when the power
// went: it moves gamelist.xml to .old and then .tmp to gamelist.xml, without fsync. On a
// FAT card either rename can be the one that is lost, and the new list can come back
// empty. A .old alone is also what a deleted list leaves behind: only with cut.
func rescueList(path string, cut bool) error {
	_, noTmp := os.Lstat(path + ".tmp")
	if _, noOld := os.Lstat(path + ".old"); noTmp != nil && noOld != nil {
		return nil
	}
	if empty, e := listIsEmpty(path); e == nil && !empty || e != nil && !os.IsNotExist(e) {
		return nil // also a damaged one: it may hold what the user wrote
	} else if e != nil && noTmp != nil && !cut {
		return nil
	}
	for _, from := range []string{path + ".tmp", path + ".old"} {
		if l, e := readList(from, ""); e == nil && l != nil {
			return os.Rename(from, path)
		}
	}
	return nil
}

// foldRecovery adds the recovery files of one system to its list, as EmulationStation
// would at its next start, and removes them. view is where the container's files can
// be changed now.
func (s *settler) foldRecovery(dir, list, folder string) error {
	type change struct {
		key  string
		node []byte
		when int64
	}
	l, e := readList(list, folder)
	if e != nil {
		return e
	}
	size := uint64(0)
	if l != nil {
		size = uint64(len(l.raw))
	}
	var changes []change
	e = filepath.WalkDir(dir, func(p string, d fs.DirEntry, e error) error {
		if e != nil || !d.Type().IsRegular() || filepath.Ext(p) != ".xml" {
			return e
		}
		st, e := d.Info()
		if e != nil || st.Size() > 1<<20 {
			return e
		}
		data, e := os.ReadFile(p)
		if e != nil {
			return e
		}
		one, e := parseList(data, folder)
		doc, e2 := readXML(p)
		if e != nil || e2 != nil || len(one.games) != 1 {
			return nil // half written
		}
		hash, e := strconv.ParseUint(doc.attr("parentHash"), 10, 64)
		// a missing list has no size: EmulationStation notes -1 or 0
		if e != nil || l != nil && hash != size || l == nil && hash != 0 && hash != 1<<32-1 && hash != 1<<64-1 {
			return nil
		}
		for k, g := range one.games {
			changes = append(changes, change{k, append([]byte{}, one.data[g.span.from:g.span.to]...), st.ModTime().UnixNano()})
		}
		return nil
	})
	if e != nil {
		return e
	}
	if len(changes) > 0 {
		sort.SliceStable(changes, func(a, b int) bool { return changes[a].when < changes[b].when })
		var old []byte
		if l != nil {
			old = l.raw
		} else if l, e = parseList([]byte("<?xml version=\"1.0\"?>\n<gameList>\n</gameList>\n"), folder); e != nil {
			return e
		}
		games, data := l.count, l.data
		want := map[string]listMark{}
		for _, c := range changes {
			one, e := parseList(data, folder)
			if e != nil {
				return e
			}
			node, e := parseList(append(append([]byte("<gameList>"), c.node...), "</gameList>"...), folder)
			if e != nil {
				return e
			}
			m := node.games[c.key].mark
			if old := one.games[c.key]; old != nil && !m.GameTime.Set && old.mark.GameTime.Set {
				m.GameTime = old.mark.GameTime // older ES builds omit this field
				updated := node.edit(map[string]listMark{c.key: m}, nil)
				node, e = parseList(updated, folder)
				if e != nil {
					return e
				}
				span := node.games[c.key].span
				c.node = updated[span.from:span.to]
			}
			if g := one.games[c.key]; g != nil {
				data = listReplace(data, g.span, c.node)
			} else {
				add := append([]byte("\t"), c.node...)
				add = append(add, '\n')
				data = listReplace(data, listSpan{one.end, one.end}, add)
				games++
			}
			want[c.key] = m
		}
		if !bytes.Equal(data, l.data) {
			if e = saveList(list, folder, old, data, games, want); e != nil {
				return e
			}
		}
		s.log("%s: %d changes from an unfinished session", list, len(changes))
	}
	return os.RemoveAll(dir)
}

// upperView: an overlay that is mounted must be changed through its mount point.
func (s *settler) upperView(upper string) string {
	b, _ := os.ReadFile(s.mounts)
	for _, line := range strings.Split(string(b), "\n") {
		f := strings.Fields(line)
		if len(f) > 3 && f[2] == "overlay" && strings.Contains(","+f[3]+",", ",upperdir="+upper+",") {
			return f[1]
		}
	}
	return upper
}

// syncPrivate brings a container's private list of a mixed folder and the card's
// list together. base has what both had last time.
func syncPrivate(private, dir, folder string, base map[string]listMark) (map[string]listMark, error) {
	own, e := readList(private, folder)
	if e != nil || own == nil {
		return base, e
	}
	card, e := readList(filepath.Join(dir, "gamelist.xml"), folder)
	if e != nil {
		return base, e
	}
	names, e := os.ReadDir(dir)
	if e != nil {
		return base, e
	}
	fromCard, spellings := map[string]listPeer{}, map[string]string{}
	for _, d := range names {
		k := listKey(d.Name(), folder)
		if k == "" || listSupportFile(k) {
			continue
		}
		// Only games the private menu shows.
		if _, e := os.Lstat(filepath.Join(filepath.Dir(private), d.Name())); e != nil {
			continue
		}
		p := listPeer{Path: d.Name()}
		if card != nil && card.games[k] != nil {
			p.Mark = card.games[k].mark
			if e := linkCardPictures(&p.Mark, dir, filepath.Dir(private), folder); e != nil {
				return base, e
			}
		}
		if b, ok := base[k]; ok {
			p.Base = &b
			if card == nil || card.count == 0 || p.Mark.Count < b.Count || p.Mark.Last < b.Last {
				p.Mark.Fav = b.Fav // a replacement card list takes nothing away
				if !p.Mark.Hidden.Set {
					p.Mark.Hidden = b.Hidden
				}
			} else if !p.Mark.Hidden.Set && b.Hidden.Set {
				p.Mark.Hidden = listHas(false)
			}
		}
		fromCard[k], spellings[k] = p, d.Name()
	}
	cardPath := filepath.Join(dir, "gamelist.xml")
	cardHash := listRevision(card)
	baseHash := privateBaseDigest(base)
	journal, e := readPrivateTime(private)
	if e != nil {
		return base, e
	}
	sameBaseline := journal.Card == cardPath && journal.Base == baseHash
	ownHash := listRevision(own)
	// Only while the lists are as that unfinished sync left them. Changed since, they
	// are put together as they are now: refusing would end this folder's sync for good.
	replaying := sameBaseline && journal.PrivateAfter == ownHash && (cardHash == journal.CardBefore || cardHash == journal.CardAfter)
	var want map[string]listMark
	if replaying {
		want = make(map[string]listMark, len(fromCard))
		for k := range fromCard {
			want[k] = listMark{}
			if g := own.games[k]; g != nil {
				want[k] = g.mark
			}
		}
		if cardHash == journal.CardAfter {
			return want, nil
		}
	} else {
		want = mergeList(own, fromCard)
		if sameBaseline && (ownHash != journal.PrivateBefore || cardHash != journal.CardBefore) {
			// what both sides gained may be in either list already
			all := make(map[string]playTotal, len(fromCard))
			for k, p := range fromCard {
				if p.Base != nil {
					all[k] = p.Mark.plays()
				}
			}
			addOnce(want, own, fromCard, all)
		}
	}
	cardWant := make(map[string]listMark, len(want))
	for k, m := range want {
		prior := fromCard[k].Mark
		var original listMark
		if card != nil && card.games[k] != nil {
			original = card.games[k].mark
		}
		translated, raw := pictureFields(&prior), pictureFields(&original)
		for i, value := range pictureFields(&m) {
			if !value.Set || card != nil && card.games[k] != nil && card.games[k].elsewhere[i] {
				*value = *raw[i]
			} else if *value == *translated[i] {
				*value = *raw[i] // same card picture, preserve its original spelling
			} else if value.Set && value.Value != "" {
				exported, e := exportPrivatePicture(filepath.Dir(private), dir, folder, *value)
				if e != nil {
					return base, e
				}
				*value = *raw[i]
				if exported.Set {
					*value = exported
				}
			}
		}
		cardWant[k] = m
	}
	privateUpdate, e := prepareListMarks(folder, own, want, spellings)
	if e != nil {
		return base, e
	}
	cardUpdate, e := prepareListMarks(folder, card, cardWant, spellings)
	if e != nil {
		return base, e
	}
	if !replaying && privatePlaysAdvanced(want, base) {
		journal = privateTime{
			Card: cardPath, Base: baseHash, PrivateBefore: ownHash, PrivateAfter: listDigest(privateUpdate.after),
			CardBefore: cardHash, CardAfter: listDigest(cardUpdate.after),
		}
		if e := savePrivateTime(private, journal); e != nil {
			return base, e
		}
	}
	if e := privateUpdate.publish(private, folder, want, nil); e != nil {
		return base, e
	}
	if e := cardUpdate.publish(cardPath, folder, cardWant, playsKept(cardPath, cardUpdate.before)); e != nil {
		return base, e
	}
	return want, nil
}

// oldLists tells a list that a cut session lost from one the user deleted. Both leave
// EmulationStation's gamelist.xml.old alone in the folder, but only the first one is new
// since the settle at that session's start.
type oldLists struct {
	Session bool              `json:"session"` // one began and no settle followed yet
	Old     map[string]string `json:"old"`     // folder -> the .old it had at the last settle
	Roms    []string          `json:"roms"`    // the cards of that session, until each was looked at
}

// listIsEmpty: no bytes, or only the zeroes that a power cut leaves. A list is read for it
// up to its first text only: this looks at every folder on the cards.
func listIsEmpty(path string) (bool, error) {
	f, e := os.OpenFile(path, os.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0)
	if e != nil {
		return false, e
	}
	defer f.Close()
	part := make([]byte, 4096)
	for {
		n, e := f.Read(part)
		if len(bytes.Trim(part[:n], "\x00")) > 0 {
			return false, nil
		}
		if e == io.EOF {
			return true, nil
		}
		if e != nil {
			return false, e
		}
	}
}

func oldListID(path string) string {
	st, e := os.Lstat(path + ".old")
	if e != nil || !st.Mode().IsRegular() {
		return ""
	}
	return fmt.Sprintf("%d:%d", st.Size(), st.ModTime().Unix())
}

// rescueLists looks through the system folders of every card.
func (s *settler) rescueLists(note func(string, error)) {
	file := filepath.Join(s.control, "gamelists", "old-lists")
	var last oldLists
	if b, e := os.ReadFile(file); e == nil {
		_ = json.Unmarshal(b, &last)
	}
	now := oldLists{Session: s.collectionPhase == "entry", Old: map[string]string{}}
	// Power was cut: a session began and did not come back. After a normal end a missing list was deleted.
	cut := last.Session && s.collectionPhase != "return"
	seen := map[string]bool{}
	one := func(path string) {
		dir := s.cardFolder(path)
		if dir == "" || seen[dir] {
			return
		}
		seen[dir] = true
		list := filepath.Join(dir, "gamelist.xml")
		old := oldListID(list)
		note(list, rescueList(list, cut && old != "" && old != last.Old[path]))
		if old = oldListID(list); old != "" {
			now.Old[path] = old
		}
	}
	later := func(prefix string) { // this card is looked at when it is back
		if !last.Session {
			return
		}
		now.Session = true
		now.Roms = append(now.Roms, prefix)
		for path, old := range last.Old {
			if path == prefix || strings.HasPrefix(path, prefix+"/") {
				now.Old[path] = old
			}
		}
	}
	for prefix, card := range s.roms {
		if s.out[prefix] {
			later(prefix)
			continue
		} else if !collectionMountPrefix(prefix) {
			one(prefix)
		} else if dirs, e := os.ReadDir(card); e != nil {
			later(prefix)
			continue
		} else {
			for _, entry := range dirs {
				if entry.IsDir() {
					one(prefix + "/" + entry.Name())
				}
			}
		}
		if s.collectionPhase == "entry" {
			now.Roms = append(now.Roms, prefix)
		}
	}
	for _, prefix := range last.Roms {
		if _, here := s.roms[prefix]; !here {
			later(prefix)
		}
	}
	sort.Strings(now.Roms)
	if b, e := json.Marshal(now); e == nil {
		note(file, contentAtomic(file, b, 0600))
	}
}

// gamelistLedger is where a container's bases are kept; native is its .../FAMILY/GENERATION/native1.
func gamelistLedger(control, native string) string {
	one := filepath.Dir(native)
	return filepath.Join(control, "gamelists", filepath.Base(filepath.Dir(one))+"-"+filepath.Base(one)+".json")
}

func readBases(ledger string) map[string]map[string]listMark {
	bases := map[string]map[string]listMark{}
	if b, e := os.ReadFile(ledger); e == nil {
		json.Unmarshal(b, &bases)
	}
	return bases
}

var privateGamelistViews = map[string]string{
	"ports": "ports-view", "alg": "menu-view/alg", "wolf": "menu-view/wolf",
	"scummvm": "menu-view/scummvm", "pico-8/carts": "menu-view/pico-8/carts",
}

func (s *settler) run() error {
	var first error
	note := func(what string, e error) {
		if e != nil {
			s.log("%s: %v", what, e)
			if first == nil || errors.Is(first, errList) {
				first = e
			}
		}
	}
	note("collections", s.syncCollections())
	s.rescueLists(note)
	containers, _ := filepath.Glob(filepath.Join(s.state, "images", "*", "*", "native1"))
	for _, c := range containers {
		view, systems := s.upperView(filepath.Join(c, "upper")), systemPaths(filepath.Join(c, "upper/etc/emulationstation/es_systems.cfg"))
		// the list EmulationStation uses for /roms/folder in this container
		list := func(path string) (string, string) {
			rel := strings.TrimPrefix(filepath.Clean(path), "/roms/")
			if private, ok := privateGamelistViews[rel]; ok {
				if st, e := os.Stat(filepath.Join(c, "content", private)); e == nil && st.IsDir() {
					return filepath.Join(c, "content", private, "gamelist.xml"), rel
				}
			}
			dir := s.cardFolder(path)
			if dir == "" {
				return "", ""
			}
			if strings.HasPrefix(path, "/roms") {
				return filepath.Join(dir, "gamelist.xml"), filepath.Clean(path)
			}
			return filepath.Join(dir, "gamelist.xml"), listFolder(dir)
		}
		for name, path := range systems {
			to, folder := list(path)
			if to == "" {
				continue
			}
			homes, _ := filepath.Glob(filepath.Join(view, "home/*/.emulationstation"))
			for _, home := range homes {
				own := filepath.Join(home, "gamelists", name, "gamelist.xml")
				if l, e := readList(own, folder); e == nil && l != nil {
					if have, e := readList(to, folder); e == nil && have == nil {
						note(to, saveList(to, folder, nil, l.raw, l.count, nil))
					}
				}
				if dir := filepath.Join(home, "recovery", name); contentSafe(name) {
					if _, e := os.Stat(dir); e == nil {
						note(dir, s.foldRecovery(dir, to, folder))
					}
				}
			}
		}
		ledger := gamelistLedger(s.control, c)
		bases := readBases(ledger)
		for rel, private := range privateGamelistViews {
			dir := s.cardFolder("/roms/" + rel)
			if dir == "" {
				continue
			}
			own := filepath.Join(c, "content", private, "gamelist.xml")
			note(own, rescueList(own, false))
			base, e := syncPrivate(own, dir, rel, bases[rel])
			note(dir, e)
			if base != nil {
				bases[rel] = base
			}
		}
		if b, e := json.Marshal(bases); e == nil && len(bases) > 0 {
			note(ledger, contentAtomic(ledger, b, 0600))
		}
	}
	return first
}

// gamelist-settle STATE CONTROL [GUEST-ROOT entry|return]
func gamelistSettle(args []string) error {
	if len(args) == 4 && filepath.IsAbs(args[2]) && (args[3] == "entry" || args[3] == "return") {
		// The broker already owns the exclusive operation lock and invokes this
		// before frontend start or after verifying that all guest processes exited.
		return settleOnce(args)
	}
	if len(args) != 2 {
		return errors.New("gamelist-settle STATE CONTROL [GUEST-ROOT entry|return]")
	}

	const done, request = "sys.andr36oid.gamelists", "sys.andr36oid.gamelists.request"
	busy := time.Now()
	for {
		token := prop(request)
		if !settleIdle() {
			return nil
		}
		settled, e := settleWithLocks(args)
		if errors.Is(e, syscall.EWOULDBLOCK) {
			// an installation can hold them for many minutes: the next sync asks again
			if time.Since(busy) > time.Minute {
				return nil
			}
			time.Sleep(200 * time.Millisecond)
			continue
		}
		// A list or collection that cannot be put together stays as it is. That
		// doesn't hide the others from who asked.
		if settled && token != "" {
			exec.Command("/system/bin/setprop", done, token).Run()
		}
		if e != nil && !errors.Is(e, errList) {
			return e
		}
		if !settled {
			return nil
		}
		if prop(request) == token {
			return nil
		}
	}
}

func settleIdle() bool {
	session := prop("sys.andr36oid.subsystem.session")
	return session != "running" && session != "cleanup_failed"
}

func settleWithLocks(args []string) (bool, error) {
	storage := os.Getenv("A36_STORAGE_LOCK")
	if storage == "" && args[1] == "/data/misc/andr36oid-subsystem" {
		storage = "/data/misc/andr36oid-storage.lock"
	}
	locks := []string{filepath.Join(args[1], "operation.lock")}
	if storage != "" {
		locks = append([]string{storage}, locks...)
	}
	if err := os.MkdirAll(args[1], 0700); err != nil {
		return false, err
	}
	for _, path := range locks {
		lock, err := os.OpenFile(path, os.O_CREATE|os.O_RDWR|syscall.O_NOFOLLOW, 0600)
		if err != nil {
			return false, err
		}
		defer lock.Close()
		if err := syscall.Flock(int(lock.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
			return false, err
		}
	}
	if !settleIdle() {
		return false, nil
	}
	return true, settleOnce(args)
}

func settleOnce(args []string) error {
	s := &settler{state: args[0], control: args[1], roms: map[string]string{}, out: map[string]bool{}, mounts: "/proc/mounts",
		log: func(f string, a ...any) { fmt.Fprintf(os.Stderr, f+"\n", a...) }, easyROMs: prop("sys.andr36oid.easyroms.id")}
	if len(args) == 4 {
		s.collectionRoot = args[2]
		s.collectionPhase = args[3]
	}
	// A changed settings file or stale card path cannot authorize writing
	// the prior game's lists to a new (or unmounted) source.
	saved, err := os.ReadFile(filepath.Join(s.state, "roms-plan.json"))
	if err == nil {
		var record mountRecord
		if json.Unmarshal(saved, &record) != nil || len(record.Views) == 0 {
			return syscall.ESTALE
		}
		rules, rev, e := mountConfig(filepath.Join(s.control, mountFile))
		if e != nil || rev != record.Revision {
			return syscall.ESTALE
		}
		direct := ""
		for _, v := range record.Views {
			if strings.HasPrefix(v.Path, "/mnt/andr36oid-direct/") {
				direct, _ = collectionRootFolder(v.Path)
			}
		}
		data, e := os.ReadFile("/proc/self/mountinfo")
		if e != nil {
			return e
		}
		cards := mountInventory(data, "/sys", s.easyROMs, direct)
		current := mountPlan(cards, rules.Rules)
		current.Revision = rev
		same := current.Status == "ok" && current.record(false).matches(record, "")
		if !same && len(args) == 4 {
			return syscall.ESTALE
		}
		for _, v := range record.Views {
			root, _, _ := strings.Cut(strings.TrimPrefix(v.Target, "/"), "/")
			if !collectionMountPrefix("/" + root) {
				continue
			}
			s.roms[v.Target] = v.Path
			if same {
				continue
			}
			// Android asks between sessions: its cards are mounted anew by then, and others came or went
			path, e := v.again(cards)
			if e != nil {
				return e
			}
			if path != "" {
				s.roms[v.Target] = path
			} else {
				s.out[v.Target] = true
			}
		}
		return s.run()
	}
	if !os.IsNotExist(err) {
		return err
	}
	if _, err := os.Lstat(filepath.Join(s.control, mountFile)); !os.IsNotExist(err) {
		return syscall.ESTALE
	}
	b, _ := os.ReadFile(filepath.Join(s.state, "roms-map"))
	for _, line := range strings.Split(string(b), "\n") {
		from, to, ok := strings.Cut(line, "\t")
		if !ok {
			continue
		}
		// a session started before Android mounts the card elsewhere
		if !collectionMountPrefix(to) {
			continue
		}
		root, folder := collectionRootFolder(from)
		if folder != "" {
			continue
		}
		if strings.HasPrefix(root, "/mnt/andr36oid-direct/") {
			if _, e := os.Stat(root); e != nil {
				root = "/mnt/media_rw/" + filepath.Base(root)
			}
		}
		if root != "/data/media/0" {
			table, _ := os.ReadFile("/proc/self/mountinfo")
			ok := false
			for _, card := range mountInventory(table, "/sys", s.easyROMs, root) {
				if card.path == root {
					ok = true
				}
			}
			if !ok && (to == "/roms" || len(args) == 4) {
				return syscall.ESTALE
			}
			s.out[to] = !ok
		}
		s.roms[to] = root
	}
	return s.run()
}
