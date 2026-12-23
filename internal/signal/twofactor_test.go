// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package signal

import (
	"bytes"
	"context"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestTOTPMatchesRFC6238Vectors(t *testing.T) {
	// RFC 6238 appendix B, SHA-1 key "12345678901234567890" (last 6 digits).
	secret := base32NoPad.EncodeToString([]byte("12345678901234567890"))
	for _, tc := range []struct {
		unix int64
		code string
	}{{59, "287082"}, {1111111109, "081804"}, {1234567890, "005924"}, {2000000000, "279037"}} {
		got, err := totpAt(secret, tc.unix/totpPeriod)
		if err != nil || got != tc.code {
			t.Fatalf("T=%d: got %s, want %s (%v)", tc.unix, got, tc.code, err)
		}
	}
	now := time.Unix(1111111109, 0)
	if step := matchTOTP(secret, "081804", now.Add(29*time.Second)); step != 1111111109/30 {
		t.Fatal("previous step not accepted")
	}
	if matchTOTP(secret, "081804", now.Add(2*time.Minute)) >= 0 {
		t.Fatal("stale code accepted")
	}
	uri := totpURI("a@example.com", secret)
	if !strings.HasPrefix(uri, "otpauth://totp/OpenRemote:a@example.com?") || !strings.Contains(uri, "secret="+secret) {
		t.Fatalf("bad URI %s", uri)
	}
}

// codeAt returns the TOTP code for the step offset from now.
func codeAt(t *testing.T, secret string, offset int64) string {
	t.Helper()
	code, err := totpAt(secret, totpStep(time.Now())+offset)
	if err != nil {
		t.Fatal(err)
	}
	return code
}

type loginReply struct {
	AccountSession
	TwoFactorRequired bool   `json:"twoFactorRequired"`
	Ticket            string `json:"ticket"`
}

type apiError struct {
	Error string `json:"error"`
	Code  string `json:"code"`
}

// enableTwoFactorForTest turns 2FA on and returns the secret, recovery codes
// and the caller's replacement session.
func enableTwoFactorForTest(t *testing.T, serverURL, token string) (string, []string, AccountSession) {
	t.Helper()
	var setup TwoFactorSetup
	accountRequest(t, serverURL, "POST", "/api/account/2fa/setup", token, nil, 200, &setup)
	var enabled struct {
		RecoveryCodes []string       `json:"recoveryCodes"`
		Session       AccountSession `json:"session"`
	}
	accountRequest(t, serverURL, "POST", "/api/account/2fa/enable", token, map[string]string{"code": codeAt(t, setup.Secret, 0)}, 200, &enabled)
	return setup.Secret, enabled.RecoveryCodes, enabled.Session
}

func TestTwoFactorEnableLoginRecoveryAndDisable(t *testing.T) {
	store := accountsForTest(t)
	server := httptest.NewServer(NewServer(ServerConfig{Accounts: store}))
	defer server.Close()
	creds := Credentials{User: "twofa@example.com", Password: "secret pass 1"}
	device := &LoginDevice{ID: strings.Repeat("a", 32), Name: "Test Mac", Platform: "macos"}
	first := seedAccountSession(t, store, server.URL, Credentials{User: creds.User, Password: creds.Password, Device: device})
	var other AccountSession
	accountRequest(t, server.URL, "POST", "/api/accounts/login", "", creds, 200, &other)

	var setup TwoFactorSetup
	accountRequest(t, server.URL, "POST", "/api/account/2fa/setup", first.Token, nil, 200, &setup)
	if !strings.Contains(setup.URI, setup.Secret) || len(setup.Secret) != 32 {
		t.Fatalf("bad setup %+v", setup)
	}
	accountRequest(t, server.URL, "POST", "/api/account/2fa/enable", first.Token, map[string]string{"code": "000000"}, 400, nil)
	var enabled struct {
		RecoveryCodes []string       `json:"recoveryCodes"`
		Session       AccountSession `json:"session"`
	}
	enableCode := codeAt(t, setup.Secret, 0)
	accountRequest(t, server.URL, "POST", "/api/account/2fa/enable", first.Token, map[string]string{"code": enableCode}, 200, &enabled)
	if len(enabled.RecoveryCodes) != recoveryCodeCount || enabled.Session.Token == "" {
		t.Fatalf("bad enable reply %+v", enabled)
	}
	// Every earlier session ends; the caller continues with the new one.
	accountRequest(t, server.URL, "GET", "/api/account", other.Token, nil, 401, nil)
	accountRequest(t, server.URL, "GET", "/api/account", first.Token, nil, 401, nil)
	var info struct {
		TwoFactor         bool `json:"twoFactor"`
		RecoveryRemaining int  `json:"recoveryRemaining"`
	}
	accountRequest(t, server.URL, "GET", "/api/account", enabled.Session.Token, nil, 200, &info)
	if !info.TwoFactor || info.RecoveryRemaining != recoveryCodeCount {
		t.Fatalf("status %+v", info)
	}
	id, ok := store.authenticate("Bearer " + enabled.Session.Token)
	if !ok || id.Device != device.ID {
		t.Fatal("replacement session lost its device")
	}
	// The secret is sealed and recovery codes are hashed at rest.
	raw, err := os.ReadFile(store.userFile(creds.User))
	if err != nil || bytes.Contains(raw, []byte(setup.Secret)) || bytes.Contains(raw, []byte(strings.ReplaceAll(enabled.RecoveryCodes[0], "-", ""))) {
		t.Fatal("2FA secrets stored in the clear")
	}

	// Password alone no longer signs in.
	var reply loginReply
	accountRequest(t, server.URL, "POST", "/api/accounts/login", "", creds, 200, &reply)
	if !reply.TwoFactorRequired || reply.Token != "" || !tokenRule.MatchString(reply.Ticket) {
		t.Fatalf("expected a 2FA challenge, got %+v", reply)
	}
	// The code that enabled 2FA cannot be replayed.
	var failure apiError
	accountRequest(t, server.URL, "POST", "/api/accounts/login/2fa", "", map[string]string{"ticket": reply.Ticket, "code": enableCode}, 401, &failure)
	if failure.Code != "two_factor_invalid" {
		t.Fatalf("replayed code: %+v", failure)
	}
	var session AccountSession
	next := codeAt(t, setup.Secret, 1)
	accountRequest(t, server.URL, "POST", "/api/accounts/login/2fa", "", map[string]string{"ticket": reply.Ticket, "code": next}, 200, &session)
	accountRequest(t, server.URL, "GET", "/api/account", session.Token, nil, 200, nil)
	// A ticket is single use.
	accountRequest(t, server.URL, "POST", "/api/accounts/login/2fa", "", map[string]string{"ticket": reply.Ticket, "code": next}, 401, nil)

	// Recovery codes work once each.
	accountRequest(t, server.URL, "POST", "/api/accounts/login", "", creds, 200, &reply)
	accountRequest(t, server.URL, "POST", "/api/accounts/login/2fa", "", map[string]string{"ticket": reply.Ticket, "code": strings.ToUpper(enabled.RecoveryCodes[0])}, 200, &session)
	accountRequest(t, server.URL, "POST", "/api/accounts/login", "", creds, 200, &reply)
	accountRequest(t, server.URL, "POST", "/api/accounts/login/2fa", "", map[string]string{"ticket": reply.Ticket, "code": enabled.RecoveryCodes[0]}, 401, nil)
	accountRequest(t, server.URL, "POST", "/api/accounts/login/2fa", "", map[string]string{"ticket": reply.Ticket, "code": enabled.RecoveryCodes[1]}, 200, &session)

	// Regenerating replaces all codes.
	var regenerated struct {
		RecoveryCodes []string `json:"recoveryCodes"`
	}
	accountRequest(t, server.URL, "POST", "/api/account/2fa/recovery", session.Token, map[string]string{"code": enabled.RecoveryCodes[2]}, 200, &regenerated)
	if len(regenerated.RecoveryCodes) != recoveryCodeCount || store.twoFactorStatus(creds.User).RecoveryRemaining != recoveryCodeCount {
		t.Fatal("recovery codes not replaced")
	}
	accountRequest(t, server.URL, "POST", "/api/accounts/login", "", creds, 200, &reply)
	accountRequest(t, server.URL, "POST", "/api/accounts/login/2fa", "", map[string]string{"ticket": reply.Ticket, "code": enabled.RecoveryCodes[3]}, 401, nil)

	// Disabling needs the password and a code.
	accountRequest(t, server.URL, "POST", "/api/account/2fa/disable", session.Token, map[string]string{"password": "wrong", "code": regenerated.RecoveryCodes[0]}, 400, nil)
	accountRequest(t, server.URL, "POST", "/api/account/2fa/disable", session.Token, map[string]string{"password": creds.Password, "code": "123456"}, 400, nil)
	accountRequest(t, server.URL, "POST", "/api/account/2fa/disable", session.Token, map[string]string{"password": creds.Password, "code": regenerated.RecoveryCodes[0]}, 204, nil)
	var plain loginReply
	accountRequest(t, server.URL, "POST", "/api/accounts/login", "", creds, 200, &plain)
	if plain.TwoFactorRequired || plain.Token == "" {
		t.Fatal("2FA still required after disabling")
	}

	events, _, err := store.readAudit(AuditQuery{User: creds.User, Limit: 200})
	if err != nil {
		t.Fatal(err)
	}
	seen := map[string]bool{}
	for _, event := range events {
		seen[event.Type] = true
	}
	for _, want := range []string{"login", "login_failed", "2fa_enabled", "2fa_disabled", "2fa_recovery_regenerated", "device_bind"} {
		if !seen[want] {
			t.Errorf("audit log is missing %s", want)
		}
	}
}

func TestLoginLockoutAfterFiveFailures(t *testing.T) {
	store := accountsForTest(t)
	server := httptest.NewServer(NewServer(ServerConfig{Accounts: store}))
	defer server.Close()
	creds := Credentials{User: "locked@example.com", Password: "secret pass 1"}
	if err := store.register(creds); err != nil {
		t.Fatal(err)
	}
	wrong := Credentials{User: creds.User, Password: "wrong pass"}
	for range maxFailedAttempts - 1 {
		accountRequest(t, server.URL, "POST", "/api/accounts/login", "", wrong, 401, nil)
	}
	var failure apiError
	accountRequest(t, server.URL, "POST", "/api/accounts/login", "", wrong, 423, &failure)
	if failure.Code != "account_locked" {
		t.Fatalf("got %+v", failure)
	}
	// Even the right password is refused while locked.
	accountRequest(t, server.URL, "POST", "/api/accounts/login", "", creds, 423, nil)
	if err := store.updateRecord(creds.User, func(record *credentialRecord) error {
		record.LockedUntil = time.Now().Add(-time.Second).Unix()
		return nil
	}); err != nil {
		t.Fatal(err)
	}
	accountRequest(t, server.URL, "POST", "/api/accounts/login", "", creds, 200, nil)
	record, _ := store.readRecord(creds.User)
	if record.FailedAttempts != 0 || record.LockedUntil != 0 || record.LastLogin == 0 {
		t.Fatalf("success did not reset the counter: %+v", record)
	}
	// Wrong two-factor codes count too.
	var session AccountSession
	accountRequest(t, server.URL, "POST", "/api/accounts/login", "", creds, 200, &session)
	_, _, _ = enableTwoFactorForTest(t, server.URL, session.Token)
	var reply loginReply
	accountRequest(t, server.URL, "POST", "/api/accounts/login", "", creds, 200, &reply)
	for range maxFailedAttempts - 1 {
		accountRequest(t, server.URL, "POST", "/api/accounts/login/2fa", "", map[string]string{"ticket": reply.Ticket, "code": "000000"}, 401, nil)
	}
	accountRequest(t, server.URL, "POST", "/api/accounts/login/2fa", "", map[string]string{"ticket": reply.Ticket, "code": "000000"}, 423, nil)
	// The ticket is gone after the lock.
	accountRequest(t, server.URL, "POST", "/api/accounts/login/2fa", "", map[string]string{"ticket": reply.Ticket, "code": "000000"}, 401, nil)
	events, _, _ := store.readAudit(AuditQuery{User: creds.User, Type: "account_locked", Limit: 10})
	if len(events) != 2 {
		t.Fatalf("got %d lock events", len(events))
	}
}

func TestLegacyRecordsAndPasswordResetKeepTwoFactor(t *testing.T) {
	store := accountsForTest(t)
	user := "legacy@example.com"
	record, err := newCredential(user, "old password")
	if err != nil {
		t.Fatal(err)
	}
	// Records from older servers have no timestamps.
	if err := atomicJSON(store.userFile(user), record); err != nil {
		t.Fatal(err)
	}
	stored, _ := store.readRecord(user)
	if store.recordCreatedAt(user, stored) == 0 || stored.LastLogin != 0 {
		t.Fatal("legacy record should fall back to the file time")
	}
	if err := store.updateRecord(user, func(r *credentialRecord) error {
		r.TOTPSecret, r.RecoveryHashes, r.Disabled = "sealed", []string{"x"}, true
		return nil
	}); err != nil {
		t.Fatal(err)
	}
	if err := store.resetPassword(user, "new password"); err != nil {
		t.Fatal(err)
	}
	after, _ := store.readRecord(user)
	if after.TOTPSecret != "sealed" || len(after.RecoveryHashes) != 1 || !after.Disabled || after.SessionVersion == "" {
		t.Fatalf("password reset dropped account state: %+v", after)
	}
}

func TestQRLoginDoesNotAskForTwoFactor(t *testing.T) {
	store := accountsForTest(t)
	server := httptest.NewServer(NewServer(ServerConfig{Accounts: store}))
	defer server.Close()
	phone := seedAccountSession(t, store, server.URL, Credentials{User: "qr2fa@example.com", Password: "secret pass 1"})
	_, _, phone = enableTwoFactorForTest(t, server.URL, phone.Token)
	var pending struct {
		qrCredentials
	}
	accountRequest(t, server.URL, "POST", "/api/accounts/qr/start", "", qrDevice{Name: "Desk", Platform: "windows"}, 201, &pending)
	accountRequest(t, server.URL, "POST", "/api/accounts/qr/approve", phone.Token, qrCredentials{Code: pending.Code}, 204, nil)
	var desktop AccountSession
	accountRequest(t, server.URL, "POST", "/api/accounts/qr/claim", "", pending.qrCredentials, 200, &desktop)
	accountRequest(t, server.URL, "GET", "/api/account", desktop.Token, nil, 200, nil)
}

func TestAuditLogPagination(t *testing.T) {
	store := accountsForTest(t)
	base := time.Now().Unix() - 200
	for i := range 7 {
		user := "a@example.com"
		if i%2 == 1 {
			user = "b@example.com"
		}
		store.audit(AuditEvent{Time: base + int64(100+i), Type: "login", User: user})
	}
	store.audit(AuditEvent{Time: base + 200, Type: "admin_disable", User: "b@example.com", Actor: "a@example.com"})
	page, total, err := store.readAudit(AuditQuery{Limit: 3})
	if err != nil || total != 8 || len(page) != 3 || page[0].Time != base+200 || page[2].Time != base+105 {
		t.Fatalf("newest first: %+v %d %v", page, total, err)
	}
	page, total, _ = store.readAudit(AuditQuery{Offset: 6, Limit: 3})
	if total != 8 || len(page) != 2 || page[1].Time != base+100 {
		t.Fatalf("last page: %+v", page)
	}
	page, total, _ = store.readAudit(AuditQuery{User: "b@example.com", Type: "login", Limit: 10})
	if total != 3 || len(page) != 3 {
		t.Fatalf("filtered: %+v", page)
	}
	if _, total, _ = store.readAudit(AuditQuery{User: "a@example.com", Limit: 10}); total != 5 {
		t.Fatalf("actor filter: %d", total)
	}
}

func adminRequest(t *testing.T, serverURL, method, path, token string, want int, result any) {
	t.Helper()
	accountRequest(t, serverURL, method, path, token, nil, want, result)
}

func TestAdminConsoleRequiresTwoFactorAndManagesAccounts(t *testing.T) {
	store := accountsForTest(t)
	adminUser := "owner@example.com"
	server := httptest.NewServer(NewServer(ServerConfig{Accounts: store, AdminEmails: ParseAdminEmails(" Owner@Example.com ,bad, "),
		RelayOnly: false, MaxSession: time.Hour}))
	defer server.Close()
	admin := seedAccountSession(t, store, server.URL, Credentials{User: adminUser, Password: "admin pass 1"})
	userDevice := &LoginDevice{ID: strings.Repeat("b", 32), Name: "User PC", Platform: "windows"}
	user := seedAccountSession(t, store, server.URL, Credentials{User: "user@example.com", Password: "user pass 1", Device: userDevice})

	var failure apiError
	adminRequest(t, server.URL, "GET", "/admin/api/overview", "", 401, nil)
	adminRequest(t, server.URL, "GET", "/admin/api/overview", user.Token, 403, &failure)
	for _, endpoint := range []string{"devices", "accounts", "events", "sessions"} {
		adminRequest(t, server.URL, "GET", "/admin/api/"+endpoint, user.Token, 403, nil)
	}
	if failure.Code != "not_admin" {
		t.Fatalf("got %+v", failure)
	}
	adminRequest(t, server.URL, "GET", "/admin/api/overview", admin.Token, 403, &failure)
	if failure.Code != "admin_2fa_required" || !strings.Contains(failure.Error, "账号与安全") {
		t.Fatalf("got %+v", failure)
	}
	_, _, admin = enableTwoFactorForTest(t, server.URL, admin.Token)

	var overview struct {
		Accounts       int    `json:"accounts"`
		OnlineDevices  int    `json:"onlineDevices"`
		ActiveSessions int    `json:"activeSessions"`
		SMTP           string `json:"smtp"`
		Turn           bool   `json:"turn"`
	}
	adminRequest(t, server.URL, "GET", "/admin/api/overview", admin.Token, 200, &overview)
	if overview.Accounts != 2 || overview.SMTP != "none" || overview.Turn {
		t.Fatalf("overview %+v", overview)
	}
	var accounts []adminAccount
	adminRequest(t, server.URL, "GET", "/admin/api/accounts", admin.Token, 200, &accounts)
	if len(accounts) != 2 || accounts[0].Email != adminUser || !accounts[0].TwoFactor || !accounts[0].Admin ||
		accounts[1].Devices != 1 || accounts[1].CreatedAt == 0 || accounts[1].LastLogin == 0 {
		t.Fatalf("accounts %+v", accounts)
	}
	var devices []adminDevice
	adminRequest(t, server.URL, "GET", "/admin/api/devices", admin.Token, 200, &devices)
	if len(devices) != 1 || devices[0].ID != userDevice.ID || devices[0].User != "user@example.com" {
		t.Fatalf("devices %+v", devices)
	}
	var config map[string]any
	adminRequest(t, server.URL, "GET", "/admin/api/config", admin.Token, 200, &config)
	if config["maxSession"].(float64) != 3600 || config["accountLimit"].(float64) != DefaultMaxAccounts {
		t.Fatalf("config %+v", config)
	}

	// The admin cannot lock themselves out.
	adminRequest(t, server.URL, "POST", "/admin/api/accounts/"+adminUser+"/disable", admin.Token, 409, nil)
	adminRequest(t, server.URL, "POST", "/admin/api/accounts/nobody@example.com/disable", admin.Token, 404, nil)
	adminRequest(t, server.URL, "POST", "/admin/api/accounts/user@example.com/disable", admin.Token, 204, nil)
	accountRequest(t, server.URL, "GET", "/api/account", user.Token, nil, 401, nil)
	accountRequest(t, server.URL, "POST", "/api/accounts/login", "", Credentials{User: "user@example.com", Password: "user pass 1"}, 403, nil)
	adminRequest(t, server.URL, "POST", "/admin/api/accounts/user@example.com/enable", admin.Token, 204, nil)
	var again AccountSession
	accountRequest(t, server.URL, "POST", "/api/accounts/login", "", Credentials{User: "user@example.com", Password: "user pass 1"}, 200, &again)
	adminRequest(t, server.URL, "POST", "/admin/api/accounts/user@example.com/logout", admin.Token, 204, nil)
	accountRequest(t, server.URL, "GET", "/api/account", again.Token, nil, 401, nil)

	// Resetting 2FA turns it off and signs the account out.
	accountRequest(t, server.URL, "POST", "/api/accounts/login", "", Credentials{User: "user@example.com", Password: "user pass 1"}, 200, &again)
	_, _, again = enableTwoFactorForTest(t, server.URL, again.Token)
	adminRequest(t, server.URL, "POST", "/admin/api/accounts/user@example.com/reset-2fa", admin.Token, 204, nil)
	accountRequest(t, server.URL, "GET", "/api/account", again.Token, nil, 401, nil)
	if store.twoFactorStatus("user@example.com").Enabled {
		t.Fatal("2FA not reset")
	}
	adminRequest(t, server.URL, "POST", "/admin/api/devices/user@example.com/"+userDevice.ID+"/kick", admin.Token, 409, nil)
	adminRequest(t, server.URL, "DELETE", "/admin/api/devices/user@example.com/"+userDevice.ID, admin.Token, 204, nil)
	adminRequest(t, server.URL, "DELETE", "/admin/api/devices/user@example.com/"+userDevice.ID, admin.Token, 404, nil)

	var events struct {
		Events []AuditEvent `json:"events"`
		Total  int          `json:"total"`
	}
	adminRequest(t, server.URL, "GET", "/admin/api/events?user=user@example.com&limit=100", admin.Token, 200, &events)
	seen := map[string]bool{}
	for _, event := range events.Events {
		seen[event.Type] = true
		if strings.HasPrefix(event.Type, "admin_") && event.Actor != adminUser {
			t.Fatalf("admin event without actor: %+v", event)
		}
	}
	for _, want := range []string{"admin_disable", "admin_enable", "admin_logout", "admin_reset_2fa", "2fa_reset", "admin_remove_device", "login_failed"} {
		if !seen[want] {
			t.Errorf("missing %s in %+v", want, events.Events)
		}
	}
	adminRequest(t, server.URL, "GET", "/admin/api/events?type=admin_disable", admin.Token, 200, &events)
	if events.Total != 1 {
		t.Fatalf("type filter total %d", events.Total)
	}
	adminRequest(t, server.URL, "GET", "/admin/api/events?type=bogus", admin.Token, 400, nil)
}

func TestAdminListsAndEndsActiveSessions(t *testing.T) {
	store := accountsForTest(t)
	server := httptest.NewServer(NewServer(ServerConfig{Accounts: store, AdminEmails: []string{"admin@example.com"}, MaxSession: time.Minute}))
	defer server.Close()
	admin := seedAccountSession(t, store, server.URL, Credentials{User: "admin@example.com", Password: "admin pass 1"})
	_, _, admin = enableTwoFactorForTest(t, server.URL, admin.Token)

	// Start the socket deadline after account and two-factor setup.
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	host, err := Dial(ctx, server.URL, "host")
	if err != nil {
		t.Fatal(err)
	}
	defer host.CloseNow()
	ready, err := Read(ctx, host)
	if err != nil {
		t.Fatal(err)
	}
	viewer, err := Dial(ctx, server.URL, "controller")
	if err != nil {
		t.Fatal(err)
	}
	defer viewer.CloseNow()
	steps := []func() error{
		func() error { return Write(ctx, viewer, Message{Kind: "join", Code: ready.Code, Mode: ModeControl}) },
		func() error { _, err := Read(ctx, host); return err },   // request
		func() error { _, err := Read(ctx, viewer); return err }, // waiting
		func() error { return Write(ctx, host, Message{Kind: "approval", Mode: ModeControl}) },
		func() error { _, err := Read(ctx, host); return err },   // accepted
		func() error { _, err := Read(ctx, viewer); return err }, // accepted
		func() error { return Write(ctx, host, Message{Kind: "offer", SDP: "v=0 offer"}) },
		func() error { _, err := Read(ctx, viewer); return err },
		func() error { return Write(ctx, viewer, Message{Kind: "answer", SDP: "v=0 answer"}) },
		func() error { _, err := Read(ctx, host); return err },
	}
	for i, step := range steps {
		if err := step(); err != nil {
			t.Fatalf("step %d: %v", i, err)
		}
	}
	var sessions []activeSession
	deadline := time.Now().Add(3 * time.Second)
	for len(sessions) == 0 && time.Now().Before(deadline) {
		adminRequest(t, server.URL, "GET", "/admin/api/sessions", admin.Token, 200, &sessions)
		if len(sessions) == 0 {
			time.Sleep(20 * time.Millisecond)
		}
	}
	if len(sessions) != 1 || sessions[0].HostIP != "127.0.0.1" || sessions[0].ViewerIP != "127.0.0.1" || sessions[0].Kind != "code" || sessions[0].Mode != ModeControl {
		t.Fatalf("sessions %+v", sessions)
	}
	adminRequest(t, server.URL, "DELETE", "/admin/api/sessions/"+sessions[0].ID, admin.Token, 204, nil)
	if end, err := Read(ctx, viewer); err != nil || end.Kind != "end" {
		t.Fatalf("viewer got %+v %v", end, err)
	}
	deadline = time.Now().Add(3 * time.Second)
	for {
		events, _, _ := store.readAudit(AuditQuery{Type: "session_end", Limit: 5})
		if len(events) == 1 {
			if events[0].ViewerIP != "127.0.0.1" || events[0].HostIP != "127.0.0.1" {
				t.Fatal("session audit missing IPs")
			}
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("session end not audited")
		}
		time.Sleep(20 * time.Millisecond)
	}
	for _, kind := range []string{"session_start", "admin_end_session"} {
		if events, _, _ := store.readAudit(AuditQuery{Type: kind, Limit: 5}); len(events) != 1 {
			t.Fatalf("missing %s", kind)
		}
	}
}

func TestAdminPageIsEmbeddedWithStrictPolicy(t *testing.T) {
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, "index.html"), []byte("flutter"), 0600); err != nil {
		t.Fatal(err)
	}
	handler := NewServer(ServerConfig{FlutterWebDirectory: dir})
	for _, path := range []string{"/admin", "/admin/", "/admin/admin.js", "/admin/admin-sort.js", "/admin/admin.css"} {
		rec := httptest.NewRecorder()
		handler.ServeHTTP(rec, httptest.NewRequest("GET", path, nil))
		if rec.Code != http.StatusOK || strings.Contains(rec.Header().Get("Content-Security-Policy"), "unsafe") {
			t.Fatalf("%s: %d %s", path, rec.Code, rec.Header().Get("Content-Security-Policy"))
		}
	}
	rec := httptest.NewRecorder()
	handler.ServeHTTP(rec, httptest.NewRequest("GET", "/admin", nil))
	if !strings.Contains(rec.Body.String(), "/admin/admin.js") {
		t.Fatal("admin page missing")
	}
}
