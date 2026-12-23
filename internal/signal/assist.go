// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package signal

import (
	"crypto/aes"
	"crypto/cipher"
	"crypto/rand"
	"crypto/subtle"
	"encoding/base64"
	"errors"
	"fmt"
	"math/big"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"
)

const (
	AssistVerifyTempOnly     = "temp_only"
	AssistVerifyTempAndFixed = "temp_and_fixed"
	AssistVerifyAllowNoCode  = "allow_no_code"

	AssistRefreshAfterSession = "after_session"
	AssistRefreshDaily        = "daily"
	AssistRefreshManual       = "manual"

	assistCodeAlphabet = "23456789ABCDEFGHJKMNPQRSTUVWXYZ"
)

var (
	assistIDRule           = regexp.MustCompile(`^[0-9]{9}$`)
	errAssistDisabled      = errors.New("对方未开启远程协助")
	errAssistCodeRequired  = errors.New("需要输入设备验证码")
	errAssistCodeInvalid   = errors.New("设备验证码错误")
	errAssistFixedLocked   = errors.New("该设备的固定密码输错次数过多，请使用临时验证码，或稍后再试")
	errFavoriteCodeInvalid = errors.New("收藏的设备验证码已失效，请重新输入")
)

func assistCredentialErrorCode(err error) string {
	switch {
	case errors.Is(err, errFavoriteCodeInvalid):
		return "assist_favorite_code_invalid"
	case errors.Is(err, errAssistCodeInvalid):
		return "assist_code_invalid"
	case errors.Is(err, errAssistCodeRequired):
		return "assist_code_required"
	default:
		return ""
	}
}

type assistIndex struct {
	User     string `json:"user"`
	DeviceID string `json:"deviceId"`
}

type storedAssistConfig struct {
	Enabled       bool   `json:"enabled"`
	VerifyMode    string `json:"verifyMode"`
	RefreshPolicy string `json:"refreshPolicy"`
	TempCode      string `json:"tempCode"`
	TempCodeAt    int64  `json:"tempCodeAt"`
	FixedSalt     []byte `json:"fixedSalt,omitempty"`
	FixedHash     []byte `json:"fixedHash,omitempty"`
}

// AssistSettings is the per-device remote assistance configuration returned
// to the device's owner account.
type AssistSettings struct {
	DeviceID         string `json:"deviceId"`
	AssistID         string `json:"assistId"`
	Enabled          bool   `json:"enabled"`
	VerifyMode       string `json:"verifyMode"`
	RefreshPolicy    string `json:"refreshPolicy"`
	TempCode         string `json:"tempCode"`
	TempCodeAt       int64  `json:"tempCodeAt"`
	HasFixedPassword bool   `json:"hasFixedPassword"`
}

type assistUpdateRequest struct {
	Enabled       *bool   `json:"enabled,omitempty"`
	VerifyMode    *string `json:"verifyMode,omitempty"`
	RefreshPolicy *string `json:"refreshPolicy,omitempty"`
	FixedPassword *string `json:"fixedPassword,omitempty"`
}

type assistFailureWindow struct {
	count       int
	windowStart time.Time
	lockedUntil time.Time
	// strikes counts the locks in a row. Only per-device entries use it.
	strikes int
}

const (
	assistFailureEntries = 4096
	assistFixedFailures  = 10
	assistFixedLock      = 10 * time.Minute
	assistFixedLockMax   = 24 * time.Hour
)

func normalizeAssistID(raw string) string {
	s := strings.TrimSpace(raw)
	s = strings.ReplaceAll(s, " ", "")
	s = strings.ReplaceAll(s, "-", "")
	return s
}

func normalizeTempCode(raw string) string {
	s := strings.TrimSpace(raw)
	s = strings.ReplaceAll(s, " ", "")
	s = strings.ReplaceAll(s, "-", "")
	return strings.ToUpper(s)
}

func validAssistVerifyMode(mode string) bool {
	return mode == AssistVerifyTempOnly || mode == AssistVerifyTempAndFixed || mode == AssistVerifyAllowNoCode
}

func validAssistRefreshPolicy(policy string) bool {
	return policy == AssistRefreshAfterSession || policy == AssistRefreshDaily || policy == AssistRefreshManual
}

func validVerifyCodeInput(code string) bool {
	n := utf8.RuneCountInString(code)
	return n >= 1 && n <= 64 && strings.IndexFunc(code, unicode.IsControl) < 0
}

func (cfg *storedAssistConfig) tempCodeExpired(now time.Time) bool {
	return cfg.TempCode == "" ||
		(cfg.RefreshPolicy == AssistRefreshDaily && now.Sub(time.Unix(cfg.TempCodeAt, 0)) >= 24*time.Hour)
}

func (cfg *storedAssistConfig) rotateTempCode(now time.Time) error {
	alphabetSize := big.NewInt(int64(len(assistCodeAlphabet)))
	for {
		var code [8]byte
		for i := range code {
			n, err := rand.Int(rand.Reader, alphabetSize)
			if err != nil {
				return err
			}
			code[i] = assistCodeAlphabet[n.Int64()]
		}
		if string(code[:]) != cfg.TempCode {
			cfg.TempCode = string(code[:])
			cfg.TempCodeAt = now.Unix()
			return nil
		}
	}
}

func loadOrCreateSecretKey(path string) ([]byte, error) {
	readKey := func() ([]byte, error) {
		data, err := os.ReadFile(path)
		if err == nil && len(data) != 32 {
			return nil, errors.New("invalid account secret key length")
		}
		return data, err
	}
	data, err := readKey()
	if !errors.Is(err, os.ErrNotExist) {
		return data, err
	}
	key := make([]byte, 32)
	if _, err := rand.Read(key); err != nil {
		return nil, err
	}
	tmp, err := os.CreateTemp(filepath.Dir(path), ".secret-key-*")
	if err != nil {
		return nil, err
	}
	defer os.Remove(tmp.Name())
	if _, err := tmp.Write(key); err != nil {
		_ = tmp.Close()
		return nil, err
	}
	if err := tmp.Sync(); err != nil {
		_ = tmp.Close()
		return nil, err
	}
	if err := tmp.Close(); err != nil {
		return nil, err
	}
	// Publish the complete key without replacing one created by another opener.
	if err := os.Link(tmp.Name(), path); errors.Is(err, os.ErrExist) {
		return readKey()
	} else if err != nil {
		return nil, err
	}
	return key, nil
}

func (s *AccountStore) encryptSecret(plaintext string) (string, error) {
	if plaintext == "" {
		return "", nil
	}
	block, err := aes.NewCipher(s.secretKey)
	if err != nil {
		return "", err
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		return "", err
	}
	nonce := make([]byte, gcm.NonceSize())
	if _, err := rand.Read(nonce); err != nil {
		return "", err
	}
	sealed := gcm.Seal(nonce, nonce, []byte(plaintext), nil)
	return base64.StdEncoding.EncodeToString(sealed), nil
}

func (s *AccountStore) decryptSecret(encoded string) (string, error) {
	if encoded == "" {
		return "", nil
	}
	raw, err := base64.StdEncoding.DecodeString(encoded)
	if err != nil {
		return "", err
	}
	block, err := aes.NewCipher(s.secretKey)
	if err != nil {
		return "", err
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		return "", err
	}
	ns := gcm.NonceSize()
	if len(raw) < ns {
		return "", errors.New("invalid ciphertext")
	}
	plain, err := gcm.Open(nil, raw[:ns], raw[ns:], nil)
	if err != nil {
		return "", err
	}
	return string(plain), nil
}

func (s *AccountStore) assistIndexPath(assistID string) string {
	return filepath.Join(s.directory, "assist", assistID+".json")
}

func (s *AccountStore) assistConfigFolder(user string) string {
	return filepath.Join(s.directory, "assist_configs", userStorageKey(user))
}

func (s *AccountStore) assistConfigPath(user, deviceID string) string {
	return filepath.Join(s.assistConfigFolder(user), deviceID+".json")
}

// allocateAssistIDLocked allocates a unique 9-digit assist ID (100000000..999999999)
// and records its reverse index. Call with s.mu held.
func (s *AccountStore) allocateAssistIDLocked(user, deviceID string) (string, error) {
	maxVal := big.NewInt(900000000)
	for range 64 {
		n, err := rand.Int(rand.Reader, maxVal)
		if err != nil {
			return "", err
		}
		candidate := fmt.Sprintf("%09d", 100000000+n.Int64())
		path := s.assistIndexPath(candidate)
		if _, err := os.Stat(path); err == nil {
			continue
		} else if !errors.Is(err, os.ErrNotExist) {
			return "", err
		}
		if err := atomicJSON(path, assistIndex{User: user, DeviceID: deviceID}); err != nil {
			return "", err
		}
		return candidate, nil
	}
	return "", errors.New("无法分配设备协助 ID")
}

func (s *AccountStore) lookupAssistIndex(assistID string) (assistIndex, Device, bool) {
	assistID = normalizeAssistID(assistID)
	if !assistIDRule.MatchString(assistID) {
		return assistIndex{}, Device{}, false
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	var idx assistIndex
	if err := readJSON(s.assistIndexPath(assistID), &idx); err != nil {
		return assistIndex{}, Device{}, false
	}
	var dev Device
	if err := readJSON(filepath.Join(s.deviceFolder(idx.User), idx.DeviceID+".json"), &dev); err != nil {
		return assistIndex{}, Device{}, false
	}
	if dev.AssistID != assistID {
		return assistIndex{}, Device{}, false
	}
	return idx, dev, true
}

func (s *AccountStore) loadOrInitAssistConfigLocked(user, deviceID string, now time.Time) (Device, storedAssistConfig, error) {
	devPath := filepath.Join(s.deviceFolder(user), deviceID+".json")
	var dev Device
	if err := readJSON(devPath, &dev); err != nil {
		return Device{}, storedAssistConfig{}, errDeviceNotFound
	}
	if dev.AssistID == "" {
		assistID, err := s.allocateAssistIDLocked(user, deviceID)
		if err != nil {
			return Device{}, storedAssistConfig{}, err
		}
		dev.AssistID = assistID
		if err := atomicJSON(devPath, dev); err != nil {
			return Device{}, storedAssistConfig{}, err
		}
	}
	var cfg storedAssistConfig
	cfgPath := s.assistConfigPath(user, deviceID)
	dirty := false
	if err := readJSON(cfgPath, &cfg); errors.Is(err, os.ErrNotExist) {
		cfg = storedAssistConfig{
			Enabled:       false,
			VerifyMode:    AssistVerifyTempOnly,
			RefreshPolicy: AssistRefreshAfterSession,
		}
		dirty = true
	} else if err != nil {
		return Device{}, storedAssistConfig{}, err
	}
	if !validAssistVerifyMode(cfg.VerifyMode) {
		cfg.VerifyMode = AssistVerifyTempOnly
		dirty = true
	}
	if !validAssistRefreshPolicy(cfg.RefreshPolicy) {
		cfg.RefreshPolicy = AssistRefreshAfterSession
		dirty = true
	}
	if cfg.tempCodeExpired(now) {
		if err := cfg.rotateTempCode(now); err != nil {
			return Device{}, storedAssistConfig{}, err
		}
		dirty = true
	}
	if dirty {
		if err := os.MkdirAll(s.assistConfigFolder(user), 0700); err != nil {
			return Device{}, storedAssistConfig{}, err
		}
		if err := atomicJSON(cfgPath, cfg); err != nil {
			return Device{}, storedAssistConfig{}, err
		}
	}
	return dev, cfg, nil
}

func buildAssistSettings(dev Device, cfg storedAssistConfig) AssistSettings {
	return AssistSettings{
		DeviceID:         dev.ID,
		AssistID:         dev.AssistID,
		Enabled:          cfg.Enabled,
		VerifyMode:       cfg.VerifyMode,
		RefreshPolicy:    cfg.RefreshPolicy,
		TempCode:         cfg.TempCode,
		TempCodeAt:       cfg.TempCodeAt,
		HasFixedPassword: len(cfg.FixedSalt) == 16 && len(cfg.FixedHash) == 32,
	}
}

func (s *AccountStore) getAssistSettings(user, deviceID string, now time.Time) (AssistSettings, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	dev, cfg, err := s.loadOrInitAssistConfigLocked(user, deviceID, now)
	if err != nil {
		return AssistSettings{}, err
	}
	return buildAssistSettings(dev, cfg), nil
}

func (s *AccountStore) isAssistEnabled(user, deviceID string) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	var cfg storedAssistConfig
	if err := readJSON(s.assistConfigPath(user, deviceID), &cfg); err != nil {
		return false
	}
	return cfg.Enabled
}

func (s *AccountStore) updateAssistSettings(user, deviceID string, req assistUpdateRequest, now time.Time) (AssistSettings, error) {
	var fixedSalt, fixedHash []byte
	setFixed := false
	clearFixed := false
	if req.FixedPassword != nil {
		pw := *req.FixedPassword
		if pw == "" {
			clearFixed = true
		} else {
			pw = strings.TrimSpace(pw)
			n := utf8.RuneCountInString(pw)
			if n < MinPasswordLength || n > MaxPasswordLength || strings.IndexFunc(pw, unicode.IsControl) >= 0 {
				return AssistSettings{}, fmt.Errorf("固定访问密码需为 %d–%d 位", MinPasswordLength, MaxPasswordLength)
			}
			salt := make([]byte, 16)
			if _, err := rand.Read(salt); err != nil {
				return AssistSettings{}, err
			}
			fixedSalt = salt
			fixedHash = passwordHash(pw, salt)
			setFixed = true
		}
	}

	s.mu.Lock()
	defer s.mu.Unlock()
	dev, cfg, err := s.loadOrInitAssistConfigLocked(user, deviceID, now)
	if err != nil {
		return AssistSettings{}, err
	}
	if req.Enabled != nil {
		cfg.Enabled = *req.Enabled
	}
	if req.VerifyMode != nil {
		if !validAssistVerifyMode(*req.VerifyMode) {
			return AssistSettings{}, errors.New("无效的验证方式")
		}
		cfg.VerifyMode = *req.VerifyMode
	}
	if req.RefreshPolicy != nil {
		if !validAssistRefreshPolicy(*req.RefreshPolicy) {
			return AssistSettings{}, errors.New("无效的刷新策略")
		}
		cfg.RefreshPolicy = *req.RefreshPolicy
	}
	if clearFixed {
		cfg.FixedSalt = nil
		cfg.FixedHash = nil
	} else if setFixed {
		cfg.FixedSalt = fixedSalt
		cfg.FixedHash = fixedHash
	}
	if cfg.tempCodeExpired(now) {
		if err := cfg.rotateTempCode(now); err != nil {
			return AssistSettings{}, err
		}
	}
	if err := os.MkdirAll(s.assistConfigFolder(user), 0700); err != nil {
		return AssistSettings{}, err
	}
	if err := atomicJSON(s.assistConfigPath(user, deviceID), cfg); err != nil {
		return AssistSettings{}, err
	}
	return buildAssistSettings(dev, cfg), nil
}

func (s *AccountStore) refreshAssistTempCode(user, deviceID string, now time.Time) (AssistSettings, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	dev, cfg, err := s.loadOrInitAssistConfigLocked(user, deviceID, now)
	if err != nil {
		return AssistSettings{}, err
	}
	if err := cfg.rotateTempCode(now); err != nil {
		return AssistSettings{}, err
	}
	if err := os.MkdirAll(s.assistConfigFolder(user), 0700); err != nil {
		return AssistSettings{}, err
	}
	if err := atomicJSON(s.assistConfigPath(user, deviceID), cfg); err != nil {
		return AssistSettings{}, err
	}
	return buildAssistSettings(dev, cfg), nil
}

func (s *AccountStore) rotateAssistTempCodeAfterSession(user, deviceID string, now time.Time) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	_, cfg, err := s.loadOrInitAssistConfigLocked(user, deviceID, now)
	if err != nil || cfg.RefreshPolicy != AssistRefreshAfterSession {
		return false
	}
	if err := cfg.rotateTempCode(now); err != nil {
		return false
	}
	if err := atomicJSON(s.assistConfigPath(user, deviceID), cfg); err != nil {
		return false
	}
	return true
}

// verifyAssistAccess checks whether a partner may initiate remote assistance
// against (user, deviceID) using code. Returns verified=true when matched by
// temp code or fixed password; verified=false, nil when allowed without code
// (caller MUST prompt host user).
func (s *AccountStore) verifyAssistAccess(user, deviceID, code string, now time.Time, fixedLocked bool) (bool, error) {
	s.mu.Lock()
	_, cfg, err := s.loadOrInitAssistConfigLocked(user, deviceID, now)
	s.mu.Unlock()
	if err != nil {
		return false, errDeviceNotFound
	}
	if !cfg.Enabled {
		return false, errAssistDisabled
	}
	trimmed := strings.TrimSpace(code)
	if trimmed == "" {
		if cfg.VerifyMode == AssistVerifyAllowNoCode {
			return false, nil
		}
		return false, errAssistCodeRequired
	}
	if !validVerifyCodeInput(trimmed) {
		return false, errAssistCodeInvalid
	}
	normalized := normalizeTempCode(trimmed)
	if len(normalized) == len(cfg.TempCode) && subtle.ConstantTimeCompare([]byte(normalized), []byte(cfg.TempCode)) == 1 {
		return true, nil
	}
	allowFixed := (cfg.VerifyMode == AssistVerifyTempAndFixed || cfg.VerifyMode == AssistVerifyAllowNoCode) &&
		len(cfg.FixedSalt) == 16 && len(cfg.FixedHash) == 32
	if allowFixed && fixedLocked {
		return false, errAssistFixedLocked
	}
	if allowFixed {
		computed := passwordHash(trimmed, cfg.FixedSalt)
		if subtle.ConstantTimeCompare(computed, cfg.FixedHash) == 1 {
			return true, nil
		}
	}
	return false, errAssistCodeInvalid
}

// ---- HTTP handlers ----

func (b *broker) getDeviceAssist(w http.ResponseWriter, r *http.Request) {
	id, ok := b.config.Accounts.authenticate(r.Header.Get("Authorization"))
	if !ok {
		accountError(w, 401, "请重新登录")
		return
	}
	deviceID := r.PathValue("id")
	if !deviceRule.MatchString(deviceID) {
		accountError(w, 400, "设备 ID 无效")
		return
	}
	settings, err := b.config.Accounts.getAssistSettings(id.User, deviceID, time.Now())
	if errors.Is(err, errDeviceNotFound) {
		accountError(w, 404, "设备不存在")
		return
	}
	if err != nil {
		accountError(w, 503, "无法读取协助设置")
		return
	}
	writeJSON(w, http.StatusOK, settings)
}

func (b *broker) updateDeviceAssist(w http.ResponseWriter, r *http.Request) {
	id, ok := b.config.Accounts.authenticate(r.Header.Get("Authorization"))
	if !ok {
		accountError(w, 401, "请重新登录")
		return
	}
	deviceID := r.PathValue("id")
	if !deviceRule.MatchString(deviceID) {
		accountError(w, 400, "设备 ID 无效")
		return
	}
	var req assistUpdateRequest
	if !decodeAccountJSON(w, r, &req) {
		return
	}
	if req.FixedPassword != nil && *req.FixedPassword != "" {
		select {
		case b.passwordChecks <- struct{}{}:
			defer func() { <-b.passwordChecks }()
		default:
			accountError(w, 429, "服务正忙，请稍后再试")
			return
		}
	}
	settings, err := b.config.Accounts.updateAssistSettings(id.User, deviceID, req, time.Now())
	if errors.Is(err, errDeviceNotFound) {
		accountError(w, 404, "设备不存在")
		return
	}
	if err != nil {
		accountError(w, 400, err.Error())
		return
	}
	b.devicesChanged(id.User)
	writeJSON(w, http.StatusOK, settings)
}

func (b *broker) refreshDeviceAssistCode(w http.ResponseWriter, r *http.Request) {
	id, ok := b.config.Accounts.authenticate(r.Header.Get("Authorization"))
	if !ok {
		accountError(w, 401, "请重新登录")
		return
	}
	deviceID := r.PathValue("id")
	if !deviceRule.MatchString(deviceID) {
		accountError(w, 400, "设备 ID 无效")
		return
	}
	settings, err := b.config.Accounts.refreshAssistTempCode(id.User, deviceID, time.Now())
	if errors.Is(err, errDeviceNotFound) {
		accountError(w, 404, "设备不存在")
		return
	}
	if err != nil {
		accountError(w, 503, "无法刷新验证码")
		return
	}
	b.devicesChanged(id.User)
	writeJSON(w, http.StatusOK, settings)
}

// ---- Cross-account signaling dispatch ----

func (b *broker) checkAssistLocked(key string, now time.Time) bool {
	b.mu.Lock()
	defer b.mu.Unlock()
	w := b.assistFailures[key]
	if w == nil {
		return false
	}
	if now.Before(w.lockedUntil) {
		return true
	}
	if now.Sub(w.windowStart) > 5*time.Minute {
		delete(b.assistFailures, key)
	}
	return false
}

func (b *broker) recordAssistFailure(key string, now time.Time) {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.assistFailures == nil {
		b.assistFailures = make(map[string]*assistFailureWindow)
	}
	evictAssistFailure(b.assistFailures, key)
	w := b.assistFailures[key]
	if w == nil || now.Sub(w.windowStart) > 5*time.Minute {
		w = &assistFailureWindow{windowStart: now}
		b.assistFailures[key] = w
	}
	w.count++
	if w.count >= 5 {
		w.lockedUntil = now.Add(2 * time.Minute)
		w.count = 0
		w.windowStart = now
	}
}

// evictAssistFailure makes room for key by dropping the entry that has been
// quiet longest. Clearing the map would let a flood lift every lock.
func evictAssistFailure(failures map[string]*assistFailureWindow, key string) {
	if _, ok := failures[key]; ok || len(failures) < assistFailureEntries {
		return
	}
	var oldest string
	var at time.Time
	for k, w := range failures {
		last := w.windowStart
		if w.lockedUntil.After(last) {
			last = w.lockedUntil
		}
		if oldest == "" || last.Before(at) {
			oldest, at = k, last
		}
	}
	delete(failures, oldest)
}

// A device's fixed password is chosen by its owner and never rotates, so
// guesses count across all accounts. Locking only the fixed password keeps the
// random temporary code usable, and a stranger cannot shut the owner's partners
// out. Every further lock doubles, up to a day.
func (b *broker) assistFixedLocked(device string, now time.Time) bool {
	b.mu.Lock()
	defer b.mu.Unlock()
	w := b.assistTargets[device]
	return w != nil && now.Before(w.lockedUntil)
}

func (b *broker) recordAssistTargetFailure(device string, now time.Time) {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.assistTargets == nil {
		b.assistTargets = make(map[string]*assistFailureWindow)
	}
	evictAssistFailure(b.assistTargets, device)
	w := b.assistTargets[device]
	if w == nil || now.Sub(w.windowStart) > assistFixedLockMax && now.After(w.lockedUntil) {
		w = &assistFailureWindow{}
		b.assistTargets[device] = w
	}
	w.windowStart = now
	w.count++
	if w.count >= assistFixedFailures {
		lock := assistFixedLockMax
		if w.strikes < 8 {
			lock = min(lock, assistFixedLock<<w.strikes)
		}
		w.lockedUntil, w.count = now.Add(lock), 0
		w.strikes++
	}
}

func (b *broker) clearAssistFailure(key string) {
	b.mu.Lock()
	delete(b.assistFailures, key)
	b.mu.Unlock()
}

func (b *broker) selectAssistDevice(id identity, msg Message, request joinRequest) error {
	assistID := normalizeAssistID(msg.AssistTarget)
	if !assistIDRule.MatchString(assistID) {
		return errors.New("伙伴设备 ID 无效")
	}
	now := time.Now()
	lockKey := id.User + "/" + assistID
	if b.checkAssistLocked(lockKey, now) {
		return errors.New("验证码错误次数过多，请稍后再试")
	}
	idx, targetDev, ok := b.config.Accounts.lookupAssistIndex(assistID)
	if !ok {
		return errDeviceOffline
	}
	if idx.User == id.User && (idx.DeviceID == id.Device || idx.DeviceID == request.source) {
		return errors.New("不能远程协助当前本机设备")
	}

	hostKey := idx.User + "/" + idx.DeviceID + hostKeySuffix
	if request.mode == ModeFiles {
		hostKey = idx.User + "/" + idx.DeviceID + filesKeySuffix
	}
	b.mu.Lock()
	entry := b.devices[hostKey]
	if entry == nil || !b.config.Accounts.alive(entry.owner) || entry.controllerOnly || !entry.device.Accepts {
		b.mu.Unlock()
		return errors.New("设备不在线或暂不可连接")
	}
	if entry.busy || request.mode != ModeFiles && (b.lanBusyLocked(idx.User+"/"+idx.DeviceID) || b.devices[idx.User+"/"+idx.DeviceID+displayKeySuffix] != nil || b.takeoverBlockedLocked(idx.User+"/"+idx.DeviceID, identity{})) {
		b.mu.Unlock()
		return errAccountHostBusy
	}
	b.mu.Unlock()

	code := strings.TrimSpace(msg.VerifyCode)
	usedFavorite := false
	if code == "" && msg.UseFavoriteCode {
		if favCode, found := b.config.Accounts.getFavoriteCode(id.User, assistID); found && favCode != "" {
			code = favCode
			usedFavorite = true
		} else {
			return errFavoriteCodeInvalid
		}
	}

	if code != "" {
		select {
		case b.passwordChecks <- struct{}{}:
			defer func() { <-b.passwordChecks }()
		default:
			return errors.New("服务正忙，请稍后再试")
		}
	}
	device := idx.User + "/" + idx.DeviceID
	verified, err := b.config.Accounts.verifyAssistAccess(idx.User, idx.DeviceID, code, now, b.assistFixedLocked(device, now))
	if err != nil {
		if errors.Is(err, errAssistCodeInvalid) {
			b.recordAssistFailure(lockKey, now)
			b.recordAssistTargetFailure(device, now)
			if usedFavorite {
				return errFavoriteCodeInvalid
			}
		} else if errors.Is(err, errAssistFixedLocked) {
			b.recordAssistFailure(lockKey, now)
		}
		return err
	}
	if verified {
		b.clearAssistFailure(lockKey)
	}

	b.mu.Lock()
	defer b.mu.Unlock()
	// Verification can take time. Never carry credentials from a previous
	// host registration into the next one after a session rotates the code.
	if b.devices[hostKey] != entry || !b.config.Accounts.alive(entry.owner) || !entry.device.Accepts {
		return errors.New("设备不在线或暂不可连接")
	}
	if request.mode == ModeView || request.mode == ModeControl {
		if err := b.checkControlCompatibilityLocked(id, idx.User+"/"+idx.DeviceID, false); err != nil {
			return err
		}
	}
	if entry.busy || request.mode != ModeFiles && (b.lanBusyLocked(idx.User+"/"+idx.DeviceID) || b.devices[idx.User+"/"+idx.DeviceID+displayKeySuffix] != nil || b.takeoverBlockedLocked(idx.User+"/"+idx.DeviceID, identity{})) {
		return errAccountHostBusy
	}
	if verified && !usedFavorite && msg.SaveFavoriteCode {
		if _, err := b.config.Accounts.updateFavorite(id.User, assistID, nil, &code, false); err != nil {
			return fmt.Errorf("无法更新收藏验证码：%w", err)
		}
		b.devicesChangedLocked(id.User)
	}
	entry.busy = true
	if request.mode != ModeFiles {
		b.devicesChangedLocked(idx.User)
	}

	request.viewerIdentity = id
	request.account = false
	request.assist = true
	request.verified = verified
	request.requesterUser = id.User
	request.hostUser = idx.User
	request.hostDeviceID = idx.DeviceID
	entry.controllerID, entry.controller = "", nil
	if deviceRule.MatchString(request.source) {
		source := b.devices[id.User+"/"+request.source]
		if source == nil {
			source = b.devices[id.User+"/"+request.source+hostKeySuffix]
		}
		if source != nil && source.owner.key == id.key {
			request.requester = &DeviceLabel{Name: source.device.Name, Platform: source.device.Platform}
			entry.controller = request.requester
		}
	}
	if request.requester == nil {
		request.requester = &DeviceLabel{Name: id.User, Platform: "web"}
		entry.controller = request.requester
	}

	// Update favorite metadata if this partner is in the caller's favorites.
	if verified {
		b.config.Accounts.touchFavorite(id.User, assistID, targetDev.Name, entry.device.Platform, now)
	}

	select {
	case entry.requests <- request:
		return nil
	default:
		entry.busy = false
		return fmt.Errorf("目标设备正忙")
	}
}
