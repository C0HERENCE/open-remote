// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package signal

import (
	"context"
	"errors"
	"io/fs"
	"log/slog"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"time"
)

// activeSession is a remote session in progress, listed on /admin.
type activeSession struct {
	sessionSources
	pathView
	metrics      *pathState
	ID           string `json:"id"`
	Mode         string `json:"mode"`
	Kind         string `json:"kind"` // account, assist or code
	HostUser     string `json:"hostUser,omitempty"`
	HostDevice   string `json:"hostDevice,omitempty"`
	HostName     string `json:"hostName,omitempty"`
	ViewerUser   string `json:"viewerUser,omitempty"`
	ViewerDevice string `json:"viewerDevice,omitempty"`
	ViewerName   string `json:"viewerName,omitempty"`
	Started      int64  `json:"started"`
	cancel       context.CancelFunc
}

// trackSession lists a connected session until the returned func runs, and
// writes its start and end (with duration) to the audit log.
func (b *broker) trackSession(request joinRequest, mode string, cancel context.CancelFunc) func(string, uint64) {
	id, err := randomHex(8)
	if err != nil {
		return func(string, uint64) {}
	}
	if request.metrics == nil {
		request.metrics = &pathState{}
	}
	request.metrics.started = time.Now()
	session := &activeSession{sessionSources: request.sessionSources, metrics: request.metrics, ID: id, Mode: mode, Kind: "code", HostUser: request.hostUser, HostDevice: request.hostDeviceID,
		HostName: request.hostName, ViewerDevice: request.source, Started: time.Now().Unix(), cancel: cancel}
	session.Kind = sessionKind(request)
	session.ViewerUser = request.viewerIdentity.User
	if session.ViewerUser == "" {
		session.ViewerUser = request.requesterUser
	}
	if request.requester != nil {
		session.ViewerName = request.requester.Name
	}
	if !deviceRule.MatchString(session.ViewerDevice) {
		session.ViewerDevice = ""
	}
	b.mu.Lock()
	b.sessions[id] = session
	b.mu.Unlock()
	detail := session.Kind + " · " + mode
	b.config.Accounts.audit(AuditEvent{sessionSources: request.sessionSources, Type: "session_start", User: session.HostUser, Actor: session.ViewerUser, Device: session.HostDevice, Detail: detail})
	return func(reason string, restarts uint64) {
		duration := time.Now().Unix() - session.Started
		b.mu.Lock()
		attrs := session.metrics.end(time.Now())
		delete(b.sessions, id)
		b.mu.Unlock()
		b.logger().Info("session_end", append([]any{"ev", "session_end", "sid", id, "kind", session.Kind, "mode", mode, "durationSec", duration, "reason", reason, "restarts", restarts}, attrs...)...)
		b.config.Accounts.audit(AuditEvent{sessionSources: session.sessionSources, Type: "session_end", User: session.HostUser, Actor: session.ViewerUser, Device: session.HostDevice,
			Detail: detail, Duration: duration, Reason: reason})
	}
}

func (b *broker) isAdmin(user string) bool {
	return user != "" && slices.Contains(b.config.AdminEmails, user)
}

// ParseAdminEmails reads OPENREMOTE_ADMIN_EMAILS (comma separated).
func ParseAdminEmails(raw string) []string {
	var emails []string
	for _, part := range strings.Split(raw, ",") {
		if email := canonicalUser(part); validEmail(email) && !slices.Contains(emails, email) {
			emails = append(emails, email)
		}
	}
	return emails
}

// adminHandler wraps an /admin/api handler: the caller must be signed in as
// a configured administrator with two-factor sign-in on.
func (b *broker) adminHandler(handle func(http.ResponseWriter, *http.Request, identity)) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if b.config.Accounts == nil {
			accountError(w, 404, "服务器未启用账号功能")
			return
		}
		id, ok := b.config.Accounts.authenticate(r.Header.Get("Authorization"))
		if !ok {
			writeJSON(w, 401, map[string]string{"error": "请重新登录", "code": "unauthenticated"})
			return
		}
		if !b.isAdmin(id.User) {
			writeJSON(w, 403, map[string]string{"error": "此账号不是管理员", "code": "not_admin"})
			return
		}
		if !id.Verified2FA || !b.config.Accounts.twoFactorStatus(id.User).Enabled {
			writeJSON(w, 403, map[string]string{"error": "请使用密码和两步验证码重新登录管理后台。尚未开启两步验证时，请先在 OpenRemote 的「账号与安全」中开启。", "code": "admin_2fa_required"})
			return
		}
		handle(w, r, id)
	}
}

func (b *broker) registerAdmin(mux *http.ServeMux) {
	assets, _ := fs.Sub(webFiles, "web")
	page := func(w http.ResponseWriter, r *http.Request) { http.ServeFileFS(w, r, assets, "admin.html") }
	mux.HandleFunc("GET /admin", page)
	mux.HandleFunc("GET /admin/{$}", page)
	for _, name := range []string{"admin.css", "admin-sort.js", "admin.js"} {
		mux.HandleFunc("GET /admin/"+name, func(w http.ResponseWriter, r *http.Request) { http.ServeFileFS(w, r, assets, name) })
	}
	mux.HandleFunc("GET /admin/api/me", b.adminHandler(func(w http.ResponseWriter, _ *http.Request, id identity) {
		writeJSON(w, 200, map[string]any{"user": id.User, "auditDays": b.config.Accounts.retentionDays()})
	}))
	mux.HandleFunc("GET /admin/api/overview", b.adminHandler(b.adminOverview))
	mux.HandleFunc("GET /admin/api/config", b.adminHandler(b.adminConfig))
	mux.HandleFunc("PUT /admin/api/config/wallpaper-upload", b.adminHandler(b.adminWallpaperUpload))
	mux.HandleFunc("GET /admin/api/accounts", b.adminHandler(b.adminAccounts))
	mux.HandleFunc("POST /admin/api/accounts/{email}/{action}", b.adminHandler(b.adminAccountAction))
	mux.HandleFunc("GET /admin/api/devices", b.adminHandler(b.adminDevices))
	mux.HandleFunc("POST /admin/api/devices/{email}/{id}/kick", b.adminHandler(b.adminKickDevice))
	mux.HandleFunc("DELETE /admin/api/devices/{email}/{id}", b.adminHandler(b.adminRemoveDevice))
	mux.HandleFunc("GET /admin/api/sessions", b.adminHandler(b.adminSessions))
	mux.HandleFunc("DELETE /admin/api/sessions/{id}", b.adminHandler(b.adminEndSession))
	mux.HandleFunc("GET /admin/api/notifications", b.adminHandler(b.adminNotifications))
	mux.HandleFunc("POST /admin/api/notifications", b.adminHandler(b.adminCreateNotification))
	mux.HandleFunc("DELETE /admin/api/notifications/{id}", b.adminHandler(b.adminDeleteNotification))
	mux.HandleFunc("GET /admin/api/events", b.adminHandler(b.adminEvents))
}

// accountUsers lists every account email in the store.
func (s *AccountStore) accountUsers() ([]string, map[string]credentialRecord, error) {
	entries, err := os.ReadDir(filepath.Join(s.directory, "users"))
	if err != nil {
		return nil, nil, err
	}
	users := []string{}
	records := map[string]credentialRecord{}
	for _, entry := range entries {
		name := entry.Name()
		if entry.IsDir() || !strings.HasSuffix(name, ".json") || strings.HasPrefix(name, ".") {
			continue
		}
		var record credentialRecord
		if readJSON(filepath.Join(s.directory, "users", name), &record) != nil || !validEmail(record.Email) {
			continue
		}
		users = append(users, record.Email)
		records[record.Email] = record
	}
	slices.Sort(users)
	return users, records, nil
}

// onlineDevicesLocked maps "user/id" of every live device to true.
func (b *broker) onlineDevicesLocked() map[string]bool {
	online := map[string]bool{}
	for key, entry := range b.devices {
		base := strings.TrimSuffix(strings.TrimSuffix(strings.TrimSuffix(key, hostKeySuffix), filesKeySuffix), displayKeySuffix)
		if b.config.Accounts.alive(entry.owner) {
			online[base] = true
		}
	}
	return online
}

func (b *broker) adminOverview(w http.ResponseWriter, _ *http.Request, _ identity) {
	users, _, err := b.config.Accounts.accountUsers()
	if err != nil {
		accountError(w, 503, "无法读取账号")
		return
	}
	b.mu.Lock()
	online := len(b.onlineDevicesLocked())
	sessions := len(b.sessions)
	paths := b.overviewPaths(time.Now())
	b.mu.Unlock()
	writeJSON(w, 200, map[string]any{
		"accounts": len(users), "accountLimit": b.config.Accounts.maxAccounts, "onlineDevices": online, "connections": len(b.connections), "connectionLimit": cap(b.connections), "activeSessions": sessions, "paths": paths,
		"started": b.started.Unix(), "uptime": int64(time.Since(b.started) / time.Second),
		"turn": len(b.turnURLs()) > 0, "smtp": b.smtpMode(),
	})
}

func (b *broker) turnURLs() []string {
	urls := []string{}
	if b.config.IssueICE == nil {
		return urls
	}
	for _, server := range b.config.IssueICE(time.Now().Add(time.Hour)) {
		for _, raw := range server.URLs {
			lower := strings.ToLower(raw)
			if strings.HasPrefix(lower, "turn:") || strings.HasPrefix(lower, "turns:") {
				urls = append(urls, raw)
			}
		}
	}
	return urls
}

func (b *broker) stunURLs() []string {
	urls := []string{}
	if b.config.IssueICE == nil {
		return urls
	}
	for _, server := range b.config.IssueICE(time.Now().Add(time.Hour)) {
		for _, raw := range server.URLs {
			if strings.HasPrefix(strings.ToLower(raw), "stun:") {
				urls = append(urls, raw)
			}
		}
	}
	return urls
}

// smtpMode is "smtp", "log" (codes printed to the server log) or "none".
func (b *broker) smtpMode() string {
	switch b.config.Mailer.(type) {
	case nil:
		return "none"
	case *logMailer, logMailer:
		return "log"
	default:
		return "smtp"
	}
}

func (b *broker) adminConfig(w http.ResponseWriter, _ *http.Request, _ identity) {
	writeJSON(w, 200, map[string]any{
		"relayOnly": b.config.RelayOnly, "relayDisabled": b.config.RelayDisabled, "relayVideoBitrate": b.config.RelayVideoBitrate,
		"maxSession": int64(b.config.MaxSession / time.Second), "turnURLs": b.turnURLs(), "stunURLs": b.stunURLs(),
		"smtp": b.smtpMode(), "accountLimit": b.config.Accounts.maxAccounts, "deviceLimit": MaxAccountDevices,
		"wallpaperUploadEnabled": b.config.Accounts.wallpaperUploadAllowed(),
		"admins":                 b.config.AdminEmails, "flutterWeb": b.config.FlutterWebDirectory != "", "hostKey": b.config.HostKey != "",
	})
}

func (b *broker) adminWallpaperUpload(w http.ResponseWriter, r *http.Request, admin identity) {
	var input struct {
		Enabled *bool `json:"enabled"`
	}
	if !decodeAccountJSON(w, r, &input) {
		return
	}
	if input.Enabled == nil {
		accountError(w, 400, "请指定是否允许上传壁纸")
		return
	}
	store := b.config.Accounts
	if err := store.setWallpaperUploads(*input.Enabled); err != nil {
		accountError(w, 503, "无法保存壁纸上传设置")
		return
	}
	store.audit(AuditEvent{Type: "admin_wallpaper_upload", Actor: admin.User, IP: b.clientIP(r), Detail: strconv.FormatBool(*input.Enabled)})
	w.WriteHeader(http.StatusNoContent)
}

type adminAccount struct {
	RegistrationIP string `json:"registrationIp,omitempty"`
	LastLoginIP    string `json:"lastLoginIp,omitempty"`
	Email          string `json:"email"`
	CreatedAt      int64  `json:"createdAt"`
	LastLogin      int64  `json:"lastLogin"`
	Devices        int    `json:"devices"`
	Online         int    `json:"online"`
	TwoFactor      bool   `json:"twoFactor"`
	Disabled       bool   `json:"disabled"`
	Locked         int64  `json:"lockedUntil,omitempty"`
	Admin          bool   `json:"admin"`
}

func (b *broker) adminAccounts(w http.ResponseWriter, _ *http.Request, _ identity) {
	store := b.config.Accounts
	users, records, err := store.accountUsers()
	if err != nil {
		accountError(w, 503, "无法读取账号")
		return
	}
	b.mu.Lock()
	online := b.onlineDevicesLocked()
	b.mu.Unlock()
	now := time.Now().Unix()
	list := []adminAccount{}
	for _, user := range users {
		record := records[user]
		devices, _ := store.knownDevices(user)
		account := adminAccount{RegistrationIP: record.RegistrationIP, LastLoginIP: record.LastLoginIP, Email: user, CreatedAt: store.recordCreatedAt(user, record), LastLogin: record.LastLogin,
			Devices: len(devices), TwoFactor: record.TOTPSecret != "", Disabled: record.Disabled, Admin: b.isAdmin(user)}
		if record.LockedUntil > now {
			account.Locked = record.LockedUntil
		}
		for _, device := range devices {
			if online[user+"/"+device.ID] {
				account.Online++
			}
		}
		list = append(list, account)
	}
	writeJSON(w, 200, list)
}

// stopUserLocked closes every live connection and watcher of the account.
func (b *broker) stopUserLocked(user string) {
	for _, entry := range b.devices {
		if entry.owner.User == user {
			entry.stopPresence()
		}
	}
	for watcher := range b.watchers {
		if watcher.owner.User == user {
			watcher.stop()
		}
	}
}

func (b *broker) adminAccountAction(w http.ResponseWriter, r *http.Request, admin identity) {
	store := b.config.Accounts
	user := canonicalUser(r.PathValue("email"))
	action := r.PathValue("action")
	if !validEmail(user) {
		accountError(w, 400, "邮箱无效")
		return
	}
	if exists, err := store.exists(user); err != nil || !exists {
		accountError(w, 404, "账号不存在")
		return
	}
	if user == admin.User && action != "enable" {
		accountError(w, 409, "不能对当前登录的管理员账号执行此操作")
		return
	}
	var err error
	var event string
	switch action {
	case "disable":
		err, event = store.setDisabled(user, true), "admin_disable"
	case "enable":
		err, event = store.setDisabled(user, false), "admin_enable"
	case "logout":
		err, event = store.revokeSessions(user), "admin_logout"
	case "reset-2fa":
		err, event = store.resetTwoFactor(user), "admin_reset_2fa"
	case "unlock":
		err, event = store.updateRecord(user, func(record *credentialRecord) error {
			record.FailedAttempts, record.LockedUntil = 0, 0
			return nil
		}), "admin_unlock"
	default:
		accountError(w, 404, "未知操作")
		return
	}
	if err != nil {
		accountError(w, 503, "操作失败")
		return
	}
	if action != "enable" && action != "unlock" {
		b.mu.Lock()
		b.stopUserLocked(user)
		b.mu.Unlock()
	}
	store.audit(AuditEvent{Type: event, User: user, Actor: admin.User, IP: b.clientIP(r)})
	if action == "reset-2fa" {
		store.audit(AuditEvent{Type: "2fa_reset", User: user, Actor: admin.User, IP: b.clientIP(r)})
	}
	w.WriteHeader(http.StatusNoContent)
}

type adminDevice struct {
	deviceSource
	User     string `json:"user"`
	ID       string `json:"id"`
	Name     string `json:"name"`
	Platform string `json:"platform"`
	Online   bool   `json:"online"`
	Busy     bool   `json:"busy"`
	LastSeen int64  `json:"lastSeen"`
	AssistID string `json:"assistId,omitempty"`
}

func (b *broker) adminDevices(w http.ResponseWriter, _ *http.Request, _ identity) {
	store := b.config.Accounts
	users, _, err := store.accountUsers()
	if err != nil {
		accountError(w, 503, "无法读取账号")
		return
	}
	b.mu.Lock()
	online := b.onlineDevicesLocked()
	busy := map[string]bool{}
	for key, entry := range b.devices {
		if strings.HasSuffix(key, hostKeySuffix) && entry.busy {
			busy[strings.TrimSuffix(key, hostKeySuffix)] = true
		}
	}
	b.mu.Unlock()
	list := []adminDevice{}
	for _, user := range users {
		devices, _ := store.knownDevices(user)
		for _, device := range devices {
			key := user + "/" + device.ID
			var src deviceSource
			_ = readJSON(store.sourcePath(user, device.ID), &src)
			list = append(list, adminDevice{deviceSource: src, User: user, ID: device.ID, Name: device.Name, Platform: device.Platform,
				Online: online[key], Busy: busy[key], LastSeen: device.LastSeen, AssistID: device.AssistID})
		}
	}
	slices.SortStableFunc(list, func(a, c adminDevice) int {
		if a.Online != c.Online {
			if a.Online {
				return -1
			}
			return 1
		}
		return 0
	})
	writeJSON(w, 200, list)
}

func adminDeviceTarget(w http.ResponseWriter, r *http.Request) (string, string, bool) {
	user, device := canonicalUser(r.PathValue("email")), r.PathValue("id")
	if !validEmail(user) || !deviceRule.MatchString(device) {
		accountError(w, 400, "设备无效")
		return "", "", false
	}
	return user, device, true
}

// adminKickDevice closes the device's connections (and any session through
// them); the device's sessions stay valid, so its app reconnects later.
func (b *broker) adminKickDevice(w http.ResponseWriter, r *http.Request, admin identity) {
	user, device, ok := adminDeviceTarget(w, r)
	if !ok {
		return
	}
	kicked := 0
	b.mu.Lock()
	for _, live := range b.devices {
		if live.owner.User == user && (live.device.ID == device || live.owner.Device == device) {
			live.stopPresence()
			kicked++
		}
	}
	b.mu.Unlock()
	if kicked == 0 {
		accountError(w, 409, "设备不在线")
		return
	}
	b.config.Accounts.audit(AuditEvent{Type: "admin_kick_device", User: user, Actor: admin.User, IP: b.clientIP(r), Device: device})
	w.WriteHeader(http.StatusNoContent)
}

// adminRemoveDevice unbinds the device like the account's own delete does.
func (b *broker) adminRemoveDevice(w http.ResponseWriter, r *http.Request, admin identity) {
	user, device, ok := adminDeviceTarget(w, r)
	if !ok {
		return
	}
	b.mu.Lock()
	err := b.config.Accounts.removeDevice(user, device)
	if err == nil {
		for _, live := range b.devices {
			if live.owner.User == user && (live.device.ID == device || live.owner.Device == device) {
				live.stopPresence()
			}
		}
		b.devicesChangedLocked(user)
	}
	b.mu.Unlock()
	switch {
	case errors.Is(err, errDeviceNotFound):
		accountError(w, 404, "设备不存在")
	case err != nil:
		accountError(w, 503, "无法移除设备")
	default:
		b.config.Accounts.audit(AuditEvent{Type: "admin_remove_device", User: user, Actor: admin.User, IP: b.clientIP(r), Device: device})
		w.WriteHeader(http.StatusNoContent)
	}
}

func (b *broker) adminSessions(w http.ResponseWriter, r *http.Request, _ identity) {
	ip, ok := ipFilter(r)
	if !ok {
		accountError(w, 400, "IP 格式无效")
		return
	}
	b.mu.Lock()
	list := make([]activeSession, 0, len(b.sessions))
	for _, session := range b.sessions {
		if ip != "" && ip != session.HostIP && ip != session.ViewerIP {
			continue
		}
		item := *session
		if item.metrics != nil {
			item.pathView = item.metrics.view(time.Now())
		}
		list = append(list, item)
	}
	b.mu.Unlock()
	slices.SortFunc(list, func(a, c activeSession) int {
		if a.Started == c.Started {
			return strings.Compare(a.ID, c.ID)
		}
		return int(a.Started - c.Started)
	})
	writeJSON(w, 200, list)
}

// adminEndSession ends a session the same way "断开远控" does for an
// account device (closing its host connection), or by closing the session
// directly when there is no account host (pairing codes).
func (b *broker) adminEndSession(w http.ResponseWriter, r *http.Request, admin identity) {
	id := r.PathValue("id")
	b.mu.Lock()
	session := b.sessions[id]
	if session == nil {
		b.mu.Unlock()
		accountError(w, 404, "会话已结束")
		return
	}
	if session.Kind != "account" || !b.disconnectHostLocked(session.HostUser, session.HostDevice) {
		session.cancel()
	}
	snapshot := *session
	b.mu.Unlock()
	b.config.Accounts.audit(AuditEvent{sessionSources: snapshot.sessionSources, Type: "admin_end_session", User: snapshot.HostUser, Actor: admin.User, IP: b.clientIP(r),
		Device: snapshot.HostDevice, Detail: snapshot.Kind + " · " + snapshot.Mode})
	w.WriteHeader(http.StatusNoContent)
}

func (b *broker) adminEvents(w http.ResponseWriter, r *http.Request, _ identity) {
	query := r.URL.Query()
	offset, _ := strconv.Atoi(query.Get("offset"))
	limit, _ := strconv.Atoi(query.Get("limit"))
	if offset < 0 {
		offset = 0
	}
	if limit <= 0 || limit > 200 {
		limit = 50
	}
	ip, ok := ipFilter(r)
	if !ok {
		accountError(w, 400, "IP 格式无效")
		return
	}
	filter := AuditQuery{IP: ip, Sort: query.Get("sort"), Order: query.Get("order"), User: canonicalUser(query.Get("user")), Type: query.Get("type"), Offset: offset, Limit: limit}
	if !filter.validSort() || len(query["sort"]) > 1 || len(query["order"]) > 1 {
		accountError(w, 400, "排序字段或方向无效")
		return
	}
	if filter.Type != "" && !slices.Contains(auditTypes, filter.Type) {
		accountError(w, 400, "未知事件类型")
		return
	}
	events, total, err := b.config.Accounts.readAudit(filter)
	if err != nil {
		accountError(w, 503, "无法读取审计日志")
		return
	}
	writeJSON(w, 200, map[string]any{"events": events, "total": total, "offset": offset, "limit": limit, "types": auditTypes})
}

var sessionLog = slog.New(slog.NewJSONHandler(os.Stderr, nil))

func sessionKind(r joinRequest) string {
	if r.assist {
		return "assist"
	}
	if r.account {
		return "account"
	}
	return "code"
}

func (b *broker) logger() *slog.Logger {
	if b.diagnostics != nil {
		return b.diagnostics
	}
	return sessionLog
}
