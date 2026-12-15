package setup

import (
	"crypto/md5"
	"encoding/json"
	"fmt"
	"io"
	"net/url"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"

	"andr36oid/gcsetup/internal/fsx"
	"andr36oid/gcsetup/internal/sys"
)

type djPort struct{ name, uri, tree, md5 string }

func (s *Setup) djPortMasterPath() string { return s.djData() + "/files/gameconsole-ports/PM" }
func (s *Setup) djPortMasterURI() string {
	return (&url.URL{Scheme: "file", Path: s.djPortMasterPath()}).String()
}

// Daijishou checks File.exists for {file.path} before launching a file-type game.
// A private, empty marker supplies an existing path whose basename is PM, which
// LaunchPortActivity.resolveSpec passes through as port PM. No launcher script
// or bridge change is needed, and Ports Sync cannot mistake it for a real port.
func (s *Setup) djPortMaster() error {
	path := s.djPortMasterPath()
	if sys.IsFile(path) {
		return nil
	}
	owner, err := fsx.OwnerOf(s.djData())
	if err != nil {
		return err
	}
	for _, dir := range []string{s.djData() + "/files", dirOf(path)} {
		if !sys.IsDir(dir) {
			if err := fsx.MkdirAs(dir, owner, 0o771); err != nil {
				return err
			}
		}
	}
	if err := fsx.WriteFileAtomic(path, nil); err != nil {
		return err
	}
	if err := fsx.SetOwnerMode(path, owner, 0o660); err != nil {
		return err
	}
	s.restorecon(true, dirOf(path))
	return nil
}

// daijishouToolsEnabled reports whether the dArkOSen tools (PortMaster and the
// shader/theme utilities) are surfaced in Daijishou. They are shown by default
// and hideable from subsystem settings; only an explicit "0" hides them.
func (s *Setup) daijishouToolsEnabled() bool {
	return s.Props.Get("persist.andr36oid.subsystem.daijishou_tools") != "0"
}

// djMarker returns a private, empty marker file at rel (a path under the
// gameconsole-ports marker dir), the same trick djPortMaster uses: Daijishou
// checks File.exists for {file.path} before launching. A tool marker lives at
// tools/<exact script name>; LaunchPortActivity.resolveSpec turns that path into
// TOOL:<exact script name> so the broker resolves it only under /roms/tools,
// keeping tools in their own namespace (never confused with a /roms/ports entry)
// and preserving the exact filename, including a .SH extension.
func (s *Setup) djMarker(rel string) (string, error) {
	base := s.djData() + "/files/gameconsole-ports"
	path := base + "/" + rel
	if sys.IsFile(path) {
		return path, nil
	}
	owner, err := fsx.OwnerOf(s.djData())
	if err != nil {
		return "", err
	}
	for _, dir := range []string{s.djData() + "/files", base, dirOf(path)} {
		if !sys.IsDir(dir) {
			if err := fsx.MkdirAs(dir, owner, 0o771); err != nil {
				return "", err
			}
		}
	}
	if err := fsx.WriteFileAtomic(path, nil); err != nil {
		return "", err
	}
	if err := fsx.SetOwnerMode(path, owner, 0o660); err != nil {
		return "", err
	}
	s.restorecon(true, dirOf(path))
	return path, nil
}

// djTools returns the Daijishou rows for the dArkOSen tools: PortMaster (its
// dedicated PM marker, launched with the GL handoff) plus every top-level script
// in the games card's tools/ folder (Dave's shaders, the theme tools, the video
// converter). Each tool launches through a marker at tools/<exact script name>;
// the broker resolves it under /roms/tools via the TOOL: namespace. Nested dirs
// are ignored like djPorts; PortMaster.sh is skipped since PM already covers it.
func (s *Setup) djTools(root, tree string) ([]djPort, error) {
	dir := filepath.Join(root, "tools")
	hasPortMaster := true
	if content, managed := s.defaultContainerContent(); managed {
		if content == "" {
			return nil, nil
		}
		dir = filepath.Join(content, "roms/tools")
		resolved, err := filepath.EvalSymlinks(dir)
		if err != nil || resolved != dir {
			return nil, nil
		}
		hasPortMaster = sys.IsFile(dir+"/PortMaster.sh") || sys.IsFile(dir+"/PortMaster/PortMaster.sh")
	}
	var tools []djPort
	if hasPortMaster {
		if err := s.djPortMaster(); err != nil {
			return nil, err
		}
		tools = append(tools, djPort{"PortMaster", s.djPortMasterURI(), tree, fmt.Sprintf("%x", md5.Sum(nil))})
	}
	entries, err := os.ReadDir(dir)
	if err != nil {
		if os.IsNotExist(err) {
			return tools, nil
		}
		return nil, err
	}
	for _, e := range entries {
		name := e.Name()
		if !e.Type().IsRegular() || strings.HasPrefix(name, ".") {
			continue
		}
		ext := filepath.Ext(name)
		if ext != ".sh" && ext != ".SH" {
			continue
		}
		if name == "PortMaster.sh" {
			continue
		}
		marker, err := s.djMarker("tools/" + name)
		if err != nil {
			return nil, err
		}
		uri := (&url.URL{Scheme: "file", Path: marker}).String()
		// Markers are empty files; hash their (empty) contents the way Daijishou's own
		// LazyMd5 does (like PortMaster above), so a user-run Ports Sync never re-hashes
		// the markers to a different md5 and flags every tool as "changed".
		tools = append(tools, djPort{name[:len(name)-len(ext)], uri, tree, fmt.Sprintf("%x", md5.Sum(nil))})
	}
	return tools, nil
}

// ReconcilePorts runs every boot, independently of daijishou.done/seeded. For an
// on-demand refresh as root, call: /system/bin/gameconsole-setup reconcile-ports
// The command uses the setup worker, so it cannot race the boot's library seed.
func (s *Setup) ReconcilePorts() {
	root := s.easyroms
	if root == "" {
		root = s.easyromsMounted()
	}
	if !s.djBundled() || s.noroms || root == "" || !sys.IsFile(s.djDB()) {
		return
	}
	s.djMigratePorts(root)
	if err := s.djReconcilePorts(root); err != nil {
		s.Log("reconciling Daijishou's ports failed: %v", err)
	}
}

// djMigratePorts adds the Ports platform to a library we seeded before the Ports
// platform existed. The first-boot seed only adds it to brand new libraries, and
// djReconcilePorts never recreates a platform (it respects one the user has deleted),
// so without this an upgraded console would never show the Ports page. It runs once,
// guarded by a marker, and proves its SQL on a copy of the database before touching
// the live one, so a failure can never corrupt the library. It only creates the empty
// platform; the reconcile that follows fills it with the ports and PortMaster.
func (s *Setup) djMigratePorts(root string) {
	marker := s.state("daijishou.ports-migrated")
	if sys.Exists(marker) || !sys.Exists(s.djSeeded()) || !sys.IsFile(s.djDB()) {
		return
	}
	uuid := baseOf(root)
	if uuid == "" || !uuidOK.MatchString(uuid) || !sys.IsDir(root+"/ports") {
		return
	}
	// The Ports platform and its player, taken verbatim from the seed.
	var pvals, playerVals, artFile, pnum string
	for _, l := range s.djSeedLines() {
		if l.kind == "platform" && strings.HasPrefix(l.vals, "'ports',") {
			pvals, pnum = l.vals, l.n
			break
		}
	}
	if pnum == "" {
		return
	}
	for _, l := range s.djSeedLines() {
		if l.n != pnum {
			continue
		}
		if l.kind == "player" && playerVals == "" && s.djHas(l.arg) {
			playerVals = l.vals
		}
		if l.kind == "art" && artFile == "" {
			artFile = l.arg
		}
	}
	if playerVals == "" {
		return // the subsystem app is not installed: nothing to launch a port with
	}

	tmp, err := os.MkdirTemp(s.State, "daijishou-migrate.")
	if err != nil {
		s.Log("adding Daijishou's Ports platform failed: %v", err)
		return
	}
	defer os.RemoveAll(tmp)
	db := tmp + "/Daijishou.db"
	if err := copyPlain(s.djDB(), db); err != nil {
		s.Log("adding Daijishou's Ports platform failed: %v", err)
		return
	}
	if sys.Exists(s.djDB() + "-wal") {
		if err := copyPlain(s.djDB()+"-wal", db+"-wal"); err != nil {
			s.Log("adding Daijishou's Ports platform failed: %v", err)
			return
		}
	}
	// Already there (a fresh install, or a user library that kept it): nothing to
	// add, but set the marker so we stop checking every boot.
	if has, err := s.sqlQuery(db, "SELECT count(*) FROM PlatformEntity WHERE unique_id = 'ports';"); err != nil {
		return
	} else if has != "0" {
		_ = os.WriteFile(marker, nil, 0o600)
		return
	}
	nextPlat, err := s.sqlQuery(db, "SELECT COALESCE(MAX(id), 0) + 1 FROM PlatformEntity;")
	if err != nil {
		return
	}
	nextPlayer, err := s.sqlQuery(db, "SELECT COALESCE(MAX(id), 0) + 1 FROM PlayerEntity;")
	if err != nil {
		return
	}
	plat, err := strconv.Atoi(nextPlat)
	if err != nil {
		return
	}
	player, err := strconv.Atoi(nextPlayer)
	if err != nil {
		return
	}
	tree := `"` + djTreeURI(uuid, "ports") + `"`
	var b strings.Builder
	b.WriteString(".timeout 5000\nBEGIN IMMEDIATE;\n")
	fmt.Fprintf(&b, "INSERT INTO PlayerEntity (id, unique_id, player, name, description, am_start_arguments, kill_package_processes, kill_package_processes_warning, accepted_filename_regex, extra) VALUES (%d, %s);\n", player, playerVals)
	fmt.Fprintf(&b, "INSERT INTO PlatformEntity (id, default_player_id, player_id_list, items_sync_tree_uri_list, unique_id, name, shortname, description, is_visible, scrape_preview_media, wallpaper_path, thumbnail_path, color_theme, color_on_theme, accept_filename_regex, scraper_source_list, box_art_aspect_ratio_id, use_custom_box_art_aspect_ratio, custom_box_art_aspect_ratio, screen_aspect_ratio_id, use_custom_screen_aspect_ratio, custom_screen_aspect_ratio, retro_achievements_console_id_list, extra) VALUES (%d, %d, '[%d]', '[%s]', %s);\n", plat, player, player, tree, pvals)
	if artFile != "" && sys.IsFile(s.djArt()+"/"+artFile) {
		data := s.djData()
		fmt.Fprintf(&b, "UPDATE PlatformEntity SET wallpaper_path = '%s/files/platform_wallpapers/%d.png', thumbnail_path = '%s/files/platform_thumbnails/%d.png' WHERE id = %d;\n", data, plat, data, plat, plat)
	}
	b.WriteString("COMMIT;\n")
	file := tmp + "/migrate.sql"
	if err := os.WriteFile(file, []byte(b.String()), 0o600); err != nil {
		return
	}
	// Prove it applies on the copy and really creates the Ports platform before we
	// touch the live database.
	if err := s.sqlRun(db, file); err != nil {
		s.Log("adding Daijishou's Ports platform failed on a copy, not applied: %v", err)
		return
	}
	if has, err := s.sqlQuery(db, "SELECT count(*) FROM PlatformEntity WHERE unique_id = 'ports';"); err != nil || has != "1" {
		return
	}

	owner, err := fsx.OwnerOf(s.djData())
	if err != nil {
		return
	}
	top := s.djRunning() && s.djOnTop()
	if _, err := s.R.Run("am", "force-stop", djPkg); err != nil {
		return
	}
	defer func() {
		_, _ = s.R.Run("am", "force-stop", djPkg)
		for _, suffix := range []string{"", "-wal", "-shm", "-journal"} {
			if sys.Exists(s.djDB() + suffix) {
				_ = fsx.SetOwnerMode(s.djDB()+suffix, owner, 0o660)
			}
		}
		s.restorecon(true, dirOf(s.djDB()))
		if top {
			s.goHome()
		}
	}()
	if !sys.IsFile(s.djDB()) {
		return
	}
	if err := s.sqlRun(s.djDB(), file); err != nil {
		s.Log("adding Daijishou's Ports platform failed: %v", err)
		return
	}
	if artFile != "" {
		s.djCopyArt([]djArtItem{{plat, artFile}}, owner)
	}
	_ = os.WriteFile(marker, nil, 0o600)
	s.Log("added Daijishou's Ports platform to an upgraded library")
}

func djQuote(v string) string { return "'" + strings.ReplaceAll(v, "'", "''") + "'" }

// Android Uri.encode's default safe characters, for DocumentsContract document IDs.
func djURIEncode(v string) string {
	return strings.NewReplacer("+", "%20", "%21", "!", "%27", "'", "%28", "(", "%29", ")", "%2A", "*").Replace(url.QueryEscape(v))
}

// djPorts scans the Ports sync folders on the selected EASYROMS volume. It returns
// the ports found and the sync trees it actually scanned, so the reconcile can prune
// only the folders it could read. A folder that is not on the mounted EASYROMS card
// (internal storage, a second games card, or an extra folder the user added in
// Daijishou's UI), one whose path is invalid, or one whose scan cannot complete is
// skipped with a warning rather than aborting the whole pass: an unreadable or foreign
// folder is no evidence that its games were removed. An empty tree list (the user kept
// the Ports platform but removed its sync folder) scans nothing and is not an error.
// Ports.json accepts .sh and .SH, excluding dot/resource files; hidden directories are
// excluded as well.
func (s *Setup) djPorts(root string, trees []string) (ports []djPort, scanned []string, err error) {
	uuid := baseOf(root)
	owned, allowed := s.nativePortOwnership()
	privateContent, managedContent := s.defaultContainerContent()
	prefix := djTreeURI(uuid, "")
	for _, tree := range trees {
		if !strings.HasPrefix(tree, prefix) {
			s.Log("skipping a Ports sync folder that is not on EASYROMS (%s): %s", uuid, tree)
			continue
		}
		folder, uerr := url.PathUnescape(strings.TrimPrefix(tree, prefix))
		if uerr != nil || !filepath.IsLocal(folder) || folder == "." {
			s.Log("skipping an invalid Ports sync folder %q", tree)
			continue
		}
		dir := filepath.Join(root, folder)
		var treePorts []djPort
		werr := filepath.WalkDir(dir, func(path string, d os.DirEntry, err error) error {
			if err != nil {
				return err
			}
			if strings.HasPrefix(d.Name(), ".") {
				if d.IsDir() {
					return filepath.SkipDir
				}
				return nil
			}
			// Ports are top-level scripts in the folder. Daijishou was listing
			// nested helper scripts (e.g. mcpe_launcher/UpdatePort.sh,
			// mcpe_launcher/SetupMcpe.sh) as phantom ports that fail to launch;
			// never descend past the top level of the ports folder.
			if d.IsDir() {
				if path != dir {
					return filepath.SkipDir
				}
				return nil
			}
			ext := filepath.Ext(d.Name())
			if !d.Type().IsRegular() || (ext != ".sh" && ext != ".SH") {
				return nil
			}
			// djTools already emits the PortMaster row from the PM marker; a
			// top-level ports/PortMaster.sh (the standard PortMaster layout)
			// would otherwise add a second, SAF-launched "PortMaster" entry.
			if owned[d.Name()] {
				return nil
			}
			if d.Name() == "PortMaster.sh" || d.Name() == "PortMaster.SH" {
				return nil
			}
			f, err := os.Open(path)
			if err != nil {
				return err
			}
			hash := md5.New()
			// Daijishou's LazyMd5 hashes at most the first 4 MiB.
			_, err = io.Copy(hash, io.LimitReader(f, 4<<20))
			f.Close()
			if err != nil {
				return err
			}
			rel, err := filepath.Rel(root, path)
			if err != nil {
				return err
			}
			treePorts = append(treePorts, djPort{
				name: strings.TrimSuffix(d.Name(), ext),
				uri:  tree + "/document/" + djURIEncode(uuid+":"+filepath.ToSlash(rel)),
				tree: tree,
				md5:  fmt.Sprintf("%x", hash.Sum(nil)),
			})
			return nil
		})
		if werr != nil {
			// A folder we could not finish scanning is not evidence its games were
			// removed: skip it (and its partial scan) so the reconcile never prunes
			// its rows this pass.
			s.Log("skipping a Ports sync folder that could not be scanned %q: %v", tree, werr)
			continue
		}
		if managedContent && privateContent != "" && strings.TrimSuffix(folder, "/") == "ports" {
			names := make([]string, 0, len(allowed))
			for name := range allowed {
				if strings.HasSuffix(strings.ToLower(name), ".sh") && name != "PortMaster.sh" {
					names = append(names, name)
				}
			}
			sort.Strings(names)
			for _, name := range names {
				marker, e := s.djMarker("ports/" + name)
				if e != nil {
					return nil, nil, e
				}
				uri := (&url.URL{Scheme: "file", Path: marker}).String()
				treePorts = append(treePorts, djPort{strings.TrimSuffix(strings.TrimSuffix(name, ".sh"), ".SH"), uri, tree, fmt.Sprintf("%x", md5.Sum(nil))})
			}
		}
		ports = append(ports, treePorts...)
		scanned = append(scanned, tree)
	}
	return ports, scanned, nil
}

// djOwnArtFiles maps a platform's unique id to its picture from dArkOSen's
// Switch theme. Keep in step with OWN_ART in scripts/gen-daijishou.py.
var djOwnArtFiles = map[string]string{
	"ports":                         "sw-ports.jpg",
	"pico8":                         "sw-pico-8.jpg",
	"doom":                          "sw-doom.jpg",
	"scummvm":                       "sw-scummvm.jpg",
	"fds":                           "sw-fds.jpg",
	"ws":                            "sw-wonderswan.jpg",
	"wsc":                           "sw-wonderswancolor.jpg",
	"odyssey2":                      "sw-odyssey2.jpg",
	"intellivision":                 "sw-intellivision.jpg",
	"vectrex":                       "sw-vectrex.jpg",
	"msx":                           "sw-msx.jpg",
	"coleco":                        "sw-coleco.jpg",
	"zxspectrum":                    "sw-zxspectrum.jpg",
	"rpgmaker":                      "sw-easyrpg.jpg",
	"cps1":                          "sw-cps1.jpg",
	"cps2":                          "sw-cps2.jpg",
	"cps3":                          "sw-cps3.jpg",
	"c128":                          "sw-c128.jpg",
	"vic20":                         "sw-vic20.jpg",
	"plus4":                         "sw-plus4.jpg",
	"pet":                           "sw-xpet.jpg",
	"atari800":                      "sw-atari800.jpg",
	"cavestory":                     "sw-cavestory.jpg",
	"lowresnx":                      "sw-lowresnx.jpg",
	"x68000":                        "sw-x68000.jpg",
	"pc98":                          "sw-pc98.jpg",
	"pc88":                          "sw-pc88.jpg",
	"tic80":                         "sw-tic80.jpg",
	"wasm4":                         "sw-wasm4.jpg",
	"andr36oid.phase2.vircon32":     "sw-vircon32.jpg",
	"uzebox":                        "sw-uzebox.jpg",
	"andr36oid.phase2.wolf":         "sw-wolf.jpg",
	"supervision":                   "sw-supervision.jpg",
	"channelf":                      "sw-channelf.jpg",
	"andr36oid.phase2.vmac":         "sw-vmac.jpg",
	"andr36oid.phase2.scv":          "sw-scv.jpg",
	"x1":                            "sw-x1.jpg",
	"andr36oid.phase2.onscripter":   "sw-onscripter.jpg",
	"andr36oid.phase2.puzzlescript": "sw-puzzlescript.jpg",
	"arduboy":                       "sw-arduboy.jpg",
	"bbcmicro":                      "sw-bbcmicro.jpg",
	"megaduck":                      "sw-megaduck.jpg",
	"zx81":                          "sw-zx81.jpg",
	"sg1000":                        "sw-sg-1000.jpg",
	"pico":                          "sw-pico.jpg",
}

// djOwnArt gives existing platforms those pictures, once. Earlier builds seeded
// them from the COLORFUL pack (default arcade cabinet, gaming PC).
// The marker keeps a picture the user chooses in Daijishou afterwards.
func (s *Setup) djOwnArt(db string) {
	marker := s.State + "/daijishou-own-art-1"
	if sys.IsFile(marker) {
		return
	}
	rows, err := s.sqlQuery(db, "SELECT group_concat(id || ':' || unique_id, char(10)) FROM PlatformEntity;")
	if err != nil {
		return
	}
	files := djOwnArtFiles
	var arts []djArtItem
	for _, row := range strings.Split(rows, "\n") {
		idText, unique, _ := strings.Cut(row, ":")
		id, err := strconv.Atoi(idText)
		if err != nil || id <= 0 || files[unique] == "" || !sys.IsFile(s.djArt()+"/"+files[unique]) {
			continue
		}
		arts = append(arts, djArtItem{id, files[unique]})
	}
	owner, err := fsx.OwnerOf(s.djData())
	if err != nil {
		return
	}
	s.djCopyArt(arts, owner)
	_ = fsx.WriteFileAtomic(marker, nil)
}

func (s *Setup) djReconcilePorts(root string) error {
	tmp, err := os.MkdirTemp(s.State, "daijishou-ports.")
	if err != nil {
		return err
	}
	defer os.RemoveAll(tmp)
	// Like djLibraryCount, read a copy including the WAL. Reading the live WAL
	// database as root could leave a root-owned -shm in Daijishou's app directory.
	db := tmp + "/Daijishou.db"
	if err := copyPlain(s.djDB(), db); err != nil {
		return err
	}
	if sys.Exists(s.djDB() + "-wal") {
		if err := copyPlain(s.djDB()+"-wal", db+"-wal"); err != nil {
			return err
		}
	}
	s.djOwnArt(db)
	platform, err := s.sqlQuery(db, "SELECT id || char(10) || items_sync_tree_uri_list FROM PlatformEntity WHERE unique_id = 'ports';")
	if err != nil || platform == "" {
		// No database/platform after the user cleared the library: never recreate it.
		return err
	}
	idText, treeJSON, _ := strings.Cut(platform, "\n")
	id, err := strconv.Atoi(idText)
	if err != nil || id <= 0 {
		return fmt.Errorf("invalid Ports platform id %q", idText)
	}
	var trees []string
	if err := json.Unmarshal([]byte(treeJSON), &trees); err != nil {
		return err
	}
	ports, scanned, err := s.djPorts(root, trees)
	if err != nil {
		return err
	}
	// Tools live under a scanned folder so they are pruned/kept with it; a migrated
	// or empty platform, or one whose only folders are foreign/unreadable, has none.
	if s.daijishouToolsEnabled() && len(scanned) > 0 {
		tools, err := s.djTools(root, scanned[0])
		if err != nil {
			return err
		}
		ports = append(ports, tools...)
	}
	gamesQuery := fmt.Sprintf("SELECT id || ':' || hex(uri) FROM PlayableItemEntity WHERE attached_platform_id = %d AND playable_item_type = 1 ORDER BY id;", id)
	before, err := s.sqlQuery(db, gamesQuery)
	if err != nil {
		return err
	}
	// Include the player in change detection: kept-/data may need only its
	// component repointed, even when every port row is already reconciled.
	playersQuery := "SELECT id || ':' || hex(am_start_arguments) FROM PlayerEntity WHERE unique_id = 'ports.andr36oid.subsystem' ORDER BY id;"
	beforePlayers, err := s.sqlQuery(db, playersQuery)
	if err != nil {
		return err
	}
	// The same transaction is checked on the copy first. A settled boot does not
	// rewrite any rows or interrupt the home screen. Recheck the platform inside
	// the live transaction, in case the user removed/changed it since our read.
	var b strings.Builder
	b.WriteString(".timeout 5000\nBEGIN IMMEDIATE;\n")
	fmt.Fprintf(&b, "CREATE TEMP TABLE ports_platform AS SELECT id FROM PlatformEntity WHERE id = %d AND unique_id = 'ports' AND items_sync_tree_uri_list = %s;\n", id, djQuote(treeJSON))
	// Preserve the stable player ID, user metadata, and other launch arguments.
	// Run on every reconcile, including upgraded libraries with no game changes.
	b.WriteString("UPDATE PlayerEntity SET am_start_arguments = replace(am_start_arguments, 'org.andr36oid.subsystem/.LaunchPortActivity', 'org.andr36oid.subsystemsetup/.LaunchPortActivity') WHERE unique_id = 'ports.andr36oid.subsystem' AND instr(am_start_arguments, 'org.andr36oid.subsystem/.LaunchPortActivity') > 0 AND EXISTS (SELECT 1 FROM ports_platform);\n")
	b.WriteString("CREATE TEMP TABLE ports_wanted (uri TEXT PRIMARY KEY, name TEXT, tree TEXT, md5 TEXT, keywords TEXT);\n")
	for _, p := range ports {
		keywords, err := json.Marshal([]string{p.name})
		if err != nil {
			return err
		}
		fmt.Fprintf(&b, "INSERT OR IGNORE INTO ports_wanted VALUES (%s, %s, %s, %s, %s);\n", djQuote(p.uri), djQuote(p.name), djQuote(p.tree), djQuote(p.md5), djQuote(string(keywords)))
	}
	if len(trees) == 0 {
		// The platform has no sync folder at all (the user removed it): nothing is
		// wanted, so prune every stale port row left from the folder that went away.
		b.WriteString("DELETE FROM PlayableItemEntity WHERE attached_platform_id IN (SELECT id FROM ports_platform) AND playable_item_type = 1 AND uri NOT IN (SELECT uri FROM ports_wanted);\n")
	} else {
		// Prune only rows that belong to a folder we actually scanned, so ports synced
		// from a foreign or unreadable folder (a second card, internal storage, an
		// extra folder the user added) survive instead of being wiped every boot. If
		// no declared folder was scannable this pass, ports_scanned is empty and no
		// row is pruned, exactly as the whole pass used to abort.
		b.WriteString("CREATE TEMP TABLE ports_scanned (tree TEXT PRIMARY KEY);\n")
		for _, tree := range scanned {
			fmt.Fprintf(&b, "INSERT OR IGNORE INTO ports_scanned VALUES (%s);\n", djQuote(tree))
		}
		b.WriteString("DELETE FROM PlayableItemEntity WHERE attached_platform_id IN (SELECT id FROM ports_platform) AND playable_item_type = 1 AND uri NOT IN (SELECT uri FROM ports_wanted) AND sync_tree_uri IN (SELECT tree FROM ports_scanned);\n")
	}
	b.WriteString("CREATE TEMP TABLE ports_added AS SELECT w.* FROM ports_wanted w WHERE NOT EXISTS (SELECT 1 FROM PlayableItemEntity g WHERE g.attached_platform_id IN (SELECT id FROM ports_platform) AND g.uri = w.uri);\n")
	// PlayableItemEntity's 1.5.0 defaults, as used by SynchronizationOfPlatform:
	// file type 1, JSON keyword list, visible/searchable, no custom player/history.
	// Set only the new rows' disjoint-set primary id to themselves, as its sync's
	// aggregatePlayableItems does, so counts and favorites work before any Sync.
	fmt.Fprintf(&b, `INSERT INTO PlayableItemEntity (is_singleton_disjoint_set, use_disjoint_set_primary_playable_item, disjoint_set_primary_playable_item_id, playable_item_type, name, do_scrape_name, description, scraper_keyword_list, scrape_scraper_keywords, is_favorite, is_searchable, is_visible, preview_media_path, attached_platform_id, uri, sync_tree_uri, md5, activity_component_string, use_custom_player, custom_player_id, play_count, last_played_timestamp, added_date_timestamp, extra)
SELECT 1, 0, NULL, 1, w.name, 1, NULL, w.keywords, 1, 0, 1, 1, NULL, p.id, w.uri, w.tree, w.md5, NULL, 0, NULL, 0, NULL, %d, '' FROM ports_added w CROSS JOIN ports_platform p;
`, s.Now().UnixMilli())
	b.WriteString("UPDATE PlayableItemEntity SET disjoint_set_primary_playable_item_id = id WHERE attached_platform_id IN (SELECT id FROM ports_platform) AND uri IN (SELECT uri FROM ports_added);\nCOMMIT;\n")
	file := tmp + "/ports.sql"
	if err := os.WriteFile(file, []byte(b.String()), 0o600); err != nil {
		return err
	}
	if err := s.sqlRun(db, file); err != nil {
		return err
	}
	after, err := s.sqlQuery(db, gamesQuery)
	if err != nil {
		return err
	}
	afterPlayers, err := s.sqlQuery(db, playersQuery)
	if err != nil || (before == after && beforePlayers == afterPlayers) {
		return err
	}
	owner, err := fsx.OwnerOf(s.djData())
	if err != nil {
		return err
	}
	top := s.djRunning() && s.djOnTop()
	if _, err := s.R.Run("am", "force-stop", djPkg); err != nil {
		return err
	}
	defer func() {
		// The home activity may have restarted while we wrote. Restart it with
		// fresh Room data, and leave SQLite-created sidecars owned by the app.
		_, _ = s.R.Run("am", "force-stop", djPkg)
		for _, suffix := range []string{"", "-wal", "-shm", "-journal"} {
			if sys.Exists(s.djDB() + suffix) {
				_ = fsx.SetOwnerMode(s.djDB()+suffix, owner, 0o660)
			}
		}
		s.restorecon(true, dirOf(s.djDB()))
		if top {
			s.goHome()
		}
	}()
	if !sys.IsFile(s.djDB()) {
		return nil
	}
	if err := s.sqlRun(s.djDB(), file); err != nil {
		return err
	}
	s.Log("reconciled Daijishou's ports")
	return nil
}
