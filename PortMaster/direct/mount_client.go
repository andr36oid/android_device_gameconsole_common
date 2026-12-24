package main

import (
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"syscall"
)

const mountControl = "/data/misc/andr36oid-subsystem"
const mountClients = "/data/user/0/org.andr36oid.subsystemsetup/files"
const mountFile = "mounts-v1.json"
const mountLast = "last-mount-error.json"

type mountRequest struct {
	Version  int         `json:"version"`
	Token    string      `json:"token"`
	Action   string      `json:"action"`
	ID       string      `json:"cardId"`
	Folder   string      `json:"folder"`
	Revision string      `json:"revision"`
	Rules    []mountRule `json:"rules"`
}

func mountAPI(control, clients, token, mode string, cards []mountCard) error {
	if !regexp.MustCompile("^[0-9a-f]{32}$").MatchString(token) {
		return syscall.EINVAL
	}
	base := filepath.Join(clients, "mounts-"+token)
	reply := func(r mountReply) error {
		r.Version = 1
		r.Token = token
		if data, err := mountRead(filepath.Join(control, mountLast), 0); err == nil {
			_ = json.Unmarshal(data, &r.Last)
		}
		b, err := json.Marshal(r)
		if err != nil || len(b) > 1048576 {
			return syscall.EOVERFLOW
		}
		return mountWrite(base+".reply", b, 1000)
	}
	if mode == "busy" || mode == "io" {
		return reply(mountReply{Status: mode})
	}
	var req mountRequest
	data, e := mountRead(base+".request", 1000)
	if e != nil || mountDecode(data, &req) != nil || req.Version != 1 || req.Token != token {
		return reply(mountReply{Status: "invalid"})
	}
	path := filepath.Join(control, mountFile)
	old, revision, err := mountConfig(path)
	if err != nil {
		r := mountReply{}
		r.issue(mountView{}, "invalid_settings")
		return reply(r)
	}
	rules := old.Rules
	switch req.Action {
	case "read":
	case "list":
		r := mountReply{Status: "ok", Cards: cards, Folders: []string{}}
		r.folders(req.ID, req.Folder)
		return reply(r)
	case "preview", "replace":
		if req.Revision != revision {
			return reply(mountReply{Status: "stale", Revision: revision})
		}
		if req.Rules == nil {
			return reply(mountReply{Status: "invalid"})
		}
		rules = req.Rules
	default:
		return reply(mountReply{Status: "invalid"})
	}
	r := mountPlan(cards, rules)
	r.Revision = revision
	if req.Action == "replace" && r.Status == "ok" {
		next, _ := json.Marshal(mountSettings{1, rules})
		if len(next) > mountLimit {
			r.issue(mountView{}, "too_many")
			return reply(r)
		}
		sum := fmt.Sprintf("%x", sha256.Sum256(next))
		if sum != revision {
			if mode == "check" {
				// Match the exact checked request after the broker evicts an idle stage.
				fmt.Printf("%x\n", sha256.Sum256(data))
				return nil
			}
			if mode != fmt.Sprintf("%x", sha256.Sum256(data)) {
				return reply(mountReply{Status: "stale"})
			}
			if len(rules) == 0 {
				err = os.Remove(path)
				if err == nil {
					if d, e := os.Open(control); e == nil {
						_ = d.Sync()
						d.Close()
					}
				}
			} else {
				err = mountWrite(path, next, -1)
			}
			if err != nil {
				return reply(mountReply{Status: "io"})
			}
		}
		r.Status = "saved"
		r.Revision = sum
	}
	return reply(r)
}
