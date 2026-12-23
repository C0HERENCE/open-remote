// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package signal

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"embed"
	"errors"
	"fmt"
	"io/fs"
	"log/slog"
	"net"
	"net/http"
	"strings"
	"sync"
	"time"

	"github.com/coder/websocket"
	sigproto "github.com/pepedd864/open-remote/internal/signal/proto"
)

//go:embed web/*
var webFiles embed.FS

const codeAlphabet = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"

const (
	pairTTL        = 5 * time.Minute
	consentTTL     = 45 * time.Second
	negotiationTTL = 25 * time.Second
)

// directTimeout is just below the 11 seconds after which ICE gives up.
var directTimeout = 10 * time.Second

// pathReportVersion is the first app version whose host sends path reports.
const pathReportVersion = "0.3.1"

type ServerConfig struct {
	RelayStats        *RelayStats
	TrustedProxy      net.IP
	IssueICE          func(time.Time) []ICEServer
	RelayOnly         bool
	RelayDisabled     bool // IssueICE hands out no TURN; shown in /admin
	RelayVideoBitrate int
	MaxSession        time.Duration
	MaxConnections    int // WebSockets open at once; 0 means DefaultMaxConnections
	HostKey           string
	Accounts          *AccountStore
	Mailer            MailSender
	// AdminEmails may use /admin (each needs two-factor sign-in on).
	AdminEmails      []string
	UpdatesDirectory string
	Compatibility    Compatibility
	// FlutterWebDirectory optionally serves a separately built Flutter viewer.
	// The embedded legacy client remains available at the root path.
	FlutterWebDirectory string
}

type broker struct {
	window         relayWindow
	diagnostics    *slog.Logger
	mobile         map[string]*mobilePair
	config         ServerConfig
	mu             sync.Mutex
	rooms          map[string]*room
	attempts       map[string]map[string]int
	nextWindow     time.Time
	connections    chan struct{}
	devices        map[string]*liveDevice
	takeovers      map[string]takeoverLease
	watchers       map[*watcher]struct{}
	passwordChecks chan struct{}
	qrMu           sync.Mutex
	qrRequests     map[string]*qrRequest
	captchas       *captchaStore
	emailCodes     *emailCodeStore
	resetCodes     *emailCodeStore
	resetMailSlots chan struct{}
	toolJobs       map[string]*toolJob
	toolTunnels    map[string]*toolTunnel
	toolStreams    map[string]*toolStream
	assistFailures map[string]*assistFailureWindow
	assistTargets  map[string]*assistFailureWindow
	appRequests    map[string]*appCatalogWaiter
	appCatalogs    map[string]*cachedAppCatalog
	started        time.Time
	sessions       map[string]*activeSession
	deviceUpdates  map[string]*deviceUpdate
}

type room struct {
	joined  chan joinRequest
	expires time.Time
}

type joinRequest struct {
	sessionSources
	metrics        *pathState
	onPaired       func(string, *peer)
	onUnpaired     func()
	trickle        bool
	handoff        bool
	restart        bool
	viewer         *peer
	mode           string
	profile        string
	relayOnly      bool
	done           chan struct{}
	viewerIdentity identity
	source         string
	requester      *DeviceLabel
	requesterUser  string
	account        bool
	assist         bool
	verified       bool
	hostUser       string
	hostDeviceID   string
	hostName       string
	valid          func() bool
}

type peer struct {
	sourceIP string
	ws       *websocket.Conn
	in       chan Message
	done     chan struct{}
}

func NewServer(config ServerConfig) http.Handler { h, _ := newServer(config); return h }
func newServer(config ServerConfig) (http.Handler, *broker) {
	if config.Compatibility.ServerVersion == "" {
		config.Compatibility.ServerVersion = serverBuildVersion()
	}
	if config.MaxSession <= 0 {
		config.MaxSession = 4 * time.Hour
	}
	if config.MaxConnections <= 0 {
		config.MaxConnections = DefaultMaxConnections
	}
	b := &broker{
		config: config, rooms: make(map[string]*room), attempts: make(map[string]map[string]int),
		connections: make(chan struct{}, config.MaxConnections), devices: make(map[string]*liveDevice), takeovers: make(map[string]takeoverLease), watchers: make(map[*watcher]struct{}),
		passwordChecks: make(chan struct{}, 4), qrRequests: make(map[string]*qrRequest),
		captchas: newCaptchaStore(), emailCodes: newEmailCodeStore(),
		resetCodes: newEmailCodeStore(), resetMailSlots: make(chan struct{}, 8),
		toolJobs: make(map[string]*toolJob), toolTunnels: make(map[string]*toolTunnel),
		toolStreams:    make(map[string]*toolStream),
		assistFailures: make(map[string]*assistFailureWindow),
		appRequests:    make(map[string]*appCatalogWaiter),
		appCatalogs:    make(map[string]*cachedAppCatalog),
		started:        time.Now(),
		sessions:       make(map[string]*activeSession),
		deviceUpdates:  make(map[string]*deviceUpdate),
	}
	if config.RelayStats != nil {
		go b.pollRelay(*config.RelayStats)
	}
	mux := http.NewServeMux()
	mux.HandleFunc("GET /healthz", func(w http.ResponseWriter, _ *http.Request) { w.Write([]byte("ok\n")) })
	mux.HandleFunc("GET /api/compatibility", b.compatibility)
	mux.HandleFunc("GET /api/host", b.host)
	mux.HandleFunc("GET /api/controller", b.controller)
	mux.HandleFunc("GET /api/account/host", b.accountHost)
	mux.HandleFunc("GET /api/account/files", b.accountFilesHost)
	mux.HandleFunc("GET /api/account/terminal", func(w http.ResponseWriter, r *http.Request) {
		b.accountPresenceWithSuffix(w, r, false, terminalKeySuffix)
	})
	mux.HandleFunc("GET /api/account/display", b.accountDisplayHost)
	mux.HandleFunc("GET /api/account/presence", b.accountControllerPresence)
	mux.HandleFunc("GET /api/account/events", b.accountEvents)
	mux.HandleFunc("POST /api/accounts/captcha", b.createCaptcha)
	mux.HandleFunc("POST /api/accounts/register/code", b.sendRegisterCode)
	mux.HandleFunc("POST /api/accounts/register", b.accountCredentials)
	mux.HandleFunc("POST /api/accounts/password/reset/code", b.sendResetCode)
	mux.HandleFunc("POST /api/accounts/password/reset", b.resetAccountPassword)
	mux.HandleFunc("POST /api/accounts/login", b.accountCredentials)
	mux.HandleFunc("GET /api/account", b.account)
	mux.HandleFunc("GET /api/account/notifications", b.accountNotifications)
	mux.HandleFunc("GET /api/account/devices", b.accountDevices)
	mux.HandleFunc("PATCH /api/account/devices/{id}", b.renameAccountDevice)
	mux.HandleFunc("DELETE /api/account/devices/{id}", b.removeAccountDevice)
	mux.HandleFunc("POST /api/account/devices/{id}/takeover", b.takeOverDevice)
	mux.HandleFunc("POST /api/account/devices/{id}/disconnect", b.disconnectDevice)
	mux.HandleFunc("GET /api/account/devices/{id}/assist", b.getDeviceAssist)
	mux.HandleFunc("PUT /api/account/devices/{id}/assist", b.updateDeviceAssist)
	mux.HandleFunc("POST /api/account/devices/{id}/assist/refresh", b.refreshDeviceAssistCode)
	mux.HandleFunc("GET /api/account/favorites", b.listAccountFavorites)
	mux.HandleFunc("POST /api/account/favorites", b.addAccountFavorite)
	mux.HandleFunc("PATCH /api/account/favorites/{assistId}", b.updateAccountFavorite)
	mux.HandleFunc("DELETE /api/account/favorites/{assistId}", b.removeAccountFavorite)
	mux.HandleFunc("GET /api/account/devices/{id}/wallpaper", b.getWallpaper)
	mux.HandleFunc("PUT /api/account/devices/{id}/wallpaper", b.putWallpaper)
	mux.HandleFunc("DELETE /api/account/devices/{id}/wallpaper", b.deleteWallpaper)
	mux.HandleFunc("GET /api/account/devices/{id}/apps", b.listDeviceApps)
	mux.HandleFunc("POST /api/account/devices/{id}/apps/catalog", b.submitDeviceAppsCatalog)
	mux.HandleFunc("GET /api/account/devices/{id}/quick-launch", b.getQuickLaunch)
	mux.HandleFunc("PUT /api/account/devices/{id}/quick-launch", b.putQuickLaunch)
	mux.HandleFunc("DELETE /api/account/devices/{id}/quick-launch/{appId}", b.removeQuickLaunch)
	mux.HandleFunc("GET /api/account/devices/{id}/quick-launch/icons/{hash}", b.getQuickLaunchIcon)
	mux.HandleFunc("DELETE /api/account/session", b.logout)
	mux.HandleFunc("POST /api/account/devices/{id}/tools", b.requestDeviceTool)
	mux.HandleFunc("GET /api/account/devices/{id}/update", b.deviceUpdateStatus)
	mux.HandleFunc("POST /api/account/devices/{id}/update", b.requestDeviceUpdate)
	mux.HandleFunc("PUT /api/account/device-update", b.reportDeviceUpdate)
	mux.HandleFunc("PUT /api/account/tools/requests/{id}", b.answerDeviceTool)
	mux.HandleFunc("GET /api/account/tools/tunnels/{id}", b.connectToolTunnel)
	mux.HandleFunc("DELETE /api/account/tools/tunnels/{id}", b.stopToolTunnel)
	mux.HandleFunc("GET /api/account/tools/streams/{id}", b.connectToolStream)
	mux.HandleFunc("POST /api/accounts/login/2fa", b.loginTwoFactor)
	mux.HandleFunc("GET /api/account/2fa", b.getTwoFactor)
	mux.HandleFunc("POST /api/account/2fa/setup", b.setupTwoFactor)
	mux.HandleFunc("POST /api/account/2fa/enable", b.enableTwoFactor)
	mux.HandleFunc("POST /api/account/2fa/disable", b.disableTwoFactor)
	mux.HandleFunc("POST /api/account/2fa/recovery", b.regenerateRecoveryCodes)
	b.registerAdmin(mux)
	if config.UpdatesDirectory != "" {
		mux.HandleFunc("GET /updates/macos/{architecture}/{asset}", b.macUpdate)
	}
	assets, _ := fs.Sub(webFiles, "web")
	mux.HandleFunc("POST /api/accounts/qr/start", b.startQR)
	mux.HandleFunc("POST /api/accounts/qr/info", b.infoQR)
	mux.HandleFunc("POST /api/accounts/qr/approve", b.approveQR)
	mux.HandleFunc("POST /api/accounts/qr/claim", b.claimQR)
	mux.HandleFunc("POST /api/accounts/qr/cancel", b.cancelQR)
	// The phone QR approval page is standalone and always embedded.
	mux.HandleFunc("GET /authorize", func(w http.ResponseWriter, r *http.Request) {
		http.ServeFileFS(w, r, assets, "authorize.html")
	})
	for _, name := range []string{"authorize.css", "authorize.js", "icon-192.png", "icon-512.png"} {
		mux.HandleFunc("GET /"+name, func(w http.ResponseWriter, r *http.Request) {
			http.ServeFileFS(w, r, assets, name)
		})
	}
	if config.FlutterWebDirectory != "" {
		// The Flutter client is the web app; /app/ is kept for old links.
		mux.Handle("GET /", http.FileServer(http.Dir(config.FlutterWebDirectory)))
		mux.HandleFunc("GET /app/", func(w http.ResponseWriter, r *http.Request) {
			http.Redirect(w, r, "/", http.StatusPermanentRedirect)
		})
		mux.HandleFunc("GET /app", func(w http.ResponseWriter, r *http.Request) {
			http.Redirect(w, r, "/", http.StatusPermanentRedirect)
		})
	} else {
		mux.HandleFunc("GET /{$}", func(w http.ResponseWriter, r *http.Request) {
			http.ServeFileFS(w, r, assets, "index.html")
		})
	}
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Cache-Control", "no-store")
		w.Header().Set("X-Content-Type-Options", "nosniff")
		w.Header().Set("Referrer-Policy", "no-referrer")
		csp := "default-src 'self'; script-src 'self'; style-src 'self'; img-src 'self'; media-src 'self' blob:; connect-src 'self'; object-src 'none'; base-uri 'none'; frame-ancestors 'none'; form-action 'self'"
		if config.FlutterWebDirectory != "" && !strings.HasPrefix(r.URL.Path, "/authorize") && !strings.HasPrefix(r.URL.Path, "/admin") {
			// Flutter's local CanvasKit needs Wasm compilation and its renderer
			// sets inline styles. The QR approval page keeps the strict policy.
			csp = "default-src 'self'; script-src 'self' 'wasm-unsafe-eval'; style-src 'self' 'unsafe-inline'; img-src 'self' data: blob:; font-src 'self' data:; media-src 'self' blob:; connect-src 'self'; object-src 'none'; base-uri 'self'; frame-ancestors 'none'; form-action 'self'"
		}
		w.Header().Set("Content-Security-Policy", csp)
		mux.ServeHTTP(w, r)
	}), b
}

// DefaultMaxConnections bounds the WebSockets open at once unless
// ServerConfig.MaxConnections says otherwise. An online device holds up
// to four (presence, host, files, terminal), plus one per viewer. Each needs a
// file descriptor, so keep the service's LimitNOFILE above this.
const DefaultMaxConnections = 1024

func (b *broker) upgrade(w http.ResponseWriter, r *http.Request) (*peer, func()) {
	select {
	case b.connections <- struct{}{}:
	default:
		slog.Warn("connections_full", "ev", "connections_full", "limit", cap(b.connections))
		w.Header().Set(sigproto.ReasonHeader, sigproto.ErrServerFull)
		w.Header().Set("Retry-After", "10")
		http.Error(w, "服务器连接数已满", http.StatusServiceUnavailable)
		return nil, nil
	}
	conn, err := websocket.Accept(w, r, nil)
	if err != nil {
		<-b.connections
		return nil, nil
	}
	conn.SetReadLimit(messageLimit)
	ctx, cancel := context.WithCancel(r.Context())
	// Buffer enough incoming messages to absorb a burst of up to 64 initial
	// trickle ICE candidates (see restartExchange) plus control messages
	// without readLoop disconnecting the peer on backpressure.
	p := &peer{sourceIP: b.clientIP(r), ws: conn, in: make(chan Message, 72), done: make(chan struct{})}
	go p.readLoop(ctx)
	return p, func() { cancel(); conn.CloseNow(); <-b.connections }
}

func (p *peer) readLoop(ctx context.Context) {
	defer close(p.done)
	for {
		msg, err := Read(ctx, p.ws)
		if err != nil {
			return
		}
		select {
		case p.in <- msg:
		case <-ctx.Done():
			return
		default:
			return
		}
	}
}

func (p *peer) send(ctx context.Context, msg Message) error {
	ctx, cancel := context.WithTimeout(ctx, 3*time.Second)
	defer cancel()
	return Write(ctx, p.ws, msg)
}

// endCause cancels a pairing and names the reason for its viewer.
type endCause string

func (c endCause) Error() string { return string(c) }

// expect also returns a message of another kind, with an error.
func expect(ctx context.Context, from, other *peer, kind string) (Message, error) {
	var otherClosed <-chan struct{}
	if other != nil {
		otherClosed = other.done
	}
	select {
	case msg := <-from.in:
		if msg.Kind == kind {
			return msg, nil
		}
		return msg, errors.New("unexpected message")
	case <-from.done:
	case <-otherClosed:
	case <-ctx.Done():
	}
	return Message{}, errors.New("peer closed or timed out")
}

func (b *broker) makeRoom() (string, *room) {
	b.mu.Lock()
	defer b.mu.Unlock()
	for {
		var random [10]byte
		if _, err := rand.Read(random[:]); err != nil {
			return "", nil
		}
		for i, n := range random {
			random[i] = codeAlphabet[n&31]
		}
		code := string(random[:])
		if b.rooms[code] == nil {
			r := &room{joined: make(chan joinRequest, 1), expires: time.Now().Add(pairTTL)}
			b.rooms[code] = r
			return code, r
		}
	}
}

func (b *broker) host(w http.ResponseWriter, r *http.Request) {
	if b.config.HostKey != "" {
		configured := sha256.Sum256([]byte("Bearer " + b.config.HostKey))
		received := sha256.Sum256([]byte(r.Header.Get("Authorization")))
		if subtle.ConstantTimeCompare(received[:], configured[:]) != 1 {
			http.Error(w, "invalid host key", http.StatusUnauthorized)
			return
		}
	}
	p, closeConn := b.upgrade(w, r)
	if p == nil {
		return
	}
	defer closeConn()
	code, entry := b.makeRoom()
	if entry == nil {
		return
	}
	defer func() {
		b.mu.Lock()
		if b.rooms[code] == entry {
			delete(b.rooms, code)
		}
		b.mu.Unlock()
		// If the viewer claimed the code as this host exited, release its handler.
		select {
		case abandoned := <-entry.joined:
			close(abandoned.done)
		default:
		}
	}()
	ctx := r.Context()
	if p.send(ctx, Message{Kind: "ready", Code: code, Expires: entry.expires.Unix()}) != nil {
		return
	}
	wait, cancel := context.WithDeadline(ctx, entry.expires)
	defer cancel()
	select {
	case request := <-entry.joined:
		defer close(request.done)
		b.pair(ctx, p, request)
	case <-p.done:
	case <-wait.Done():
		p.send(ctx, Message{Kind: "error", Error: "配对码已过期，请重新创建"})
	}
}

func (b *broker) controller(w http.ResponseWriter, r *http.Request) {
	if !b.admit("controller", b.requestIP(r)) {
		http.Error(w, "尝试次数过多", http.StatusTooManyRequests)
		return
	}
	p, closeConn := b.upgrade(w, r)
	if p == nil {
		return
	}
	defer closeConn()
	ctx := r.Context()
	wait, cancel := context.WithTimeout(ctx, 8*time.Second)
	msg, err := expect(wait, p, nil, "join")
	cancel()
	if err != nil {
		return
	}
	if msg.Mode != ModeView && msg.Mode != ModeControl && msg.Mode != ModeFiles && msg.Mode != ModeTerminal && msg.Mode != ModeDisplay {
		return
	}
	if msg.Profile == "" {
		msg.Profile = "balanced"
	}
	if _, ok := VideoProfile(msg.Profile); !ok {
		return
	}
	if msg.Target != "" {
		authorization := r.Header.Get("Authorization")
		// Browsers cannot set an Authorization header on a WebSocket. Accept the
		// session in the initial message too, without placing it in the URL.
		if authorization == "" && msg.Token != "" {
			authorization = "Bearer " + msg.Token
		}
		id, ok := b.config.Accounts.authenticate(authorization)
		if !ok || msg.Code != "" || msg.AssistTarget != "" {
			p.send(ctx, Message{Kind: "error", Error: "请登录后再连接账号设备"})
			return
		}
		if msg.ResumeID != "" {
			b.resumeMobile(ctx, p, id, msg)
			return
		}
		request := joinRequest{trickle: msg.Trickle, handoff: msg.Handoff, restart: msg.ICERestart, viewer: p, mode: msg.Mode, profile: msg.Profile, relayOnly: msg.RelayOnly, source: msg.Source, done: make(chan struct{})}
		var err error
		if msg.Mode == ModeDisplay {
			err = b.selectDisplay(id, msg, request)
		} else {
			err = b.selectDevice(id, msg.Target, request)
			if err == errAccountHostBusy && b.retrySameController(ctx, id, msg.Target, request) {
				err = errAccountHostUnavailable
			}
			if err == errAccountHostUnavailable && (msg.Mode == ModeView || msg.Mode == ModeControl) &&
				(!request.restart || id.Device != "" && id.Device == request.source) {
				err = b.awaitHostRegistration(ctx, id, msg.Target, request)
			}
		}
		if err != nil {
			failure := Message{Kind: "error", Error: err.Error(), ErrorCode: compatibilityErrorCode(err)}
			switch err {
			case errAccountHostUnavailable:
				failure.ErrorCode = "account_host_unavailable"
			case errAccountHostBusy:
				failure.ErrorCode = "account_host_busy"
			case errAccountHostDisabled:
				failure.ErrorCode = "account_host_disabled"
			case errDeviceOffline:
				failure.ErrorCode = sigproto.ErrDeviceOffline
			}
			b.logger().Warn("join_failed", "ev", "join_failed", "mode", msg.Mode, "relayOnly", msg.RelayOnly, "reason", failure.ErrorCode)
			p.send(ctx, failure)
			return
		}
		select {
		case <-request.done:
			// Give a live viewer a brief moment to read the queued "end" frame
			// and close its socket before closeConn calls CloseNow.
			select {
			case <-p.done:
			case <-time.After(250 * time.Millisecond):
			}
		case <-p.done:
		case <-ctx.Done():
		}
		return
	}
	if msg.Mode == ModeTerminal {
		p.send(ctx, Message{Kind: "error", Error: "终端仅限同账号已登录设备"})
		return
	}
	if msg.Mode == ModeDisplay {
		p.send(ctx, Message{Kind: "error", Error: "无线副屏需要同账号设备邀请"})
		return
	}
	if msg.AssistTarget != "" {
		authorization := r.Header.Get("Authorization")
		if authorization == "" && msg.Token != "" {
			authorization = "Bearer " + msg.Token
		}
		id, ok := b.config.Accounts.authenticate(authorization)
		if !ok || msg.Code != "" {
			p.send(ctx, Message{Kind: "error", Error: "请登录后再发起远程协助"})
			return
		}
		request := joinRequest{restart: msg.ICERestart, viewer: p, mode: msg.Mode, profile: msg.Profile, relayOnly: msg.RelayOnly, source: msg.Source, done: make(chan struct{})}
		if err := b.selectAssistDevice(id, msg, request); err != nil {
			code := assistCredentialErrorCode(err)
			if updateCode := compatibilityErrorCode(err); updateCode != "" {
				code = updateCode
			} else if code == "" {
				switch err {
				case errAccountHostBusy:
					code = "account_host_busy"
				case errDeviceOffline:
					code = sigproto.ErrDeviceOffline
				}
			}
			p.send(ctx, Message{Kind: "error", Error: err.Error(), ErrorCode: code})
			return
		}
		select {
		case <-request.done:
			// Give a live viewer a brief moment to read the queued "end" frame
			// and close its socket before closeConn calls CloseNow.
			select {
			case <-p.done:
			case <-time.After(250 * time.Millisecond):
			}
		case <-p.done:
		case <-ctx.Done():
		}
		return
	}
	if msg.Mode == ModeFiles {
		p.send(ctx, Message{Kind: "error", Error: "文件传输需要通过账号设备或远程协助连接"})
		return
	}
	code := strings.ToUpper(strings.ReplaceAll(strings.ReplaceAll(strings.TrimSpace(msg.Code), "-", ""), " ", ""))
	request := joinRequest{restart: msg.ICERestart, viewer: p, mode: msg.Mode, profile: msg.Profile, relayOnly: msg.RelayOnly, done: make(chan struct{})}
	b.mu.Lock()
	entry := b.rooms[code]
	valid := entry != nil && time.Now().Before(entry.expires)
	if valid {
		delete(b.rooms, code)
		entry.joined <- request
	}
	b.mu.Unlock()
	if !valid {
		p.send(ctx, Message{Kind: "error", Error: "配对码无效、已使用或已过期"})
		return
	}
	select {
	case <-request.done:
	case <-p.done:
	case <-ctx.Done():
	}
}

func (b *broker) admit(operation, key string) bool {
	b.mu.Lock()
	defer b.mu.Unlock()
	now := time.Now()
	if !now.Before(b.nextWindow) {
		clear(b.attempts)
		b.nextWindow = now.Add(time.Minute)
	}
	bucket := b.attempts[operation]
	if bucket == nil {
		bucket = make(map[string]int)
		b.attempts[operation] = bucket
	}
	count, exists := bucket[key]
	if (!exists && len(bucket) >= 4096) || count >= 60 {
		return false
	}
	bucket[key] = count + 1
	return true
}

func (b *broker) pair(ctx context.Context, host *peer, request joinRequest) {
	viewer := request.viewer
	end := Message{Kind: "end"}
	// Always deliver "end" using a fresh bounded context so takeover/disconnect
	// cancellation still notifies the displaced viewer (preventing auto-rejoin)
	// and resident host cleanly before freeing the slot.
	defer func() {
		endCtx, endCancel := context.WithTimeout(context.Background(), 500*time.Millisecond)
		defer endCancel()
		if viewer != nil {
			if cause := endCause(""); errors.As(context.Cause(ctx), &cause) {
				end = Message{Kind: "end", ErrorCode: string(cause)}
			}
			_ = viewer.send(endCtx, end)
		}
		if host != nil {
			select {
			case <-host.done:
			default:
				_ = host.send(endCtx, Message{Kind: "end"})
			}
		}
		if request.onUnpaired != nil {
			request.onUnpaired()
		}
	}()
	if request.valid != nil && !request.valid() {
		viewer.send(ctx, Message{Kind: "error", Error: "账号登录已失效"})
		return
	}
	if host.send(ctx, Message{
		Kind:          "request",
		Mode:          request.mode,
		Profile:       request.profile,
		Account:       request.account,
		Assist:        request.assist,
		Verified:      request.verified,
		Source:        request.source,
		Requester:     request.requester,
		RequesterUser: request.requesterUser,
	}) != nil || viewer.send(ctx, Message{Kind: "waiting"}) != nil {
		return
	}
	requested := time.Now()
	b.logger().Info("session_request", "ev", "session_request", "sessionKind", sessionKind(request), "mode", request.mode, "relayOnly", request.relayOnly)
	consent, stopConsent := context.WithTimeout(ctx, consentTTL)
	approval, err := expect(consent, host, viewer, "approval")
	consentTimeout := consent.Err() == context.DeadlineExceeded
	stopConsent()
	validApproval := false
	if err == nil {
		if request.mode == ModeTerminal {
			validApproval = request.account && !request.assist && approval.Mode == ModeTerminal && !approval.Files && !approval.Clipboard && !approval.Audio
		} else if request.mode == ModeFiles {
			validApproval = approval.Mode == ModeFiles && approval.Files && !approval.Clipboard && !approval.Audio
		} else if request.mode == ModeDisplay {
			validApproval = approval.Mode == ModeDisplay && !approval.Files && !approval.Clipboard && !approval.Audio
		} else {
			validApproval = (approval.Mode == ModeView || (approval.Mode == ModeControl && request.mode == ModeControl)) && !(approval.Clipboard && approval.Mode != ModeControl)
		}
	}
	if !validApproval {
		reason := "denied"
		switch {
		case consentTimeout:
			reason = "approval_timeout"
		case err != nil:
			reason = "approval_failed"
		case approval.Mode == "deny":
			reason = "denied"
		default:
			reason = "approval_mismatch"
		}
		b.logger().Warn("approval_failed", "ev", "approval_failed", "sessionKind", sessionKind(request), "mode", request.mode, "reason", reason, "waitMs", time.Since(requested).Milliseconds())
		viewer.send(ctx, Message{Kind: "error", Error: "被控端拒绝连接或确认超时"})
		return
	}
	b.logger().Info("session_approved", "ev", "session_approved", "sessionKind", sessionKind(request), "mode", approval.Mode, "waitMs", time.Since(requested).Milliseconds())
	if request.valid != nil && !request.valid() {
		viewer.send(ctx, Message{Kind: "error", Error: "账号登录已失效"})
		return
	}
	var hostICE, viewerICE []ICEServer
	if b.config.IssueICE != nil {
		expires := time.Now().Add(b.config.MaxSession + 10*time.Minute)
		hostICE, viewerICE = b.config.IssueICE(expires), b.config.IssueICE(expires)
	}
	if request.relayOnly && (!sigproto.HasTURN(hostICE) || !sigproto.HasTURN(viewerICE)) {
		_ = viewer.send(ctx, Message{Kind: "error", Error: "服务器未配置可用的 TURN 中转"})
		_ = host.send(ctx, Message{Kind: "error", Error: "服务器未配置可用的 TURN 中转"})
		return
	}
	approved := Message{Kind: "accepted", ICERestart: request.restart && approval.ICERestart && (approval.Mode == ModeControl || approval.Mode == ModeView), Mode: approval.Mode, Profile: request.profile, RelayOnly: b.config.RelayOnly || request.relayOnly, Audio: approval.Audio, Clipboard: approval.Clipboard, Files: approval.Files}
	approved.Trickle = request.trickle && approval.Trickle && request.account && !request.assist && approved.ICERestart
	request.handoff = request.handoff && approval.Handoff
	ticket, attach, unregister := b.enableHandoff(request, approved)
	defer unregister()
	approved.Handoff = ticket != ""
	request.metrics = &pathState{host: username(hostICE), viewer: username(viewerICE)}
	approved.PathReports = request.mode != ModeDisplay
	approved.ICEServers = hostICE
	approved.RelayVideoBitrate = b.config.RelayVideoBitrate
	if host.send(ctx, approved) != nil {
		return
	}
	approved.PathReports = false
	approved.ResumeID = ticket
	approved.ICEServers = viewerICE
	approved.RelayVideoBitrate = 0
	if viewer.send(ctx, approved) != nil {
		return
	}

	var gather, relay int64
	failure := func(reason string) {
		b.logger().Warn("negotiation_failed", "ev", "negotiation_failed", "sessionKind", sessionKind(request), "mode", approval.Mode, "reason", reason, "gatherMs", gather, "relayMs", relay)
	}
	for _, step := range []struct {
		from, to *peer
		kind     string
	}{{host, viewer, "offer"}, {viewer, host, "answer"}} {
		wait, cancel := context.WithTimeout(ctx, negotiationTTL)
		msg, err := expect(wait, step.from, step.to, step.kind)
		timeout := wait.Err() == context.DeadlineExceeded
		cancel()
		if err != nil {
			if step.from == host && msg.Kind == "end" {
				end = sigproto.EndReason(msg)
			}
			if timeout {
				failure(step.kind + "_timeout")
			} else {
				failure(step.kind + "_failed")
			}
			return
		}
		if !strings.HasPrefix(msg.SDP, "v=0") || len(msg.SDP) > 48<<10 {
			failure("sdp_invalid")
			return
		}
		forward := Message{Kind: step.kind, SDP: msg.SDP}
		if step.kind == "offer" && msg.GatherMs != nil && *msg.GatherMs >= 0 && *msg.GatherMs <= 9000 {
			forward.GatherMs = msg.GatherMs
			gather = *msg.GatherMs
			if msg.RelayMs != nil && *msg.RelayMs >= 0 && *msg.RelayMs <= *msg.GatherMs {
				forward.RelayMs = msg.RelayMs
				relay = *msg.RelayMs
			}
		}
		if step.to.send(ctx, forward) != nil {
			failure("sdp_forward_failed")
			return
		}
	}
	if request.assist && request.mode != ModeFiles {
		defer func() {
			if b.config.Accounts.rotateAssistTempCodeAfterSession(request.hostUser, request.hostDeviceID, time.Now()) {
				b.devicesChanged(request.hostUser)
			}
		}()
	}

	if request.onPaired != nil {
		request.onPaired(approval.Mode, viewer)
	}
	// Without a relay an unreachable pair fails after about 11 seconds. Name the
	// reason before the viewer gives up: released viewers cannot tell it.
	var unreachable <-chan time.Time
	if b.config.RelayDisabled && b.hostReportsPath(request) {
		timer := time.NewTimer(directTimeout)
		defer timer.Stop()
		unreachable = timer.C
	}
	restarts := restartExchange{trickle: approved.Trickle, relayOnly: approved.RelayOnly}
	viewerDone, viewerIn := viewer.done, viewer.in
	var grace <-chan time.Time
	active, cancel := context.WithTimeout(ctx, b.config.MaxSession)
	defer cancel()
	reason := "normal_close"
	validRestart := func() bool {
		if request.valid == nil || request.valid() {
			return true
		}
		reason = "auth_invalidated"
		return false
	}
	defer func() {
		switch reason {
		case "host_disconnected", "host_ping_timeout":
			end.ErrorCode = sigproto.ErrHostDisconnected
		case "max_session_timeout":
			end.ErrorCode = sigproto.ErrSessionLimit
		case "admin_cancelled":
			end.ErrorCode = sigproto.ErrAdminEnded
		case "auth_invalidated":
			end.ErrorCode = sigproto.ErrAuthInvalidated
		}
	}()
	if request.mode != ModeDisplay {
		request.sessionSources = sessionSources{ViewerIP: viewer.sourceIP, HostIP: host.sourceIP}
		if id := request.viewerIdentity; id.Device != "" {
			b.config.Accounts.recordSource(id.User, id.Device, viewer.sourceIP)
		}
		finish := b.trackSession(request, approval.Mode, cancel)
		defer func() { finish(reason, restarts.generation) }()
	}
	ticker := time.NewTicker(15 * time.Second)
	defer ticker.Stop()
	for {
		select {
		case <-active.Done():
			if active.Err() == context.DeadlineExceeded {
				reason = "max_session_timeout"
			} else if ctx.Err() == nil {
				reason = "admin_cancelled"
			}
			return
		case <-host.done:
			reason = "host_disconnected"
			return
		case <-unreachable:
			reason = "no_direct_path"
			end = Message{Kind: "end", ErrorCode: sigproto.ErrHostFailed, Error: sigproto.DirectOnlyFailure}
			return
		case <-grace:
			reason = "handoff_grace_expired"
			return
		case <-viewerDone:
			if !approved.Handoff {
				reason = "viewer_disconnected"
				return
			}
			viewerDone, viewerIn = nil, nil
			grace = time.After(4 * time.Second)
		case next := <-attach:
			if restarts.pending || next.generation != restarts.generation || !request.valid() {
				next.viewer.ws.CloseNow()
				continue
			}
			if next.viewer.send(active, Message{Kind: "resumed", Generation: restarts.generation}) != nil {
				continue
			}
			old := viewer
			viewer = next.viewer
			b.moveViewer(request, viewer.sourceIP)
			viewerDone, viewerIn, grace = viewer.done, viewer.in, nil
			request.onPaired(approval.Mode, viewer)
			old.ws.CloseNow()
		case msg := <-host.in:
			if msg.Kind == "path-report" {
				unreachable = nil
				b.report(request.metrics, msg.PathReport, time.Now())
				continue
			}
			if msg.Kind == "end" {
				end = sigproto.EndReason(msg)
				if end.ErrorCode != "" {
					reason = end.ErrorCode
				}
				return
			}
			// For negotiated mobile sessions the moving endpoint gathers and
			// offers first, concurrently with the new signaling connection.
			if approved.Handoff && msg.Kind == "restart-request" && grace != nil {
				continue
			}
			if !approved.ICERestart || !restarts.forward(active, msg, !approved.Handoff, viewer, validRestart) {
				if reason != "auth_invalidated" {
					reason = "host_ice_restart_failed"
				}
				return
			}
		case msg := <-viewerIn:
			if msg.Kind == "end" {
				return
			}
			if !approved.ICERestart || !restarts.forward(active, msg, approved.Handoff, host, validRestart) {
				if reason != "auth_invalidated" {
					reason = "viewer_ice_restart_failed"
				}
				return
			}
		case <-ticker.C:
			if request.valid != nil && !request.valid() {
				reason = "auth_invalidated"
				return
			}
			if ping(active, host) != nil {
				reason = "host_ping_timeout"
				return
			}
			if approved.Handoff {
				// A half-open controller must never block the replacement socket.
				if grace == nil {
					go pingMobile(active, viewer)
				}
			} else if ping(active, viewer) != nil {
				reason = "viewer_ping_timeout"
				return
			}
		}
	}
}

// hostReportsPath tells whether the host announces its route within a second or
// two of connecting. Silence from older hosts proves nothing.
func (b *broker) hostReportsPath(request joinRequest) bool {
	if (request.mode != ModeControl && request.mode != ModeView) || request.hostDeviceID == "" {
		return false
	}
	b.mu.Lock()
	defer b.mu.Unlock()
	base := request.hostUser + "/" + request.hostDeviceID
	for _, suffix := range []string{hostKeySuffix, ""} {
		if entry := b.devices[base+suffix]; entry != nil && validAppVersion(entry.device.AppVersion) {
			return !versionBelow(entry.device.AppVersion, pathReportVersion)
		}
	}
	return false
}

func ping(ctx context.Context, p *peer) error {
	ctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	return p.ws.Ping(ctx)
}

func ValidateICEURL(raw, scheme string) error {
	value, suffix, ok := strings.Cut(raw, ":")
	if ok && value == scheme {
		address, query, _ := strings.Cut(suffix, "?")
		host, port, err := net.SplitHostPort(address)
		validTransport := scheme == "turn" && (query == "transport=udp" || query == "transport=tcp")
		if err == nil && host != "" && port != "" && !strings.ContainsAny(host, " /#@") && (query == "" || validTransport) {
			return nil
		}
	}
	return fmt.Errorf("expected %s:host:port", scheme)
}
