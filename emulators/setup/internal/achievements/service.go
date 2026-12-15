// Package achievements supplies an offline Casual achievements host for RetroArch.
package achievements

import (
	"crypto/sha256"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/url"
	"os"
	"regexp"
	"strings"
	"time"
)

const localUser = "andr36oid-offline"

var (
	hashPattern = regexp.MustCompile(`^[0-9a-f]{32}$`)
	badgeName   = regexp.MustCompile(`^[A-Za-z0-9_]{1,48}$`)
)

type gameSet struct {
	Version int    `json:"version"`
	Hash    string `json:"hash"`
	Game    game   `json:"set"`
}

type game struct {
	Success bool     `json:"Success"`
	ID      uint32   `json:"GameId"`
	Title   string   `json:"Title"`
	Console uint32   `json:"ConsoleId"`
	Icon    string   `json:"ImageIconUrl"`
	Sets    []subset `json:"Sets"`
}

type subset struct {
	ID           uint32            `json:"AchievementSetId"`
	Game         uint32            `json:"GameId"`
	Title        string            `json:"Title"`
	Type         string            `json:"Type"`
	Icon         string            `json:"ImageIconUrl"`
	Achievements []definition      `json:"Achievements"`
	Leaderboards []json.RawMessage `json:"Leaderboards"`
}

type definition struct {
	ID          uint32 `json:"ID"`
	Title       string `json:"Title"`
	Description string `json:"Description"`
	Flags       uint32 `json:"Flags"`
	Points      uint32 `json:"Points"`
	Condition   string `json:"MemAddr"`
	Author      string `json:"Author"`
	Badge       string `json:"BadgeName"`
	Created     uint32 `json:"Created"`
	Modified    uint32 `json:"Modified"`
	Type        string `json:"Type"`
}

func (d definition) fingerprint() string {
	sum := sha256.Sum256([]byte(d.Condition))
	return hex.EncodeToString(sum[:])
}

func (g *game) validate() error {
	if !g.Success || g.ID == 0 || g.Console == 0 || g.Title == "" || len(g.Sets) == 0 || len(g.Sets) > 64 {
		return errors.New("invalid achievement set")
	}
	g.Icon = localURL + "/Images/offline.png"
	ids := make(map[uint32]bool)
	for i := range g.Sets {
		subset := &g.Sets[i]
		if subset.ID == 0 || subset.Game == 0 || len(subset.Achievements) > 4096 {
			return errors.New("invalid achievement subset")
		}
		filtered := make([]definition, 0, len(subset.Achievements))
		for _, achievement := range subset.Achievements {
			if achievement.Flags != 3 {
				continue
			}
			if achievement.ID == 0 || ids[achievement.ID] || achievement.Title == "" || achievement.Condition == "" ||
				len(achievement.Condition) > 65536 || !badgeName.MatchString(achievement.Badge) {
				return errors.New("invalid achievement definition")
			}
			ids[achievement.ID] = true
			filtered = append(filtered, achievement)
		}
		subset.Icon = g.Icon
		subset.Achievements = filtered
		subset.Leaderboards = []json.RawMessage{}
	}
	return nil
}

func (g game) achievement(id uint32) (definition, bool) {
	for _, subset := range g.Sets {
		for _, achievement := range subset.Achievements {
			if achievement.ID == id {
				return achievement, true
			}
		}
	}
	return definition{}, false
}

type Service struct {
	card     func() string
	key      []byte
	token    string
	now      func() time.Time
	gameSeen func(string)
}

func NewService(card func() string, key []byte, token string) *Service {
	return &Service{card: card, key: append([]byte(nil), key...), token: token, now: time.Now}
}

// RecordGame sets a callback before the service starts handling requests.
func (s *Service) RecordGame(callback func(hash string)) { s.gameSeen = callback }

func response(w http.ResponseWriter, status int, value any) {
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(value)
}

func failure(w http.ResponseWriter, status int, message string) {
	response(w, status, map[string]any{"Success": false, "Error": message})
}

func (s *Service) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	if r.URL.Path != "/dorequest.php" || r.Method != http.MethodPost || r.URL.RawQuery != "" {
		failure(w, http.StatusNotFound, "Unknown local endpoint")
		return
	}
	r.Body = http.MaxBytesReader(w, r.Body, 8192)
	if err := r.ParseForm(); err != nil {
		failure(w, http.StatusBadRequest, "Invalid form")
		return
	}
	for _, values := range r.PostForm {
		if len(values) != 1 {
			failure(w, http.StatusBadRequest, "Invalid form")
			return
		}
	}
	form := r.PostForm
	// Stock rcheevos resolves the hash of a changed disc without login fields.
	publicHashLookup := form.Get("r") == "gameid" && !form.Has("u") && !form.Has("t")
	if !publicHashLookup && (form.Get("u") != localUser || len(s.key) != 32 || s.token == "" ||
		subtle.ConstantTimeCompare([]byte(form.Get("t")), []byte(s.token)) != 1) {
		failure(w, http.StatusForbidden, "Local profile required")
		return
	}
	if hash := form.Get("m"); form.Get("r") == "achievementsets" && s.gameSeen != nil && hashPattern.MatchString(hash) {
		s.gameSeen(hash)
	}
	result, err := s.handleLocal(form)
	if form.Get("r") == "awardachievement" && (errors.Is(err, errUnavailable) || errors.Is(err, os.ErrNotExist)) {
		// An empty response tells rcheevos to retry until the card is available.
		w.WriteHeader(http.StatusServiceUnavailable)
		return
	}
	if errors.Is(err, os.ErrNotExist) && form.Get("r") == "achievementsets" {
		response(w, http.StatusOK, map[string]any{"Success": false, "Code": "not_found", "Error": "Game set missing on card"})
		return
	}
	if err != nil {
		failure(w, http.StatusOK, err.Error())
		return
	}
	response(w, http.StatusOK, result)
}

func (s *Service) handleLocal(form url.Values) (any, error) {
	operation := form.Get("r")
	switch operation {
	case "login2":
		return map[string]any{"Success": true, "User": localUser, "Token": s.token}, nil
	case "ping":
		if form.Get("h") == "1" {
			return nil, errors.New("Offline achievements use Casual mode")
		}
		return map[string]bool{"Success": true}, nil
	case "achievementsets", "gameid", "startsession", "awardachievement":
	default:
		return nil, errors.New("Operation unavailable in offline play")
	}
	if form.Has("h") && form.Get("h") != "0" ||
		(operation == "startsession" || operation == "awardachievement") && form.Get("h") != "0" {
		return nil, errors.New("Offline achievements use Casual mode")
	}
	dir, err := openCard(s.card(), false)
	if err != nil {
		return nil, err
	}
	defer dir.Close()
	game, err := dir.findSet(form.Get("m"))
	if err != nil {
		return nil, err
	}
	switch operation {
	case "achievementsets":
		return game.Game, nil
	case "gameid":
		return map[string]any{"Success": true, "GameID": game.Game.ID}, nil
	case "startsession":
		id, err := positiveID(form.Get("g"))
		if err != nil || id != game.Game.ID {
			return nil, errors.New("Session does not match the game set")
		}
		return s.localSession(dir, game)
	case "awardachievement":
		id, err := positiveID(form.Get("a"))
		achievement, exists := game.Game.achievement(id)
		if err != nil || !exists {
			return nil, errors.New("Achievement is absent from the game set")
		}
		return s.localAward(dir, game, achievement)
	}
	return nil, errors.New("Unknown operation")
}

type unlock struct {
	ID   uint32 `json:"ID"`
	When int64  `json:"When"`
}

func (s *Service) localSession(dir *cardDir, game gameSet) (any, error) {
	wins := []unlock{}
	out := map[string]any{"Success": true, "Unlocks": wins, "HardcoreUnlocks": []unlock{}, "ServerNow": s.now().Unix()}
	unlocks, err := dir.sub("unlocks", false)
	if errors.Is(err, os.ErrNotExist) {
		return out, nil
	}
	if err != nil {
		return nil, err
	}
	defer unlocks.Close()
	entries, err := unlocks.entries()
	if err != nil {
		return nil, err
	}
	for _, entry := range entries {
		if !strings.HasPrefix(entry.Name(), game.Hash+"-") {
			continue
		}
		item, err := s.readReceipt(unlocks, entry.Name())
		if err == nil && item.Game == game.Game.ID && item.Console == game.Game.Console {
			wins = append(wins, unlock{item.Achievement, item.When})
		}
	}
	out["Unlocks"] = wins
	return out, nil
}

func (s *Service) localAward(dir *cardDir, game gameSet, achievement definition) (any, error) {
	if err := dir.lock(); err != nil {
		return nil, err
	}
	unlocks, err := dir.sub("unlocks", true)
	if err != nil {
		return nil, err
	}
	defer unlocks.Close()
	r := receipt{Version: 1, Hash: game.Hash, Console: game.Game.Console, Game: game.Game.ID,
		Achievement: achievement.ID, Definition: achievement.fingerprint(), When: s.now().Unix()}
	_, err = s.readReceipt(unlocks, r.name())
	if errors.Is(err, os.ErrNotExist) {
		if writeErr := s.writeReceipt(unlocks, r); writeErr != nil {
			err = fmt.Errorf("%w: could not write unlock", errUnavailable)
		} else {
			err = nil
		}
	}
	if err != nil {
		return nil, err
	}
	return map[string]any{"Success": true, "AchievementID": achievement.ID}, nil
}
