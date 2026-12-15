package setup

import (
	"context"
	"crypto/rand"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"andr36oid/gcsetup/internal/achievements"
	"andr36oid/gcsetup/internal/fsx"
)

const achievementsService = "gameconsole-achievements"

func (s *Setup) achievementKey(create bool) ([]byte, string, error) {
	path := s.state("achievements.key")
	key, err := os.ReadFile(path)
	if create && errors.Is(err, os.ErrNotExist) {
		key = make([]byte, 32)
		if _, err = rand.Read(key); err == nil {
			err = fsx.WriteFileAtomic(path, key)
			if err == nil {
				err = syncConfigDirectory(path)
			}
		}
	}
	if err != nil {
		return nil, "", err
	}
	if len(key) != 32 {
		return nil, "", errors.New("Invalid achievements device key")
	}
	// The client profile grants local loopback access. The card-signing key stays private.
	return key, achievements.LocalProfileToken(key), nil
}

func (s *Setup) achievementBackup() (achievements.ConfigBackup, error) {
	var saved achievements.ConfigBackup
	data, err := os.ReadFile(s.state("achievements-profile.json"))
	if err != nil {
		return nil, err
	}
	if err := json.Unmarshal(data, &saved); err != nil || saved == nil {
		return nil, errors.New("Invalid achievements config backup")
	}
	return saved, nil
}

// ConfigureAchievements runs through the setup worker, the same writer used for
// other RetroArch settings. It waits for the owner to close RetroArch themselves.
func (s *Setup) ConfigureAchievements(enable bool) error {
	if s.RetroArchRunning() {
		return errors.New("Close RetroArch before changing offline achievements")
	}
	config := s.raCfg()
	if err := s.recoverConfigInPlace(config); err != nil {
		return err
	}
	old, err := os.ReadFile(config)
	if err != nil {
		return errors.New("RetroArch config unavailable")
	}
	backupPath := s.state("achievements-profile.json")
	saved, backupErr := s.achievementBackup()
	if backupErr != nil && !errors.Is(backupErr, os.ErrNotExist) {
		return backupErr
	}
	if !enable && saved == nil {
		return nil
	}
	_, token, err := s.achievementKey(enable)
	if err != nil {
		return err
	}
	if enable {
		if !achievements.ActiveConfig(old, token) {
			managed, previous, err := achievements.EnableConfig(old, token)
			if err != nil {
				return err
			}
			data, err := json.Marshal(previous)
			if err != nil {
				return err
			}
			if err := fsx.WriteFileAtomic(backupPath, data); err != nil {
				return err
			}
			if err := syncConfigDirectory(backupPath); err != nil {
				return err
			}
			if err := s.rewriteConfigInPlace(config, old, managed); err != nil {
				return err
			}
		}
		_, err := s.run("start", achievementsService)
		return err
	}
	if err := s.rewriteConfigInPlace(config, old, achievements.DisableConfig(old, saved, token)); err != nil {
		return err
	}
	if _, err := s.run("stop", achievementsService); err != nil {
		return err
	}
	if err := os.Remove(backupPath); err != nil {
		return err
	}
	return syncConfigDirectory(backupPath)
}

func (s *Setup) ServeAchievements() error {
	if _, err := s.achievementBackup(); errors.Is(err, os.ErrNotExist) {
		return nil
	} else if err != nil {
		return err
	}
	key, token, err := s.achievementKey(false)
	if err != nil {
		return err
	}
	config, err := os.ReadFile(s.raCfg())
	if err != nil || !achievements.ActiveConfig(config, token) {
		return nil
	}
	service := achievements.NewService(s.easyromsMounted, key, token)
	var lastGame string
	var mu sync.Mutex
	service.RecordGame(func(hash string) {
		mu.Lock()
		defer mu.Unlock()
		if hash != lastGame && fsx.WriteFileAtomic(s.state("achievements-last-game"), []byte(hash+"\n")) == nil {
			lastGame = hash
		}
	})
	return service.Server().ListenAndServe()
}

func (s *Setup) connectedWiFi() bool {
	status, err := s.run("cmd", "wifi", "status")
	if err != nil {
		return false
	}
	for _, line := range strings.Split(status, "\n") {
		if strings.HasPrefix(strings.TrimSpace(line), "Wifi is connected to ") {
			return true
		}
	}
	return false
}

// OnlineAchievements consumes one private input stream. Credentials are data in
// this process and are never passed as command arguments, written or logged.
func (s *Setup) OnlineAchievements(ctx context.Context, job string, in io.Reader, out io.Writer) error {
	ctx, cancel := context.WithTimeout(ctx, 10*time.Minute)
	defer cancel()
	key, token, err := s.achievementKey(false)
	if err != nil {
		return errors.New("Enable offline achievements before fetching or syncing")
	}
	data, err := io.ReadAll(io.LimitReader(in, 8193))
	if err != nil || len(data) > 8192 {
		return errors.New("Invalid achievements input")
	}
	defer clear(data)
	var input struct {
		achievements.Credentials
		Hash string `json:"hash"`
	}
	if json.Unmarshal(data, &input) != nil {
		return errors.New("Invalid achievements input")
	}
	service := achievements.NewService(s.easyromsMounted, key, token)
	if job == "achievements-fetch" {
		if input.Hash == "" {
			input.Hash = fsx.ReadTrim(s.state("achievements-last-game"))
		}
		if err := service.Fetch(ctx, s.connectedWiFi, input.Credentials, input.Hash); err != nil {
			return err
		}
		_, err := fmt.Fprintln(out, "Achievement set saved to the games card")
		return err
	}
	result, err := service.Sync(ctx, s.connectedWiFi, input.Credentials)
	if encodeErr := json.NewEncoder(out).Encode(result); err == nil {
		err = encodeErr
	}
	return err
}

func (s *Setup) AchievementsStatus(out io.Writer) error {
	_, token, err := s.achievementKey(false)
	if err != nil && !errors.Is(err, os.ErrNotExist) {
		return err
	}
	cfg, _ := os.ReadFile(s.raCfg())
	_, err = fmt.Fprintf(out, "enabled=%t\nservice=%s\n", achievements.ActiveConfig(cfg, token), s.Props.Get("init.svc."+achievementsService))
	if err == nil {
		if hash := fsx.ReadTrim(s.state("achievements-last-game")); hash != "" {
			_, err = fmt.Fprintln(out, "last_game="+hash)
		}
	}
	if err == nil {
		if root := s.easyromsMounted(); root != "" {
			_, err = fmt.Fprintln(out, "card="+filepath.Join(root, "achievements"))
		}
	}
	return err
}
