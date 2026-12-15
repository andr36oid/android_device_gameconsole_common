package achievements

import (
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"strconv"
	"syscall"
)

const (
	maxSetSize     = 4 << 20
	maxReceiptSize = 4096
	maxCardEntries = 8192
)

var errUnavailable = errors.New("achievements card unavailable")

// Files on the removable card are mutable. Keep operations relative to open
// directories so a symlink or an unmount cannot redirect a privileged write.
type cardDir struct{ *os.File }

func openCard(root string, write bool) (*cardDir, error) {
	if root == "" {
		return nil, errUnavailable
	}
	fd, err := syscall.Open(root, syscall.O_RDONLY|syscall.O_CLOEXEC|syscall.O_DIRECTORY|syscall.O_NOFOLLOW, 0)
	if err != nil {
		return nil, errUnavailable
	}
	defer syscall.Close(fd)
	if write {
		if err := makeDir(fd, "achievements"); err != nil {
			return nil, err
		}
	}
	return openDir(fd, "achievements")
}

func makeDir(fd int, name string) error {
	err := syscall.Mkdirat(fd, name, 0700)
	if err == nil {
		return syscall.Fsync(fd)
	}
	if errors.Is(err, os.ErrExist) {
		return nil
	}
	return err
}

func openDir(fd int, name string) (*cardDir, error) {
	child, err := syscall.Openat(fd, name, syscall.O_RDONLY|syscall.O_DIRECTORY|syscall.O_NOFOLLOW|syscall.O_CLOEXEC, 0)
	if err != nil {
		return nil, err
	}
	return &cardDir{os.NewFile(uintptr(child), name)}, nil
}

func (dir *cardDir) sub(name string, create bool) (*cardDir, error) {
	fd := int(dir.Fd())
	if create {
		if err := makeDir(fd, name); err != nil {
			return nil, err
		}
	}
	return openDir(fd, name)
}

func (dir *cardDir) lock() error { return syscall.Flock(int(dir.Fd()), syscall.LOCK_EX) }

func (dir *cardDir) read(name string, limit int64) ([]byte, error) {
	fd, err := syscall.Openat(int(dir.Fd()), name, syscall.O_RDONLY|syscall.O_NONBLOCK|syscall.O_NOFOLLOW|syscall.O_CLOEXEC, 0)
	if err != nil {
		return nil, err
	}
	file := os.NewFile(uintptr(fd), name)
	defer file.Close()
	info, err := file.Stat()
	if err != nil || !info.Mode().IsRegular() || info.Size() > limit {
		return nil, errors.New("invalid achievements card file")
	}
	data, err := io.ReadAll(io.LimitReader(file, limit+1))
	if err == nil && int64(len(data)) > limit {
		err = errors.New("achievements card file too large")
	}
	return data, err
}

func (dir *cardDir) write(name string, data []byte) error {
	var nonce [12]byte
	if _, err := rand.Read(nonce[:]); err != nil {
		return err
	}
	temp := ".new-" + hex.EncodeToString(nonce[:])
	fd := int(dir.Fd())
	fileFD, err := syscall.Openat(fd, temp, syscall.O_WRONLY|syscall.O_CREAT|syscall.O_EXCL|syscall.O_NOFOLLOW|syscall.O_CLOEXEC, 0600)
	if err != nil {
		return err
	}
	defer syscall.Unlinkat(fd, temp)
	file := os.NewFile(uintptr(fileFD), temp)
	_, err = file.Write(data)
	if err == nil {
		err = file.Sync()
	}
	if closeErr := file.Close(); err == nil {
		err = closeErr
	}
	if err != nil {
		return err
	}
	if err := syscall.Renameat(fd, temp, fd, name); err != nil {
		return err
	}
	return dir.Sync()
}

func (dir *cardDir) entries() ([]os.DirEntry, error) {
	if _, err := dir.Seek(0, io.SeekStart); err != nil {
		return nil, err
	}
	entries, err := dir.ReadDir(maxCardEntries + 1)
	if errors.Is(err, io.EOF) {
		err = nil
	}
	if len(entries) > maxCardEntries {
		return nil, errors.New("too many achievements card entries")
	}
	return entries, err
}

func (dir *cardDir) findSet(hash string) (gameSet, error) {
	if !hashPattern.MatchString(hash) {
		return gameSet{}, errors.New("invalid game hash")
	}
	entries, err := dir.entries()
	if err != nil {
		return gameSet{}, err
	}
	var found gameSet
	for _, entry := range entries {
		console, err := positiveID(entry.Name())
		if err != nil || !entry.IsDir() {
			continue
		}
		folder, err := dir.sub(entry.Name(), false)
		if err != nil {
			return gameSet{}, err
		}
		data, err := folder.read(hash+".json", maxSetSize)
		folder.Close()
		if errors.Is(err, os.ErrNotExist) {
			continue
		}
		if err != nil || found.Game.ID != 0 {
			return gameSet{}, errors.New("unreadable or ambiguous game set")
		}
		if err := json.Unmarshal(data, &found); err != nil || found.Version != 1 || found.Hash != hash || found.Game.Console != console {
			return gameSet{}, errors.New("invalid game set envelope")
		}
		if err := found.Game.validate(); err != nil {
			return gameSet{}, err
		}
	}
	if found.Game.ID == 0 {
		return gameSet{}, os.ErrNotExist
	}
	return found, nil
}

func positiveID(value string) (uint32, error) {
	id, err := strconv.ParseUint(value, 10, 32)
	if err != nil || id == 0 || strconv.FormatUint(id, 10) != value {
		return 0, errors.New("invalid numeric identifier")
	}
	return uint32(id), nil
}

type receipt struct {
	Version     int    `json:"version"`
	Hash        string `json:"hash"`
	Console     uint32 `json:"system"`
	Game        uint32 `json:"game_id"`
	Achievement uint32 `json:"achievement_id"`
	Definition  string `json:"definition_sha256"`
	When        int64  `json:"unlocked_utc_seconds"`
	Recipient   string `json:"recipient,omitempty"`
	Synced      bool   `json:"synced,omitempty"`
}

func (r receipt) name() string { return fmt.Sprintf("%s-%d.json", r.Hash, r.Achievement) }

type signedReceipt struct {
	Unlock receipt `json:"unlock"`
	MAC    string  `json:"mac"`
}

func (s *Service) mac(domain string, data []byte) []byte {
	mac := hmac.New(sha256.New, s.key)
	mac.Write([]byte(domain))
	mac.Write([]byte{0})
	mac.Write(data)
	return mac.Sum(nil)
}

func (s *Service) readReceipt(dir *cardDir, name string) (receipt, error) {
	var signed signedReceipt
	data, err := dir.read(name, maxReceiptSize)
	if err != nil {
		return receipt{}, err
	}
	if err := json.Unmarshal(data, &signed); err != nil {
		return receipt{}, errors.New("malformed unlock receipt")
	}
	r := signed.Unlock
	encoded, _ := json.Marshal(r)
	code, _ := hex.DecodeString(signed.MAC)
	if !hmac.Equal(code, s.mac("receipt-v1", encoded)) || r.Version != 1 || r.name() != name ||
		!hashPattern.MatchString(r.Hash) || r.Console == 0 || r.Game == 0 || r.Achievement == 0 || r.When <= 0 {
		return receipt{}, errors.New("unlock receipt failed verification")
	}
	return r, nil
}

func (s *Service) writeReceipt(dir *cardDir, r receipt) error {
	encoded, _ := json.Marshal(r)
	data, err := json.Marshal(signedReceipt{r, hex.EncodeToString(s.mac("receipt-v1", encoded))})
	if err != nil {
		return err
	}
	return dir.write(r.name(), append(data, '\n'))
}
