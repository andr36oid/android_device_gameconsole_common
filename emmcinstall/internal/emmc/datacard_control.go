package emmc

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
)

// Linux creates exactly one sector. U-Boot may change its first byte only,
// writing the same 512 bytes back to this existing file, never creating/growing.
const dataBootFile = "datacard-boot.txt"
const dataStopFile = "datacard-stop.txt"
const dataBootBytes = 512
const maxDataAttempts = 2

func writeDataRecord(dir, name string, action byte, cid, uuid string) error {
	text := fmt.Sprintf("%c\nemmc_cid=%s\ndatacard=%s\n", action, cid, uuid)
	if len(text) >= dataBootBytes {
		return errors.New("data card boot record too long")
	}
	text += strings.Repeat(" ", dataBootBytes-len(text)-1) + "\n"
	return writeBootFile(dir, name, text)
}

func readDataRecord(dir, name, allowed string) (byte, map[string]string, error) {
	raw, e := os.ReadFile(filepath.Join(dir, name))
	if errors.Is(e, os.ErrNotExist) {
		return 0, nil, nil
	}
	if e != nil {
		return 0, nil, e
	}
	if len(raw) != dataBootBytes || !strings.ContainsRune(allowed, rune(raw[0])) {
		return 0, nil, errors.New("data card boot record is incomplete")
	}
	return raw[0], parseTest(raw[2:]), nil
}

// Stop selection is separate from assignment intent. Consuming a recovery
// request must never consume the last proof that internal data is forbidden.
func writeDataBoot(dir string, action byte, cid, uuid string) error {
	if err := writeDataRecord(dir, dataBootFile, action, cid, uuid); err != nil {
		return err
	}
	_, _, err := readDataStop(dir)
	if _, e := os.Stat(filepath.Join(dir, dataStopFile)); errors.Is(e, os.ErrNotExist) || err != nil {
		return writeDataStop(dir, 'I', "")
	}
	return nil
}
func readDataBoot(dir string) (byte, map[string]string, error) {
	return readDataRecord(dir, dataBootFile, "IMS")
}
func writeDataStop(dir string, action byte, cid string) error {
	return writeDataRecord(dir, dataStopFile, action, cid, "")
}
func readDataStop(dir string) (byte, map[string]string, error) {
	return readDataRecord(dir, dataStopFile, "IR")
}
func (c *Config) consumeDataStop(info *EmmcInfo, boot Part) error {
	var action byte
	err := c.fsops().mount(c, c.EmmcDev, spanOf(boot), "vfat", false, func(dir string) error { var e error; action, _, e = readDataStop(dir); return e })
	if err != nil || action != 'R' {
		return err
	}
	return c.withDataBootWrite(info, boot, func(dir string) error { return writeDataStop(dir, 'I', "") })
}

func foreignDataCID(record map[string]string, cid string) bool {
	other := strings.ToLower(record["emmc_cid"])
	return regexp.MustCompile(`^[0-9a-f]{32}$`).MatchString(other) && other != cid
}
func dataAttempt(record map[string]string) (int, error) {
	if record == nil {
		return 0, nil
	}
	if record["attempts"] == "" {
		return 1, nil
	} // requests made before the counter
	n, e := strconv.Atoi(record["attempts"])
	if e != nil || n < 1 || n > maxDataAttempts {
		return 0, errors.New("data card repair counter is incomplete; start from the andr36oid SD card and open eMMC Installation")
	}
	return n, nil
}
func prepareDataAttempt(dir, cid, uuid string, n int) error {
	if n < 1 || n > maxDataAttempts {
		return errors.New("two repair attempts were used; start from the andr36oid SD card and open eMMC Installation")
	}
	if _, e := cardPartitionName(uuid); e != nil {
		return e
	}
	text := fmt.Sprintf("emmc_cid=%s\ndatacard=%s\nattempts=%d\n", cid, uuid, n)
	// Reservation first: a cut before the boot request cannot lose card intent
	// or let an interrupted second attempt be offered as a fresh first attempt.
	if e := writeBootFile(dir, dataRepairTried, text); e != nil {
		return e
	}
	if e := writeBootFile(dir, dataRepairFile, text); e != nil {
		return e
	}
	if err := writeDataBoot(dir, 'M', cid, uuid); err != nil {
		return err
	}
	// The operator is already in recovery; do not send the armed retry back there.
	return writeDataStop(dir, 'I', "")
}

// Only BOOT is written here, even in the read-only maintenance kernel. This
// permits a low-battery refusal to reach recovery without writing the GPT.
func (c *Config) withDataBootWrite(info *EmmcInfo, boot Part, fn func(string) error) (err error) {
	readonly := strings.Contains(c.cmdline(), " dw_mmc_rockchip.builtin_emmc=1 ") && !strings.Contains(c.cmdline(), " dw_mmc_rockchip.builtin_emmc=system ")
	if readonly {
		if e := c.Lock(info.CID, true); e != nil {
			return e
		}
		defer func() { err = errors.Join(err, c.Lock(info.CID, false)) }()
	}
	return c.fsops().mount(c, c.EmmcDev, spanOf(boot), "vfat", true, fn)
}

// A recovery stop can have an invalid data marker. Locate BOOT from valid GPT
// headers without requiring a usable data partition. No guessing from damaged
// tables: if neither header identifies BOOT, the caller powers off.
func (c *Config) recoveryBootPart() (Part, error) {
	d, e := OpenDisk(c.EmmcDev, false, c.Direct)
	if e != nil {
		return Part{}, e
	}
	defer d.Close()
	var found Part
	for _, backup := range []bool{false, true} {
		table, e := readTableCopy(d, backup)
		if e != nil {
			continue
		}
		boot, ok := Find(table.parts, "BOOT")
		if !ok || boot.Num != 1 || boot.First < LoaderEnd {
			return Part{}, errors.New("the eMMC BOOT partition could not be confirmed")
		}
		if found.Num != 0 && found != boot {
			return Part{}, errors.New("the BOOT partition copies disagree")
		}
		found = boot
	}
	if found.Num == 0 {
		return Part{}, errors.New("no readable BOOT partition; start from the andr36oid SD card")
	}
	return found, nil
}
func (c *Config) ArmDataRecovery() error {
	info, e := c.Emmc()
	if e != nil {
		return e
	}
	boot, e := c.recoveryBootPart()
	if e != nil {
		return e
	}
	return c.withDataBootWrite(info, boot, func(dir string) error { return writeDataStop(dir, 'R', info.CID) })
}

// A raw clone must not inherit another console's unfinished operation. Remove
// only records with a complete, different CID. Missing/corrupt ownership is not
// permission to discard an assignment. Recheck inside the shared BOOT lock.
func (c *Config) scrubForeignData(info *EmmcInfo, boot Part, state bootCardState) (bool, error) {
	if !foreignDataCID(state.request, info.CID) && !foreignDataCID(state.attempt, info.CID) && !foreignDataCID(state.control, info.CID) {
		return false, nil
	}
	changed := false
	e := c.withDataBootWrite(info, boot, func(dir string) error {
		for _, name := range []string{dataRepairFile, dataRepairTried} {
			raw, e := os.ReadFile(filepath.Join(dir, name))
			if errors.Is(e, os.ErrNotExist) {
				continue
			}
			if e != nil {
				return e
			}
			if foreignDataCID(parseTest(raw), info.CID) {
				if e := removeBootFile(dir, name); e != nil {
					return e
				}
				changed = true
			}
		}
		_, record, e := readDataBoot(dir)
		if e != nil {
			return e
		}
		if foreignDataCID(record, info.CID) {
			if e := writeDataBoot(dir, 'I', "", ""); e != nil {
				return e
			}
			changed = true
		}
		return nil
	})
	return changed, e
}

// Recovery reserves at most one extra attempt. It never changes the GPT here.
type DataRepairRecovery struct {
	Pending  bool   `json:"pending"`
	Retry    bool   `json:"retry"`
	Attempts int    `json:"attempts"`
	Message  string `json:"message"`
}

func recoveryDataState(info *EmmcInfo, policy DataPolicy, state bootCardState, power Power) (DataRepairRecovery, string) {
	out := DataRepairRecovery{Pending: state.pending()}
	if !out.Pending {
		return out, ""
	}
	final := "Start from the andr36oid SD card and open eMMC Installation. Your data was not touched."
	out.Message = final
	target := ""
	for _, record := range []map[string]string{state.attempt, state.request} {
		if record == nil {
			continue
		}
		if record["emmc_cid"] != info.CID {
			return out, ""
		}
		n, e := dataAttempt(record)
		if e != nil {
			return out, ""
		}
		out.Attempts = max(out.Attempts, n)
		uuid := record["datacard"]
		if _, e := cardPartitionName(uuid); e != nil {
			return out, ""
		}
		if target != "" && target != uuid {
			return out, ""
		}
		target = uuid
	}
	if target == "" || (policy.UUID != "" && policy.UUID != target) {
		return out, ""
	}
	if state.action == 'M' {
		out.Message = "One more repair attempt is ready. Choose Reboot system now."
		if !power.Charger && power.Capacity < 60 {
			out.Message = "Connect the charger or charge to 60 percent before choosing Reboot system now."
		}
		return out, ""
	}
	if out.Attempts >= maxDataAttempts {
		out.Message = "Two repair attempts were used. " + final
		return out, ""
	}
	if !power.Charger && power.Capacity < 60 {
		out.Message = "Connect the charger or charge to 60 percent, then choose Refresh."
		return out, ""
	}
	out.Retry = true
	out.Message = "Choose Retry data card repair, then Reboot system now."
	return out, target
}
func (c *Config) DataRepairStatus() (DataRepairRecovery, error) {
	info, e := c.Emmc()
	if e != nil {
		return DataRepairRecovery{}, e
	}
	d, e := OpenDisk(c.EmmcDev, false, c.Direct)
	if e != nil {
		return DataRepairRecovery{}, e
	}
	policy, e := ReadDataPolicy(d)
	d.Close()
	if e != nil && !errors.Is(e, errSingleTable) {
		return DataRepairRecovery{}, e
	}
	state, e := c.readBootCardState(policy.Boot)
	if e != nil {
		return DataRepairRecovery{}, e
	}
	changed, e := c.scrubForeignData(info, policy.Boot, state)
	if e != nil {
		return DataRepairRecovery{}, e
	}
	if changed {
		state, e = c.readBootCardState(policy.Boot)
		if e != nil {
			return DataRepairRecovery{}, e
		}
	}
	out, _ := recoveryDataState(info, policy, state, c.Battery())
	return out, nil
}
func (c *Config) RetryDataCard(cid string) error {
	info, e := c.Emmc()
	if e != nil {
		return e
	}
	if cid != info.CID {
		return errors.New("this is another console; check it again")
	}
	if c.BootedFrom() != "emmc" {
		return errors.New("start recovery on the eMMC to retry the card repair")
	}
	d, e := OpenDisk(c.EmmcDev, false, c.Direct)
	if e != nil {
		return e
	}
	policy, e := ReadDataPolicy(d)
	d.Close()
	if e != nil && !errors.Is(e, errSingleTable) {
		return e
	}
	// Validation, reservation and write all occur under the same BOOT lock.
	return c.withDataBootWrite(info, policy.Boot, func(dir string) error {
		state, e := readBootStateDir(dir)
		if e != nil {
			return e
		}
		status, target := recoveryDataState(info, policy, state, c.Battery())
		if !status.Retry {
			return errors.New(status.Message)
		}
		return prepareDataAttempt(dir, info.CID, target, status.Attempts+1)
	})
}
