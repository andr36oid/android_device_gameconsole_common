package emmc

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
)

// DatacardDetect is read-only. Old cards prove ownership with the installer's
// per-CID records on their userdata; new cards carry the CID on BOOT as well.
// An unrelated card or two matching cards are never selected automatically.
func (c *Config) DatacardDetect() (map[string]any, error) {
	no := func(why string) (map[string]any, error) { return map[string]any{"offer": false, "why": why}, nil }
	if c.BootedFrom() != "emmc" {
		return no("not started from the eMMC")
	}
	if strings.Contains(c.cmdline(), " androidboot.datacard=") {
		return no("already using the data card")
	}
	info, err := c.Emmc()
	if err != nil {
		return nil, err
	}
	e, err := OpenDisk(c.EmmcDev, false, c.Direct)
	if err != nil {
		return nil, err
	}
	policy, err := ReadDataPolicy(e)
	e.Close()
	if err != nil && !errors.Is(err, errSingleTable) {
		return nil, err
	}
	if policy.UUID != "" {
		return no("the eMMC already has a protected data card")
	}
	intent, err := c.readInternalChoice(policy.Boot)
	if err != nil {
		return nil, err
	}
	if intent == internalChoice(info.CID, policy.Userdata) {
		return no("the user chose to keep the data on the eMMC")
	}
	var matches []string
	for _, dev := range []string{c.SDDev, c.SD2Dev} {
		if dev == c.EmmcDev {
			continue
		}
		uuid, err := c.ownedDataCard(dev, info.CID)
		if err != nil || uuid == "" {
			continue
		}
		matches = append(matches, uuid)
	}
	if len(matches) != 1 {
		return no("no unique data card of this console is inserted")
	}
	return map[string]any{"offer": true, "uuid": matches[0], "cid": info.CID}, nil
}

func (c *Config) ownedDataCard(dev, cid string) (string, error) {
	card, err := OpenDisk(dev, false, c.Direct)
	if err != nil {
		return "", err
	}
	parts, err := ReadGPT(card)
	card.Close()
	if err != nil {
		return "", err
	}
	boot, bok := Find(parts, "BOOT")
	ud, uok := Find(parts, "userdata")
	if !bok || !uok || isCardPartition(ud.Name) {
		return "", errors.New("not a data card layout")
	}
	var marker map[string]string
	err = c.fsops().mount(c, dev, spanOf(boot), "vfat", false, func(dir string) error {
		raw, err := os.ReadFile(filepath.Join(dir, DatacardMarker))
		if err != nil {
			return err
		}
		marker = parseTest(raw)
		return nil
	})
	if err != nil {
		return "", err
	}
	uuid := ud.PartUUID()
	if owner := marker["emmc_cid"]; owner != "" {
		if marker["datacard_ready"] == "0" {
			return "", errors.New("the data card setup is not finished")
		}
		if owner != cid || marker["datacard"] != uuid {
			return "", errors.New("data card belongs to another console")
		}
		return uuid, nil
	}
	// A legacy marker has no owner. Look only; no journal replay, repairs or
	// writable mount are permitted merely to offer the user's old data again.
	var owned bool
	var last error
	for _, fs := range []string{"f2fs", "ext4"} {
		err = c.fsops().mount(c, dev, spanOf(ud), fs, false, func(dir string) error {
			st, err := readState(filepath.Join(dir, "misc/andr36oid-emmcinstall/state-"+cid+".json"))
			if err != nil {
				return err
			}
			if st == nil {
				st, err = readState(filepath.Join(dir, "misc/andr36oid-emmcinstall/state.json"))
				if err != nil {
					return err
				}
			}
			owned = st != nil && st.CID == cid && st.Step3 == "done" && st.Datacard != nil && st.Datacard.UUID == uuid
			return nil
		})
		if err == nil {
			break
		}
		last = err
	}
	if !owned {
		return "", fmt.Errorf("legacy card ownership not confirmed: %v", last)
	}
	return uuid, nil
}

// DatacardRelink preserves both filesystems. Only BOOT is written here; its
// native maintenance start renames the GPT entry before any /data mount.
func (c *Config) DatacardRelink(p *Progress, uuid string) error {
	check, err := c.DatacardDetect()
	if err != nil {
		return err
	}
	if check["offer"] != true || check["uuid"] != uuid {
		return errors.New("the data card changed; check it again")
	}
	e, err := OpenDisk(c.EmmcDev, false, c.Direct)
	if err != nil {
		return err
	}
	policy, err := ReadDataPolicy(e)
	e.Close()
	if err != nil && !errors.Is(err, errSingleTable) {
		return err
	}
	// Reserve the choice before changing the live note, and use the same
	// fixed-size boot request as first migration and the recovery retry.
	if err := c.fsops().mount(c, c.EmmcDev, spanOf(policy.Boot), "vfat", true, func(dir string) error {
		return prepareDataAttempt(dir, check["cid"].(string), uuid, 1)
	}); err != nil {
		return err
	}
	return c.writeDatacardFile(p, policy.Boot, uuid)
}

const internalChoiceFile = "datacard-internal.txt"

func internalChoice(cid string, data Part) string {
	return "emmc_cid=" + cid + "\nuserdata=" + data.PartUUID() + "\n"
}
func (c *Config) readInternalChoice(boot Part) (text string, err error) {
	err = c.fsops().mount(c, c.EmmcDev, spanOf(boot), "vfat", false, func(dir string) error {
		raw, e := os.ReadFile(filepath.Join(dir, internalChoiceFile))
		if errors.Is(e, os.ErrNotExist) {
			return nil
		}
		text = string(raw)
		return e
	})
	return
}
func (c *Config) writeInternalChoice(boot Part, text string) error {
	return c.fsops().mount(c, c.EmmcDev, spanOf(boot), "vfat", true, func(dir string) error {
		if err := writeBootFile(dir, internalChoiceFile, text); err != nil {
			return err
		}
		// Callers proved an ordinary internal partition or just installed one.
		// A copied SD BOOT must not reintroduce an older card assignment.
		if err := removeBootFile(dir, DatacardFile); err != nil {
			return err
		}
		return clearCardAttempts(dir)
	})
}

// This remembers a choice without touching either userdata filesystem.
func (c *Config) DatacardKeepInternal(uuid string) error {
	check, err := c.DatacardDetect()
	if err != nil {
		return err
	}
	if check["offer"] != true || check["uuid"] != uuid {
		return errors.New("the data card changed; check it again")
	}
	d, err := OpenDisk(c.EmmcDev, false, c.Direct)
	if err != nil {
		return err
	}
	defer d.Close()
	policy, err := ReadDataPolicy(d)
	if err != nil && !errors.Is(err, errSingleTable) {
		return err
	}
	return c.writeInternalChoice(policy.Boot, internalChoice(check["cid"].(string), policy.Userdata))
}
