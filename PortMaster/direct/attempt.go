package main

import (
	"bytes"
	"crypto/rand"
	_ "embed"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"syscall"
	"time"
)

//go:embed assets/attempt-causes.json
var attemptCauses []byte

type causeInfo struct {
	Step int    `json:"step"`
	Text string `json:"text"`
}
type causeTable struct {
	Format int                  `json:"format"`
	Steps  []string             `json:"steps"`
	Causes map[string]causeInfo `json:"causes"`
}
type attemptStep struct {
	Number        int    `json:"number"`
	Name          string `json:"name"`
	StartMS       int64  `json:"start_ms"`
	EndMS         int64  `json:"end_ms"`
	Result        string `json:"result"`
	ActiveStartMS int64  `json:"active_start_ms,omitempty"`
	WorkMS        int64  `json:"work_ms"`
}
type startAttempt struct {
	Format        int           `json:"format"`
	Kind          string        `json:"kind,omitempty"`
	ID            string        `json:"id"`
	Boot          string        `json:"boot"`
	Container     string        `json:"container"`
	Name          string        `json:"name"`
	Trigger       string        `json:"trigger"`
	Started       string        `json:"started"`
	StartMS       int64         `json:"start_ms"`
	EndMS         int64         `json:"end_ms"`
	RunningMS     int64         `json:"running_ms"`
	Steps         []attemptStep `json:"steps"`
	FailingStep   int           `json:"failing_step"`
	Cause         string        `json:"cause"`
	CauseText     string        `json:"cause_text"`
	Outcome       string        `json:"outcome"`
	Action        string        `json:"action"`
	EndedBy       string        `json:"ended_by"`
	Notes         []string      `json:"notes"`
	Raw           []string      `json:"raw"`
	Reconstructed bool          `json:"reconstructed,omitempty"`
}

func uptimeMS() int64 {
	b, e := os.ReadFile("/proc/uptime")
	if e != nil {
		return 0
	}
	f := strings.Fields(string(b))
	if len(f) == 0 {
		return 0
	}
	v, _ := strconv.ParseFloat(f[0], 64)
	return int64(v * 1000)
}
func attemptBoot() string {
	b, _ := os.ReadFile("/proc/sys/kernel/random/boot_id")
	return strings.TrimSpace(string(b))
}
func validAttemptID(s string) bool {
	if len(s) != 32 {
		return false
	}
	_, e := hex.DecodeString(s)
	return e == nil
}
func attemptTable() causeTable { var t causeTable; json.Unmarshal(attemptCauses, &t); return t }
func attemptWrite(path string, a startAttempt) error {
	data, e := json.Marshal(a)
	if e != nil {
		return e
	}
	data = append(data, '\n')
	f, e := os.CreateTemp(filepath.Dir(path), ".attempt-")
	if e != nil {
		return e
	}
	tmp := f.Name()
	defer os.Remove(tmp)
	if e = f.Chmod(0644); e == nil {
		_, e = f.Write(data)
	}
	if e == nil {
		e = f.Sync()
	}
	if closeErr := f.Close(); e == nil {
		e = closeErr
	}
	if e != nil {
		return e
	}
	if e = os.Rename(tmp, path); e != nil {
		return e
	}
	dir, e := os.Open(filepath.Dir(path))
	if e != nil {
		return e
	}
	defer dir.Close()
	return dir.Sync()
}
func attemptCommand(args []string) error {
	if len(args) < 2 {
		return errors.New("attempt COMMAND STATE ...")
	}
	cmd, state := args[0], args[1]
	dir := filepath.Join(state, "attempts")
	if e := os.MkdirAll(dir, 0755); e != nil {
		return e
	}
	os.Chmod(dir, 0755)
	lock, e := os.OpenFile(filepath.Join(dir, ".lock"), os.O_CREATE|os.O_RDWR, 0600)
	if e != nil {
		return e
	}
	defer lock.Close()
	if e = syscall.Flock(int(lock.Fd()), syscall.LOCK_EX); e != nil {
		return e
	}
	defer syscall.Flock(int(lock.Fd()), syscall.LOCK_UN)
	var a startAttempt
	var id string
	if cmd == "begin" {
		if len(args) != 5 {
			return errors.New("attempt begin STATE CONTAINER NAME TRIGGER")
		}
		b := make([]byte, 16)
		if _, e = rand.Read(b); e != nil {
			return e
		}
		id = hex.EncodeToString(b)
		a = startAttempt{Format: 1, ID: id, Boot: attemptBoot(), Container: args[2], Name: args[3], Trigger: args[4], Started: time.Now().UTC().Format(time.RFC3339Nano), StartMS: uptimeMS(), Outcome: "starting", Steps: []attemptStep{}, Notes: []string{}, Raw: []string{}}
	} else if cmd == "import" {
		if len(args) != 3 {
			return errors.New("attempt import STATE FILE")
		}
		b, e := os.ReadFile(args[2])
		if e != nil {
			return e
		}
		if len(b) > 32768 {
			return errors.New("attempt import size")
		}
		if e = json.Unmarshal(b, &a); e != nil {
			return e
		}
		id = a.ID
		if !a.Reconstructed || a.Format != 1 {
			return errors.New("attempt import provenance")
		}
	} else {
		if len(args) < 3 || !validAttemptID(args[2]) {
			return errors.New("attempt identity")
		}
		id = args[2]
		path := filepath.Join(dir, id+".json")
		b, e := os.ReadFile(path)
		if e != nil {
			return e
		}
		if len(b) > 32768 {
			return errors.New("attempt size")
		}
		if e = json.Unmarshal(b, &a); e != nil {
			return e
		}
		if a.Boot != attemptBoot() {
			return errors.New("attempt belongs to another boot")
		}
		now := uptimeMS()
		table := attemptTable()
		switch cmd {
		case "adopt":
			if a.Outcome != "starting" {
				return errors.New("attempt ended")
			}
			fmt.Println(id)
			return nil
		case "kind":
			if len(args) != 4 || (args[3] != "background" && args[3] != "fullscreen") {
				return errors.New("attempt kind")
			}
			a.Kind = args[3]
		case "step":
			if len(args) == 7 {
				at, e := strconv.ParseInt(args[6], 10, 64)
				if e != nil || at < a.StartMS || at > now+100 {
					return errors.New("attempt timestamp")
				}
				now = at
			}
			if len(args) != 6 && len(args) != 7 {
				return errors.New("attempt step STATE ID NUMBER EDGE RESULT")
			}
			n, e := strconv.Atoi(args[3])
			if e != nil || n < 1 || n > 7 {
				return errors.New("attempt step")
			}
			at := -1
			for i := range a.Steps {
				if a.Steps[i].Number == n {
					at = i
					break
				}
			}
			if at < 0 {
				a.Steps = append(a.Steps, attemptStep{Number: n, Name: table.Steps[n-1], StartMS: now, ActiveStartMS: now, Result: "starting"})
				at = len(a.Steps) - 1
			}
			if args[4] == "end" {
				if args[5] == "pending" {
					a.Steps[at].Result = "pending"
					break
				}
				if a.Steps[at].ActiveStartMS != 0 {
					a.Steps[at].WorkMS += now - a.Steps[at].ActiveStartMS
					a.Steps[at].ActiveStartMS = 0
					a.Steps[at].EndMS = now
					a.Steps[at].Result = args[5]
				}
			} else if args[4] == "begin" {
				if a.Steps[at].ActiveStartMS == 0 {
					a.Steps[at].ActiveStartMS = now
					a.Steps[at].EndMS = 0
					a.Steps[at].Result = "starting"
				}
			} else {
				return errors.New("attempt edge")
			}
		case "fail":
			if len(args) != 4 {
				return errors.New("attempt fail STATE ID CAUSE")
			}
			if a.Cause == "" {
				code := args[3]
				c, ok := table.Causes[code]
				if !ok {
					c = table.Causes["unknown"]
				}
				a.Cause = code
				a.CauseText = c.Text
				a.FailingStep = c.Step
				at := -1
				for i := range a.Steps {
					if a.Steps[i].Number == c.Step {
						at = i
						break
					}
				}
				if at < 0 {
					a.Steps = append(a.Steps, attemptStep{Number: c.Step, Name: table.Steps[c.Step-1], StartMS: now})
					at = len(a.Steps) - 1
				}
				s := &a.Steps[at]
				if s.ActiveStartMS != 0 {
					s.WorkMS += now - s.ActiveStartMS
					s.ActiveStartMS = 0
				}
				s.EndMS = now
				s.Result = "failed"
			}
		case "note":
			if len(args) != 4 {
				return errors.New("attempt note STATE ID TEXT")
			}
			if len(a.Notes) < 12 {
				a.Notes = append(a.Notes, args[3])
			}
		case "running":
			a.Outcome = "running"
			a.RunningMS = now
		case "end":
			if len(args) != 6 && len(args) != 7 {
				return errors.New("attempt end STATE ID OUTCOME ACTION ENDED_BY [LOG]")
			}
			a.Outcome = args[3]
			a.Action = args[4]
			a.EndedBy = args[5]
			a.EndMS = now
			a.Raw = nil
			logName := "subsystem.log"
			if len(args) == 7 {
				if strings.HasPrefix(args[6], "background:") {
					bgID := strings.TrimPrefix(args[6], "background:")
					if bgID == "" || len(bgID) > 64 || strings.Trim(bgID, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-") != "" {
						return errors.New("attempt background log")
					}
					base := os.Getenv("A36_CONTAINER_HOME")
					if base == "" {
						base = "/data/misc/andr36oid-containers"
					}
					logName = filepath.Join(base, "containers", bgID, "run/console.log")
				} else {
					if args[6] != "boot.log" && args[6] != "subsystem.log" {
						return errors.New("attempt log")
					}
					logName = args[6]
				}
			}
			rawPath := logName
			if !filepath.IsAbs(rawPath) {
				rawPath = filepath.Join(state, logName)
			}
			if raw, e := attemptRawTail(rawPath); e == nil {
				if logName == "subsystem.log" || a.Kind == "background" {
					marker := []byte("start attempt " + id + "\n")
					if at := bytes.LastIndex(raw, marker); at >= 0 {
						raw = raw[at+len(marker):]
					} else {
						raw = nil
					}
				}
				var lines []string
				if text := strings.TrimSpace(string(raw)); text != "" {
					lines = strings.Split(text, "\n")
				}
				if len(lines) > 20 {
					lines = lines[len(lines)-20:]
				}
				for _, line := range lines {
					if len(line) > 512 {
						line = line[:512]
					}
					a.Raw = append(a.Raw, line)
				}
			}
		default:
			return errors.New("attempt command")
		}
	}
	if !validAttemptID(id) {
		return errors.New("attempt identity")
	}
	if e = attemptWrite(filepath.Join(dir, id+".json"), a); e != nil {
		return e
	}
	files, _ := filepath.Glob(filepath.Join(dir, "*.json"))
	sort.Slice(files, func(i, j int) bool {
		var ai, aj startAttempt
		bi, _ := os.ReadFile(files[i])
		bj, _ := os.ReadFile(files[j])
		json.Unmarshal(bi, &ai)
		json.Unmarshal(bj, &aj)
		ti, _ := time.Parse(time.RFC3339Nano, ai.Started)
		tj, _ := time.Parse(time.RFC3339Nano, aj.Started)
		return ti.Before(tj)
	})
	for len(files) > 20 {
		os.Remove(files[0])
		files = files[1:]
	}
	if cmd == "begin" {
		if log, e := os.OpenFile(filepath.Join(state, "subsystem.log"), os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0644); e == nil {
			fmt.Fprintf(log, "%ds start attempt %s\n", uptimeMS()/1000, id)
			log.Close()
		}
		fmt.Println(id)
	}
	return nil
}

func attemptRawTail(path string) ([]byte, error) {
	f, e := os.Open(path)
	if e != nil {
		return nil, e
	}
	defer f.Close()
	s, e := f.Stat()
	if e != nil {
		return nil, e
	}
	if !s.Mode().IsRegular() {
		return nil, errors.New("attempt log type")
	}
	if s.Size() > 65536 {
		if _, e = f.Seek(-65536, io.SeekEnd); e != nil {
			return nil, e
		}
	}
	return io.ReadAll(io.LimitReader(f, 65536))
}
