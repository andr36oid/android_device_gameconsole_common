package achievements

import (
	"context"
	"crypto/md5"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"net/url"
	"os"
	"os/exec"
	"strconv"
	"strings"
	"syscall"
	"time"
)

const serviceURL = "https://retroachievements.org/dorequest.php"

type Credentials struct {
	Username string `json:"username"`
	Password string `json:"password"`
}

type remoteClient struct {
	endpoint string
	post     func(context.Context, string, string) ([]byte, error)
	wifi     func() bool
}

func productionClient(wifi func() bool) *remoteClient {
	// Use Android's bundled curl for Bionic DNS and the system TLS trust store.
	return &remoteClient{endpoint: serviceURL, wifi: wifi, post: curlTransport("/system/bin/curl", nil)}
}

func curlTransport(binary string, caArgs []string) func(context.Context, string, string) ([]byte, error) {
	return func(ctx context.Context, endpoint, data string) ([]byte, error) {
		ctx, cancel := context.WithTimeout(ctx, 17*time.Second)
		defer cancel()
		args := []string{"--disable", "--silent", "--fail", "--proto", "=https", "--noproxy", "*",
			"--tlsv1.2", "--max-time", "15", "--connect-timeout", "5",
			"--user-agent", "andr36oid-Achievements/1.0.0 (Android 11) RetroArch/1.22.2",
			"--header", "Content-Type: application/x-www-form-urlencoded", "--data-binary", "@-"}
		args = append(args, caArgs...)
		cmd := exec.CommandContext(ctx, binary, append(args, endpoint)...)
		cmd.Stdin = strings.NewReader(data)
		output, err := cmd.StdoutPipe()
		if err != nil {
			return nil, errors.New("Could not prepare achievements request")
		}
		if err := cmd.Start(); err != nil {
			return nil, errors.New("Could not start the achievements HTTPS transport")
		}
		body, err := io.ReadAll(io.LimitReader(output, maxSetSize+1))
		if err != nil || len(body) > maxSetSize {
			cancel()
			_ = cmd.Wait()
			return nil, errors.New("Could not read RetroAchievements response")
		}
		if err := cmd.Wait(); err != nil {
			return nil, errors.New("RetroAchievements HTTPS request failed")
		}
		return body, nil
	}
}

func (c *remoteClient) call(ctx context.Context, values url.Values, out any) error {
	if !c.wifi() {
		return errors.New("Connect to Wi-Fi before syncing achievements")
	}
	data, err := c.post(ctx, c.endpoint, values.Encode())
	if err != nil {
		return err
	}
	var status struct{ Success bool }
	if json.Unmarshal(data, &status) != nil || !status.Success || json.Unmarshal(data, out) != nil {
		return errors.New("RetroAchievements did not confirm the request")
	}
	return nil
}

type account struct {
	User  string
	Token string
}

func (c *remoteClient) login(ctx context.Context, auth Credentials) (account, error) {
	var a account
	if strings.TrimSpace(auth.Username) == "" || auth.Password == "" {
		return a, errors.New("A RetroAchievements account is required")
	}
	err := c.call(ctx, url.Values{"r": {"login2"}, "u": {auth.Username}, "p": {auth.Password}}, &a)
	if err == nil && (a.User == "" || a.Token == "") {
		err = errors.New("RetroAchievements did not return an authenticated account")
	}
	return a, err
}

func (a account) request(operation string) url.Values {
	return url.Values{"r": {operation}, "u": {a.User}, "t": {a.Token}}
}

func (c *remoteClient) fetch(ctx context.Context, a account, hash string) (game, error) {
	var g game
	params := a.request("achievementsets")
	params.Set("m", hash)
	if err := c.call(ctx, params, &g); err != nil {
		return g, err
	}
	return g, g.validate()
}

func (s *Service) Fetch(ctx context.Context, wifi func() bool, auth Credentials, hash string) error {
	return s.fetch(ctx, productionClient(wifi), auth, hash)
}

func (s *Service) fetch(ctx context.Context, remote *remoteClient, auth Credentials, hash string) error {
	if !hashPattern.MatchString(hash) {
		return errors.New("Expected a lowercase 32-hex RetroAchievements hash")
	}
	if !remote.wifi() {
		return errors.New("Connect to Wi-Fi before fetching achievements")
	}
	dir, err := openCard(s.card(), true)
	if err != nil {
		return err
	}
	defer dir.Close()
	a, err := remote.login(ctx, auth)
	if err != nil {
		return err
	}
	g, err := remote.fetch(ctx, a, hash)
	if err != nil {
		return err
	}
	data, err := json.MarshalIndent(gameSet{Version: 1, Hash: hash, Game: g}, "", "  ")
	if err != nil || len(data) >= maxSetSize {
		return errors.New("Game set exceeds card size limit")
	}
	if err := dir.lock(); err != nil {
		return err
	}
	prior, err := dir.findSet(hash)
	if err == nil && prior.Game.Console != g.Console || err != nil && !errors.Is(err, os.ErrNotExist) {
		return errors.New("An incompatible achievement set already exists for this hash")
	}
	folder, err := dir.sub(strconv.FormatUint(uint64(g.Console), 10), true)
	if err != nil {
		return err
	}
	defer folder.Close()
	return folder.write(hash+".json", append(data, '\n'))
}

type SyncResult struct {
	Synced  int `json:"synced"`
	Pending int `json:"pending"`
	Invalid int `json:"invalid"`
}

func (s *Service) Sync(ctx context.Context, wifi func() bool, auth Credentials) (SyncResult, error) {
	return s.sync(ctx, productionClient(wifi), auth)
}

func (s *Service) sync(ctx context.Context, remote *remoteClient, auth Credentials) (SyncResult, error) {
	var result SyncResult
	if !remote.wifi() {
		return result, errors.New("Connect to Wi-Fi before syncing achievements")
	}
	dir, err := openCard(s.card(), false)
	if errors.Is(err, os.ErrNotExist) {
		return result, nil
	}
	if err != nil {
		return result, err
	}
	defer dir.Close()
	unlocks, err := dir.sub("unlocks", false)
	if errors.Is(err, os.ErrNotExist) {
		return result, nil
	}
	if err != nil {
		return result, err
	}
	defer unlocks.Close()
	entries, err := unlocks.entries()
	if err != nil {
		return result, err
	}
	var awards []receipt
	for _, entry := range entries {
		if !strings.HasSuffix(entry.Name(), ".json") {
			continue
		}
		item, err := s.readReceipt(unlocks, entry.Name())
		if err != nil {
			result.Invalid++
			continue
		}
		if !item.Synced {
			awards = append(awards, item)
		}
	}
	result.Pending = len(awards)
	if len(awards) == 0 {
		return result, nil
	}
	a, err := remote.login(ctx, auth)
	if err != nil {
		return result, err
	}
	recipient := hex.EncodeToString(s.mac("recipient-v1", []byte(strings.ToLower(a.User))))
	games := make(map[string]verifiedGame)
	var firstError error
	for _, item := range awards {
		if item.Recipient != "" && item.Recipient != recipient {
			continue
		}
		if err := ctx.Err(); err != nil {
			return result, err
		}
		verified, exists := games[item.Hash]
		if !exists {
			verified = remote.verify(ctx, a, item.Hash)
			games[item.Hash] = verified
		}
		if err := s.syncOne(ctx, dir, unlocks, remote, a, recipient, item, verified); err != nil {
			if firstError == nil {
				firstError = err
			}
			continue
		}
		result.Synced++
		result.Pending--
	}
	return result, firstError
}

type verifiedGame struct {
	game
	unlocked map[uint32]bool
	err      error
}

func (c *remoteClient) verify(ctx context.Context, a account, hash string) verifiedGame {
	g, err := c.fetch(ctx, a, hash)
	if err != nil {
		return verifiedGame{err: err}
	}
	params := a.request("startsession")
	params.Set("g", strconv.FormatUint(uint64(g.ID), 10))
	params.Set("m", hash)
	params.Set("h", "0")
	params.Set("l", "12.1")
	var session struct{ Unlocks, HardcoreUnlocks []unlock }
	if err := c.call(ctx, params, &session); err != nil {
		return verifiedGame{err: err}
	}
	unlocked := make(map[uint32]bool)
	for _, list := range [][]unlock{session.Unlocks, session.HardcoreUnlocks} {
		for _, item := range list {
			unlocked[item.ID] = true
		}
	}
	return verifiedGame{game: g, unlocked: unlocked}
}

func (s *Service) syncOne(ctx context.Context, dir, unlocks *cardDir, remote *remoteClient, a account,
	recipient string, item receipt, verified verifiedGame) error {
	if verified.err != nil {
		return verified.err
	}
	definition, ok := verified.achievement(item.Achievement)
	if !ok || verified.Console != item.Console || verified.ID != item.Game || definition.fingerprint() != item.Definition {
		return errors.New("An unlock still needs a matching current RetroAchievements definition")
	}
	elapsed := s.now().Unix() - item.When
	if elapsed < 0 || elapsed > 1<<32-1 {
		return errors.New("Check the console clock before syncing achievements")
	}
	if err := s.updateReceipt(dir, unlocks, item, recipient, false); err != nil {
		return err
	}
	if !verified.unlocked[item.Achievement] {
		if err := remote.award(ctx, a, item, elapsed); err != nil {
			return err
		}
	}
	return s.updateReceipt(dir, unlocks, item, recipient, true)
}

func (s *Service) updateReceipt(dir, unlocks *cardDir, old receipt, recipient string, synced bool) error {
	if err := dir.lock(); err != nil {
		return err
	}
	defer syscall.Flock(int(dir.Fd()), syscall.LOCK_UN)
	current, err := s.readReceipt(unlocks, old.name())
	if err != nil {
		return err
	}
	if current.Recipient != "" && current.Recipient != recipient {
		return errors.New("Unlock is bound to another account")
	}
	if current.When != old.When || current.Definition != old.Definition || current.Console != old.Console || current.Game != old.Game {
		return errors.New("Unlock changed during sync")
	}
	if current.Recipient == recipient && (current.Synced || !synced) {
		return nil
	}
	current.Recipient = recipient
	current.Synced = synced
	return s.writeReceipt(unlocks, current)
}

func (c *remoteClient) award(ctx context.Context, a account, item receipt, elapsed int64) error {
	params := a.request("awardachievement")
	id := strconv.FormatUint(uint64(item.Achievement), 10)
	params.Set("a", id)
	params.Set("m", item.Hash)
	params.Set("h", "0")
	// This checksum is the rcheevos wire format. Receipt authenticity uses HMAC-SHA256.
	checksum := id + a.User + "0"
	if elapsed > 0 {
		offset := strconv.FormatInt(elapsed, 10)
		params.Set("o", offset)
		checksum += id + offset
	}
	digest := md5.Sum([]byte(checksum))
	params.Set("v", hex.EncodeToString(digest[:]))
	var award struct{ AchievementID uint32 }
	if err := c.call(ctx, params, &award); err != nil {
		return err
	}
	if award.AchievementID != item.Achievement {
		return errors.New("RetroAchievements did not confirm the expected unlock")
	}
	return nil
}
