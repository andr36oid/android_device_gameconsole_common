package emmc

import (
	"bytes"
	"encoding/binary"
	"errors"
	"fmt"
	"hash/crc32"
	"os"
	"path/filepath"
	"regexp"
	"strings"
)

// A GPT name holds the full card PARTUUID without using any bytes of either
// filesystem. 4 + 32 ASCII characters fit the GPT's 36 UTF-16 character limit.
const cardNamePrefix = "a36d"

func cardPartitionName(uuid string) (string, error) {
	if _, err := guidBytes(uuid); err != nil || len(uuid) != 36 || uuid[8] != '-' || uuid[13] != '-' || uuid[18] != '-' || uuid[23] != '-' {
		return "", fmt.Errorf("bad data card PARTUUID %q", uuid)
	}
	return cardNamePrefix + strings.ToLower(strings.ReplaceAll(uuid, "-", "")), nil
}

// DataCardUUID is empty for an ordinary partition name. A malformed protected
// name is an error, never an invitation to use the internal filesystem.
func DataCardUUID(name string) (string, error) {
	if !strings.HasPrefix(name, cardNamePrefix) {
		return "", nil
	}
	if len(name) != 36 {
		return "", errors.New("incomplete data card partition marker")
	}
	h := name[4:]
	uuid := h[:8] + "-" + h[8:12] + "-" + h[12:16] + "-" + h[16:20] + "-" + h[20:]
	if _, err := cardPartitionName(uuid); err != nil {
		return "", err
	}
	return uuid, nil
}

func isCardPartition(name string) bool {
	uuid, err := DataCardUUID(name)
	return err == nil && uuid != ""
}

type tableCopy struct {
	header, entries []byte
	parts           []Part
}

func readTableCopy(d *Disk, backup bool) (*tableCopy, error) {
	at := int64(1)
	if backup {
		at = d.Sectors() - 1
		t, err := readTableAt(d, at)
		if err == nil {
			return t, nil
		}
		// Older valid layouts can keep their backup at the original disk end.
		if primary, pe := readTableAt(d, 1); pe == nil {
			other := int64(binary.LittleEndian.Uint64(primary.header[32:]))
			if other != at && other != 1 {
				return readTableAt(d, other)
			}
		}
		return nil, err
	}
	return readTableAt(d, at)
}

func readTableAt(d *Disk, at int64) (*tableCopy, error) {
	h, err := d.ReadBytes(at*Sector, Sector)
	if err != nil {
		return nil, err
	}
	hs := int(binary.LittleEndian.Uint32(h[12:]))
	if string(h[:8]) != "EFI PART" || hs < 92 || hs > Sector ||
		binary.LittleEndian.Uint64(h[24:]) != uint64(at) ||
		binary.LittleEndian.Uint32(h[80:]) != gptEntries || binary.LittleEndian.Uint32(h[84:]) != gptEntrySize {
		return nil, errors.New("unexpected GPT layout")
	}
	check := append([]byte(nil), h...)
	binary.LittleEndian.PutUint32(check[16:], 0)
	if crc32.ChecksumIEEE(check[:hs]) != binary.LittleEndian.Uint32(h[16:]) {
		return nil, errors.New("GPT header checksum wrong")
	}
	alternate := int64(binary.LittleEndian.Uint64(h[32:]))
	entAt := int64(binary.LittleEndian.Uint64(h[72:]))
	if alternate < 1 || alternate >= d.Sectors() || alternate == at || entAt < 2 || entAt > d.Sectors()-gptTableSecs {
		return nil, errors.New("GPT location outside disk")
	}
	ent, err := d.ReadBytes(entAt*Sector, gptTableSecs*Sector)
	if err != nil {
		return nil, err
	}
	primary := make([]byte, gptFirstUsable*Sector)
	copy(primary[Sector:], h)
	copy(primary[2*Sector:], ent)
	ph := primary[Sector : 2*Sector]
	binary.LittleEndian.PutUint64(ph[72:], 2)
	binary.LittleEndian.PutUint32(ph[16:], 0)
	binary.LittleEndian.PutUint32(ph[16:], crc32.ChecksumIEEE(ph[:hs]))
	parts, err := parseGPT(primary, d.Sectors())
	if err != nil {
		return nil, err
	}
	first, last := int64(binary.LittleEndian.Uint64(h[40:])), int64(binary.LittleEndian.Uint64(h[48:]))
	if first < gptFirstUsable || last >= d.Sectors() || first > last {
		return nil, errors.New("GPT usable range wrong")
	}
	for _, p := range parts {
		if p.First < first || p.Last > last || (p.First <= entAt+gptTableSecs-1 && p.Last >= entAt) {
			return nil, errors.New("partition overlaps GPT metadata")
		}
	}
	return &tableCopy{h, ent, parts}, nil
}

type DataPolicy struct {
	UUID     string
	Userdata Part
	Boot     Part
}

func policyFor(parts []Part) (DataPolicy, error) {
	var p DataPolicy
	for _, part := range parts {
		uuid, err := DataCardUUID(part.Name)
		if err != nil {
			return p, err
		}
		switch {
		case part.Name == "BOOT":
			p.Boot = part
		case part.Name == "userdata" || uuid != "":
			if p.Userdata.Num != 0 {
				return p, errors.New("ambiguous userdata partitions")
			}
			p.Userdata, p.UUID = part, uuid
		}
	}
	if p.Boot.Num == 0 || p.Userdata.Num == 0 {
		return p, errors.New("missing BOOT or data partition")
	}
	return p, nil
}

// A single ordinary copy is only a candidate: NativeDataGuard must also
// read BOOT and exclude a card note or any pending/consumed repair request.
var errSingleTable = errors.New("one partition table copy needs repair")

func tableCopiesCompatible(a, b *tableCopy) bool {
	if !bytes.Equal(a.header[40:72], b.header[40:72]) || len(a.parts) != len(b.parts) {
		return false
	}
	for i := range a.parts {
		x, y := a.parts[i], b.parts[i]
		if x.Name != y.Name {
			if !(x.Name == "userdata" || isCardPartition(x.Name)) || !(y.Name == "userdata" || isCardPartition(y.Name)) {
				return false
			}
			x.Name = y.Name
		}
		if x != y {
			return false
		}
	}
	return true
}

// The writer commits the backup first. When only userdata's protected card
// name differs, the valid backup is the newer intended card. Other drift stops.
func selectDataTable(d *Disk) (*tableCopy, bool, error) {
	a, ae := readTableCopy(d, false)
	b, be := readTableCopy(d, true)
	if ae != nil && be != nil {
		return nil, false, fmt.Errorf("partition tables unreadable: %v; %v", ae, be)
	}
	if ae != nil {
		return b, true, nil
	}
	if be != nil {
		return a, true, nil
	}
	if !tableCopiesCompatible(a, b) {
		return nil, false, errors.New("partition table copies disagree on layout")
	}
	// Selection also serves generic SD layouts, including first-start cards
	// which have no userdata partition yet. Only ReadDataPolicy requires it.
	hasCard := func(t *tableCopy) (bool, error) {
		found := false
		for _, p := range t.parts {
			uuid, err := DataCardUUID(p.Name)
			if err != nil {
				return false, err
			}
			found = found || uuid != ""
		}
		return found, nil
	}
	ap, err := hasCard(a)
	if err != nil {
		return nil, false, err
	}
	bp, err := hasCard(b)
	if err != nil {
		return nil, false, err
	}
	if bp {
		return b, false, nil
	}
	if ap {
		return a, false, nil
	}
	return a, false, nil
}

func ReadDataPolicy(d *Disk) (DataPolicy, error) {
	t, single, err := selectDataTable(d)
	if err != nil {
		return DataPolicy{}, err
	}
	p, err := policyFor(t.parts)
	if err == nil && single && p.UUID == "" {
		err = errSingleTable
	}
	return p, err
}

// ProtectDataCard changes only the name and GPT CRCs, backup first. All LBAs,
// types, attributes, partition GUIDs and filesystem bytes remain untouched.
// It is used only while the eMMC is unlocked and before any BOOT replacement.
func ProtectDataCard(d *Disk, uuid string) error { return protectDataCard(d, uuid, false) }

func protectDataCard(d *Disk, uuid string, replace bool) error {
	name, err := cardPartitionName(uuid)
	if err != nil {
		return err
	}
	base, _, err := selectDataTable(d)
	if err != nil {
		return err
	}
	policy, err := policyFor(base.parts)
	if err != nil {
		return err
	}
	// Explicit finish/retry may name either member of an interrupted replace.
	// Its target must match an existing protected copy, or be a new replacement.
	if !replace && policy.UUID != "" && policy.UUID != strings.ToLower(uuid) {
		return errors.New("eMMC already names another data card")
	}
	entries := append([]byte(nil), base.entries...)
	entry := entries[(policy.Userdata.Num-1)*gptEntrySize : policy.Userdata.Num*gptEntrySize]
	clear(entry[56:])
	for i, ch := range []byte(name) {
		binary.LittleEndian.PutUint16(entry[56+2*i:], uint16(ch))
	}
	return writeTablePair(d, base, entries)
}

func repairDataTables(d *Disk) error {
	base, _, err := selectDataTable(d)
	if err != nil {
		return err
	}
	return writeTablePair(d, base, base.entries)
}

func writeTablePair(d *Disk, base *tableCopy, entries []byte) error {
	for _, p := range base.parts {
		if p.First < gptFirstUsable || p.Last >= d.Sectors()-33 {
			return errors.New("partition data overlaps the repaired GPT locations; no table was written")
		}
	}
	entCRC := crc32.ChecksumIEEE(entries)
	writeCopy := func(backup bool) error {
		at, entAt, alt := int64(1), int64(2), d.Sectors()-1
		if backup {
			at, entAt, alt = d.Sectors()-1, d.Sectors()-33, 1
		}
		header := append([]byte(nil), base.header...)
		binary.LittleEndian.PutUint64(header[24:], uint64(at))
		binary.LittleEndian.PutUint64(header[32:], uint64(alt))
		binary.LittleEndian.PutUint64(header[72:], uint64(entAt))
		binary.LittleEndian.PutUint32(header[88:], entCRC)
		binary.LittleEndian.PutUint32(header[16:], 0)
		binary.LittleEndian.PutUint32(header[16:], crc32.ChecksumIEEE(header[:binary.LittleEndian.Uint32(header[12:])]))
		if err := d.WriteBytes(entries, entAt*Sector); err != nil {
			return err
		}
		if err := d.Sync(); err != nil {
			return err
		}
		if err := d.WriteBytes(header, at*Sector); err != nil {
			return err
		}
		if err := d.Sync(); err != nil {
			return err
		}
		check, err := readTableCopy(d, backup)
		if err != nil {
			return err
		}
		if !bytes.Equal(check.entries, entries) || !bytes.Equal(check.header, header) {
			return errors.New("data card GPT marker did not read back")
		}
		return nil
	}
	if err := writeCopy(true); err != nil {
		return err
	}
	return writeCopy(false)
}

const (
	dataRepairFile  = "datacard-repair.txt"
	dataRepairTried = "datacard-repair.tried"
	dataNoteTried   = "datacard-note.tried"
)

type DataProblem struct {
	Code  string
	Cause error
}

func (e *DataProblem) Error() string       { return e.Cause.Error() }
func problem(code string, err error) error { return &DataProblem{code, err} }
func DataProblemCode(err error) string {
	var p *DataProblem
	if errors.As(err, &p) {
		return p.Code
	}
	return "storage"
}

type NativeDataStart struct {
	UUID, Internal, Notice string
	Restart                bool
}

type bootCardState struct {
	note                      string
	noteErr                   error
	request, attempt, control map[string]string
	action                    byte
	tried, noteTried          bool
}

func (s bootCardState) pending() bool {
	return s.tried || s.request != nil || s.action == 'M' || s.action == 'S'
}
func readBootStateDir(dir string) (state bootCardState, err error) {
	raw, e := os.ReadFile(filepath.Join(dir, DatacardFile))
	if e == nil {
		state.note = strings.ToLower(parseTest(raw)["datacard"])
		if _, e := cardPartitionName(state.note); e != nil {
			state.noteErr = problem("note", errors.New("the eMMC data card note is incomplete"))
		}
	} else if !errors.Is(e, os.ErrNotExist) {
		state.noteErr = e
	}
	raw, e = os.ReadFile(filepath.Join(dir, dataRepairFile))
	if e == nil {
		state.request = parseTest(raw)
	} else if !errors.Is(e, os.ErrNotExist) {
		return state, e
	}
	for name, dst := range map[string]*bool{dataRepairTried: &state.tried, dataNoteTried: &state.noteTried} {
		raw, e := os.ReadFile(filepath.Join(dir, name))
		*dst = e == nil
		if e == nil && name == dataRepairTried {
			state.attempt = parseTest(raw)
		}
		if e != nil && !errors.Is(e, os.ErrNotExist) {
			return state, e
		}
	}
	state.action, state.control, err = readDataBoot(dir)
	return
}
func (c *Config) readBootCardState(boot Part) (state bootCardState, err error) {
	err = c.fsops().mount(c, c.EmmcDev, spanOf(boot), "vfat", false, func(dir string) error {
		var e error
		state, e = readBootStateDir(dir)
		return e
	})
	return
}

// Finish/update must record the target before the first table write. This
// distinguishes an interrupted first assignment (ordinary primary, torn backup)
// from an ordinary internal install with one bad copy. A stopped operation opens
// writable recovery; only an explicit SD retry completes it.
func (c *Config) armDataChoice(boot Part, cid, uuid string) error {
	if _, err := cardPartitionName(uuid); err != nil {
		return err
	}
	return c.fsops().mount(c, c.EmmcDev, spanOf(boot), "vfat", true, func(dir string) error {
		if err := writeBootFile(dir, dataRepairTried, "emmc_cid="+cid+"\ndatacard="+uuid+"\nattempts=1\n"); err != nil {
			return err
		}
		return writeDataBoot(dir, 'S', cid, uuid)
	})
}

func clearCardAttempts(dir string) error {
	// Reset selectors before discarding the retry target and counter. A cut
	// then leaves a retryable request, never a spent boot with no retry record.
	if err := writeDataBoot(dir, 'I', "", ""); err != nil {
		return err
	}
	if err := writeDataStop(dir, 'I', ""); err != nil {
		return err
	}
	// Keep the attempt (target and counter) until every other cleanup is done.
	for _, name := range []string{dataRepairFile, dataNoteTried, dataRepairTried} {
		if err := removeBootFile(dir, name); err != nil {
			return err
		}
	}
	return nil
}
func (c *Config) clearCardAttempts(boot Part) error {
	return c.fsops().mount(c, c.EmmcDev, spanOf(boot), "vfat", true, clearCardAttempts)
}

func (c *Config) NativeDataGuard(want string, recovery bool) (result NativeDataStart, err error) {
	info, err := c.Emmc()
	if err != nil {
		return result, problem("storage", err)
	}
	disk, err := OpenDisk(c.EmmcDev, false, c.Direct)
	if err != nil {
		return result, problem("storage", err)
	}
	policy, pe := ReadDataPolicy(disk)
	disk.Close()
	if pe != nil && !errors.Is(pe, errSingleTable) {
		return result, problem("gpt", pe)
	}
	state, err := c.readBootCardState(policy.Boot)
	if err != nil {
		return result, problem("note", err)
	}
	changed, err := c.scrubForeignData(info, policy.Boot, state)
	if err != nil {
		return result, problem("maintenance", err)
	}
	if changed {
		state, err = c.readBootCardState(policy.Boot)
		if err != nil {
			return result, problem("note", err)
		}
		if !recovery && strings.Contains(c.cmdline(), " androidboot.datacard_maintenance=1 ") {
			result.Restart, result.Notice = true, "clone"
			return result, nil
		}
	}
	// FN/recovery.txt can enter recovery before the boot script consumes a stop.
	if recovery {
		if e := c.consumeDataStop(info, policy.Boot); e != nil {
			return result, problem("note", e)
		}
	}
	want = strings.ToLower(strings.TrimSpace(want))
	if want != "" {
		if _, err := cardPartitionName(want); err != nil {
			return result, problem("note", err)
		}
	}
	maintenance := !recovery && strings.Contains(c.cmdline(), " androidboot.datacard_maintenance=1 ")
	if maintenance {
		req := state.request
		target := req["datacard"]
		_, ue := cardPartitionName(target)
		if req == nil {
			return result, problem("maintenance", errors.New("the data card repair was already tried; open recovery or start from the system SD card"))
		}
		if ue != nil || req["emmc_cid"] != info.CID || (policy.UUID != "" && policy.UUID != target) {
			return result, problem("conflict", errors.New("the data card repair request does not match this console and card"))
		}
		count, ce := dataAttempt(req)
		spent, se := dataAttempt(state.attempt)
		if ce != nil || se != nil || count < spent || count > maxDataAttempts {
			return result, problem("maintenance", errors.New("two repair attempts were used; start from the andr36oid SD card and open eMMC Installation"))
		}
		// U-Boot spent the pre-created boot request before this kernel.
		// No GPT write is permitted on insufficient power.
		if err := c.powerOK(); err != nil {
			return result, problem("power", err)
		}
		if err := c.Lock(info.CID, true); err != nil {
			return result, problem("maintenance", err)
		}
		defer func() {
			if le := c.Lock(info.CID, false); err == nil && le != nil {
				err = problem("maintenance", le)
			}
		}()
		// Consume before the GPT operation. Failure and a second invocation
		// cannot repeat it, including while the same kernel is still running.
		err = c.fsops().mount(c, c.EmmcDev, spanOf(policy.Boot), "vfat", true, func(dir string) error {
			if err := os.Rename(filepath.Join(dir, dataRepairFile), filepath.Join(dir, dataRepairTried)); err != nil {
				return err
			}
			return syncDir(dir)
		})
		if err != nil {
			return result, problem("maintenance", err)
		}
		disk, err = OpenDisk(c.EmmcDev, true, c.Direct)
		if err != nil {
			return result, problem("maintenance", err)
		}
		err = ProtectDataCard(disk, target)
		disk.Close()
		if err != nil {
			return result, problem("maintenance", err)
		}
		p, _ := NewProgress("", "datacard-protect")
		if err := c.writeDatacardFile(p, policy.Boot, target); err != nil {
			return result, problem("maintenance", err)
		}
		if err := c.clearCardAttempts(policy.Boot); err != nil {
			return result, problem("maintenance", err)
		}
		result.Restart, result.Notice = true, "protect"
		return result, nil
	}
	// Recovery must stay available even when an attempt failed. It never
	// publishes the internal backup in response to a card repair record.
	if state.pending() {
		if !recovery {
			return result, problem("maintenance", errors.New("data card repair did not finish; open recovery or start from the system SD card"))
		}
		if policy.UUID != "" {
			result.UUID = policy.UUID
			return result, nil
		}
		if state.note != "" {
			result.UUID = state.note
			return result, nil
		}
		for _, record := range []map[string]string{state.attempt, state.request} {
			if record["emmc_cid"] == info.CID {
				if _, e := cardPartitionName(record["datacard"]); e == nil {
					result.UUID = record["datacard"]
					return result, nil
				}
			}
		}
		return result, problem("maintenance", errors.New("data card repair did not finish; internal data was not selected"))
	}
	if state.noteErr != nil {
		return result, problem("note", state.noteErr)
	}
	if policy.UUID != "" {
		if want == policy.UUID {
			result.UUID = policy.UUID
			if state.noteTried && !recovery {
				if err := c.clearCardAttempts(policy.Boot); err != nil {
					return result, problem("note", err)
				}
			}
			return result, nil
		}
		if recovery {
			result.UUID = policy.UUID
			return result, nil
		}
		if state.noteTried {
			return result, problem("note-retry", errors.New("the restored data card note was not read at restart; open recovery or start from the system SD card"))
		}
		// Covers both a lost note and an interrupted card replacement. The
		// valid backup's newer card is authoritative; repair the note once.
		err = c.fsops().mount(c, c.EmmcDev, spanOf(policy.Boot), "vfat", true, func(dir string) error {
			if err := writeBootFile(dir, dataNoteTried, "datacard="+policy.UUID+"\n"); err != nil {
				return err
			}
			return writeBootFile(dir, DatacardFile, "datacard="+policy.UUID+"\n")
		})
		if err != nil {
			return result, problem("note", err)
		}
		result.Restart, result.Notice = true, "note"
		return result, nil
	}
	// M3: a valid ordinary copy is sufficient only with readable BOOT and no
	// card note, boot argument or pending/consumed repair record.
	if want == "" {
		want = state.note
	}
	if want == "" {
		if state.noteTried {
			return result, problem("note-retry", errors.New("data card note repair did not finish"))
		}
		result.Internal = fmt.Sprintf("%sp%d", c.EmmcDev, policy.Userdata.Num)
		return result, nil
	}
	if recovery {
		result.UUID = want
		return result, nil
	}
	err = c.fsops().mount(c, c.EmmcDev, spanOf(policy.Boot), "vfat", true, func(dir string) error {
		return prepareDataAttempt(dir, info.CID, want, 1)
	})
	if err != nil {
		return result, problem("maintenance", err)
	}
	result.Restart, result.Notice = true, "migrate"
	return result, nil
}

// LocateNativeEmmc updates the default paths after sysfs has named the MMC
// devices. It never treats an SD slot, USB disk or an unmarked MMC as the eMMC.
func (c *Config) LocateNativeEmmc(sysBlock, devBlock string) error {
	entries, err := os.ReadDir(sysBlock)
	if err != nil {
		return err
	}
	found := ""
	for _, e := range entries {
		name := e.Name()
		if !regexp.MustCompile(`^mmcblk[0-9]+$`).MatchString(name) {
			continue
		}
		path, err := filepath.EvalSymlinks(filepath.Join(sysBlock, name))
		if err != nil {
			continue
		}
		if strings.Contains(path, "/ff370000.dwmmc/") {
			c.SDSys, c.SDDev = filepath.Join(sysBlock, name), filepath.Join(devBlock, name)
		}
		if strings.Contains(path, "/ff380000.dwmmc/") {
			c.SD2Sys, c.SD2Dev = filepath.Join(sysBlock, name), filepath.Join(devBlock, name)
		}
		if !strings.Contains(path, "/ff390000.dwmmc/") {
			continue
		}
		if found != "" {
			return errors.New("more than one built-in eMMC")
		}
		found = name
	}
	if found == "" {
		return errors.New("built-in eMMC not found")
	}
	c.EmmcSys, c.EmmcDev = filepath.Join(sysBlock, found), filepath.Join(devBlock, found)
	return nil
}
