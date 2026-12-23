// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package main

import (
	"context"
	_ "embed"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"log"
	"net"
	"net/http"
	"net/url"
	"os"
	osSignal "os/signal"
	"runtime"
	"runtime/debug"
	"strconv"
	"strings"
	"syscall"
	"time"

	"github.com/pepedd864/open-remote/internal/agent"
	"github.com/pepedd864/open-remote/internal/appenv"
	"github.com/pepedd864/open-remote/internal/appupdate"
	"github.com/pepedd864/open-remote/internal/devicetools"
	"github.com/pepedd864/open-remote/internal/filetransfer"
	"github.com/pepedd864/open-remote/internal/hostio"
	"github.com/pepedd864/open-remote/internal/lan"
	"github.com/pepedd864/open-remote/internal/linuxhost"
	"github.com/pepedd864/open-remote/internal/logging"
	"github.com/pepedd864/open-remote/internal/signal"
	"github.com/pepedd864/open-remote/internal/terminal"
	"github.com/pepedd864/open-remote/internal/turnrelay"
	"github.com/pepedd864/open-remote/internal/viewer"
	"github.com/pepedd864/open-remote/internal/winsvc"
)

var (
	buildVersion = "dev"
	buildCommit  = ""
	buildDate    = ""
)

//go:embed licenses.txt
var licenseNotices string

const mainUsage = `usage: open-remote <command> [args]

commands:
  ctl                control the running OpenRemote desktop app
  signal             run the signaling, account, and admin web server
  relay              run the built-in TURN/STUN relay server
  generate-secret    generate a random secret for TURN_SECRET / HOST_KEY
  host               run or manage the Linux X11 host daemon
  service            run or manage the Windows background service
  licenses           show GPLv3, source location and third-party notices
  version            print version and build information
  help [command]     show help (try: open-remote ctl -h)

internal (launched automatically by the desktop app):
  agent | viewer | files-host | files-client | terminal-host | terminal-client | device-tools | app-update`

func versionString() string {
	ver := buildVersion
	commit := buildCommit
	dirty := false
	if info, ok := debug.ReadBuildInfo(); ok {
		if ver == "dev" && info.Main.Version != "" && info.Main.Version != "(devel)" {
			ver = strings.TrimPrefix(info.Main.Version, "v")
		}
		for _, s := range info.Settings {
			switch s.Key {
			case "vcs.revision":
				if commit == "" && len(s.Value) >= 7 {
					commit = s.Value[:7]
				}
			case "vcs.modified":
				dirty = s.Value == "true"
			}
		}
	}
	var meta []string
	if commit != "" {
		if dirty {
			commit += "-dirty"
		}
		meta = append(meta, commit)
	}
	if buildDate != "" {
		meta = append(meta, buildDate)
	}
	meta = append(meta, runtime.GOOS+"/"+runtime.GOARCH)
	return fmt.Sprintf("open-remote %s (%s)", ver, strings.Join(meta, ", "))
}

func main() {
	ctx, cancel := osSignal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer cancel()
	if len(os.Args) < 2 {
		fmt.Fprintln(os.Stderr, mainUsage)
		os.Exit(2)
	}
	command, args := os.Args[1], os.Args[2:]
	// An elevated worker must not write logs to a caller-controlled path.
	if runtime.GOOS != "windows" || (command != "service" && command != "app-update") {
		logging.Start(os.Getenv("OPENREMOTE_LOG_DIR"), command)
	}
	defer func() {
		if v := recover(); v != nil {
			logging.Event("panic")
			logging.Flush()
			_, _ = os.Stderr.Write(debug.Stack())
			panic(v) // runtime also writes all goroutines directly to the crash FD
		}
		logging.Event("ended")
		logging.Flush()
	}()
	var err error
	switch command {
	case "-h", "--help", "help":
		if len(args) > 0 && args[0] == "ctl" {
			fmt.Println(ctlUsage)
		} else {
			fmt.Println(mainUsage)
		}
		return
	case "licenses":
		fmt.Print(licenseNotices)
		return
	case "-v", "--version", "version":
		fmt.Println(versionString())
		return
	case "generate-secret":
		fmt.Println(turnrelay.NewSecret())
	case "ctl":
		if err := runCtl(args); err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
	case "lan":
		err = lan.Run(ctx, os.Stdin, os.Stdout)
	case "device-tools":
		err = devicetools.Run(ctx, os.Stdin, os.Stdout)
	case "app-update":
		err = appupdate.Run(ctx, args, os.Stdout)
	case "signal":
		err = serve(ctx, args)
	case "relay":
		err = relay(ctx, args)
	case "agent":
		flags := flag.NewFlagSet(command, flag.ExitOnError)
		origin := flags.String("server", "http://127.0.0.1:8080", "signaling origin")
		resident := flags.Bool("resident", false, "keep an account desktop agent registered between sessions")
		account := flags.Bool("account", false, "read account device and session token from stdin")
		codecs := flags.String("codecs", "h264", "video codecs the native host can encode")
		h264Hardware := flags.Bool("h264-hardware", false, "the host has an H.264 hardware encoder")
		multiScreen := flags.Bool("multiscreen", false, "allow native capture of multiple displays")
		windowRemote := flags.Bool("window-remote", false, "allow native capture of individual windows")
		prepareVideo := flags.Bool("prepare-video", false, "initialize the native encoder before binding the video track")
		flags.Parse(args)
		// The persistent Windows transport does no encoding. Limit the number
		// of concurrent Go workers retaining per-thread Winsock and timer state
		// across ICE gathers. Respect explicitly configured parallelism.
		if runtime.GOOS == "windows" && *resident && os.Getenv("GOMAXPROCS") == "" && runtime.GOMAXPROCS(0) > 4 {
			runtime.GOMAXPROCS(4)
		}
		err = agent.Run(ctx, agent.Config{Origin: *origin, Resident: *resident, HostKey: appenv.Get("HOST_KEY"), Account: *account, IncludeLoopback: isLocalOrigin(*origin), Codecs: hostio.ParseCodecs(*codecs), PrepareVideo: *prepareVideo, MultiScreen: *multiScreen, WindowRemote: *windowRemote, HardwareH264: *h264Hardware}, os.Stdin, os.Stdout)
		if err != nil && !errors.Is(err, context.Canceled) {
			_ = json.NewEncoder(os.Stdout).Encode(agent.Event{Kind: "error", Error: err.Error()})
		}
	case "viewer":
		flags := flag.NewFlagSet(command, flag.ExitOnError)
		origin := flags.String("server", "http://127.0.0.1:8080", "signaling origin")
		codecs := flags.String("codecs", "h264", "video codecs the native viewer can decode")
		flags.Parse(args)
		viewer.DecodableCodecs = hostio.ParseCodecs(*codecs)
		err = viewer.Run(ctx, *origin, isLocalOrigin(*origin), os.Stdin, os.Stdout)
	case "terminal-host", "terminal-client":
		flags := flag.NewFlagSet(command, flag.ExitOnError)
		origin := flags.String("server", "http://127.0.0.1:8080", "signaling origin")
		flags.Parse(args)
		err = terminal.Run(ctx, *origin, command == "terminal-host", isLocalOrigin(*origin), os.Stdin, os.Stdout)
	case "files-host":
		flags := flag.NewFlagSet(command, flag.ExitOnError)
		origin := flags.String("server", "http://127.0.0.1:8080", "signaling origin")
		flags.Parse(args)
		err = filetransfer.RunFilesHost(ctx, filetransfer.SessionConfig{Origin: *origin, IncludeLoopback: isLocalOrigin(*origin)}, os.Stdin, os.Stdout)
	case "files-client":
		flags := flag.NewFlagSet(command, flag.ExitOnError)
		origin := flags.String("server", "http://127.0.0.1:8080", "signaling origin")
		flags.Parse(args)
		err = filetransfer.RunFilesClient(ctx, filetransfer.SessionConfig{Origin: *origin, IncludeLoopback: isLocalOrigin(*origin)}, os.Stdin, os.Stdout)
	case "host":
		err = linuxhost.RunCLI(ctx, args)
	case "service":
		err = winsvc.Main(ctx, args)
	default:
		err = fmt.Errorf("unknown command %q", command)
	}
	if err != nil && !errors.Is(err, context.Canceled) {
		logging.Event("error")
		logging.Flush()
		log.Print(err)
		if command == "service" && len(args) > 0 && (args[0] == "install" || args[0] == "vdd-install") {
			os.Exit(winsvc.InstallExitCode(err))
		}
		os.Exit(1)
	}
}

func serve(ctx context.Context, args []string) error {
	flags := flag.NewFlagSet("signal", flag.ExitOnError)
	listen := flags.String("listen", "127.0.0.1:8080", "HTTP listen address")
	auditDays := flags.Int("audit-retention-days", signal.DefaultAuditDays, "days of audit events to retain")
	proxyIP := flags.String("trusted-proxy-ip", "", "IP of a reverse proxy that overwrites X-Real-IP")
	maxAccounts := flags.Int("max-accounts", signal.DefaultMaxAccounts, "accounts the server registers at most")
	maxConnections := flags.Int("max-connections", signal.DefaultMaxConnections, "WebSockets open at once; an online device uses up to four, and each needs a file descriptor")
	accountDir := flags.String("account-dir", "", "persistent directory for accounts and devices")
	updatesDir := flags.String("updates-dir", "", "directory containing macOS release manifests and ZIP packages")
	serverVersion := flags.String("server-version", "", "published signal server version")
	minController := flags.String("minimum-controller-version", "", "minimum compatible controller app version")
	minHost := flags.String("minimum-host-version", "", "minimum compatible host app version")
	forceUpdate := flags.Bool("force-host-update", false, "update opted-in hosts below the minimum version")
	flutterWebDir := flags.String("flutter-web-dir", "", "optional Flutter web build served at /")
	stun := flags.String("stun-url", "", "optional STUN URL: stun:host:port")
	turn := flags.String("turn-url", "", "optional TURN URL: turn:host:port?transport=udp")
	turnTCP := flags.String("turn-tcp-url", "", "optional TCP TURN URL: turn:host:port?transport=tcp")
	statsURL := flags.String("relay-stats-url", "", "loopback relay /stats URL")
	relayOnly := flags.Bool("relay-only", false, "require TURN for both peers")
	noRelay := flags.Bool("disable-relay", false, "never offer TURN: peers connect directly or not at all, overriding -turn-url")
	relayKbps := flags.Int("relay-video-kbps", 0, "optional administrator safety limit for TURN video (kbps, 0 disables this override)")
	maxSession := flags.Duration("max-session", 4*time.Hour, "maximum connected session time (up to 24h)")
	flags.Parse(args)
	compatibility := signal.Compatibility{
		ServerVersion: *serverVersion, MinimumController: *minController, MinimumHost: *minHost,
		ForceHostUpdate: *forceUpdate,
	}
	if err := compatibility.Validate(); err != nil {
		return err
	}
	var trustedProxy net.IP
	if *proxyIP != "" {
		trustedProxy = net.ParseIP(*proxyIP)
		if trustedProxy == nil || trustedProxy.IsUnspecified() {
			return fmt.Errorf("trusted proxy must be a single IP address")
		}
	}
	if *flutterWebDir != "" {
		info, err := os.Stat(*flutterWebDir)
		if err != nil || !info.IsDir() {
			return fmt.Errorf("invalid Flutter web directory")
		}
		if info, err = os.Stat(*flutterWebDir + "/index.html"); err != nil || !info.Mode().IsRegular() {
			return fmt.Errorf("Flutter web directory is missing index.html")
		}
	}
	if *maxSession <= 0 || *maxSession > 24*time.Hour {
		return fmt.Errorf("invalid maximum session length")
	}
	if *relayKbps != 0 && (*relayKbps < 400 || *relayKbps > 10000) {
		return fmt.Errorf("relay video budget must be 0 or 400–10000 kbps")
	}
	hostKey := appenv.Get("HOST_KEY")
	listenerHost, _, err := net.SplitHostPort(*listen)
	if err != nil {
		return err
	}
	if (hostKey != "" || !loopbackHost(listenerHost)) && len(hostKey) < 32 {
		return fmt.Errorf("OPENREMOTE_HOST_KEY must contain at least 32 bytes when exposing the broker")
	}
	if *maxAccounts < 1 || *maxConnections < 1 {
		return fmt.Errorf("max-accounts and max-connections must be positive")
	}
	if *noRelay && *relayOnly {
		return fmt.Errorf("disable-relay and relay-only exclude each other")
	}
	secret := appenv.Get("TURN_SECRET")
	var turnURLs []string
	for _, raw := range []string{*turn, *turnTCP} {
		if raw == "" {
			continue
		}
		if err := signal.ValidateICEURL(raw, "turn"); err != nil {
			return err
		}
		turnURLs = append(turnURLs, raw)
	}
	if len(turnURLs) != 0 && len(secret) < 32 {
		return fmt.Errorf("OPENREMOTE_TURN_SECRET must contain at least 32 bytes")
	}
	if *relayOnly && len(turnURLs) == 0 {
		return fmt.Errorf("relay-only requires TURN")
	}
	if *noRelay {
		turnURLs = nil
		log.Print("relay disabled: sessions connect directly or fail")
	}
	if *stun != "" {
		if err := signal.ValidateICEURL(*stun, "stun"); err != nil {
			return err
		}
	}
	var accounts *signal.AccountStore
	if *accountDir != "" {
		accounts, err = signal.OpenAccounts(*accountDir)
		if err == nil {
			accounts.SetMaxAccounts(*maxAccounts)
			err = accounts.StartAuditRetention(ctx, *auditDays)
		}
		if err != nil {
			return fmt.Errorf("open account store: %w", err)
		}
	}
	mailer, err := mailerFromEnv(accounts != nil && loopbackHost(listenerHost) && trustedProxy == nil && hostKey == "")
	if err != nil {
		return fmt.Errorf("configure SMTP mailer: %w", err)
	}
	adminEmails := signal.ParseAdminEmails(appenv.Get("ADMIN_EMAILS"))
	if len(adminEmails) > 0 {
		log.Printf("admin console enabled at /admin for %d account(s)", len(adminEmails))
	}
	var stats *signal.RelayStats
	if *statsURL != "" {
		u, parseErr := url.Parse(*statsURL)
		if parseErr != nil || u.Scheme != "http" || !net.ParseIP(u.Hostname()).IsLoopback() || u.User != nil || u.Path != "/stats" || len(secret) < 32 {
			return fmt.Errorf("relay stats requires loopback http /stats URL and TURN secret")
		}
		stats = &signal.RelayStats{Context: ctx, URL: *statsURL, Token: turnrelay.StatsToken(secret)}
	}
	broker := signal.NewServer(signal.ServerConfig{RelayStats: stats, TrustedProxy: trustedProxy, RelayOnly: *relayOnly, RelayDisabled: *noRelay, RelayVideoBitrate: *relayKbps * 1000, MaxSession: *maxSession, MaxConnections: *maxConnections, HostKey: hostKey, Accounts: accounts, Mailer: mailer, AdminEmails: adminEmails, UpdatesDirectory: *updatesDir, Compatibility: compatibility, FlutterWebDirectory: *flutterWebDir, IssueICE: func(expiry time.Time) []signal.ICEServer {
		var servers []signal.ICEServer
		if *stun != "" {
			servers = append(servers, signal.ICEServer{URLs: []string{*stun}})
		}
		if len(turnURLs) > 0 {
			user, pass := turnrelay.Credentials(secret, expiry)
			servers = append(servers, signal.ICEServer{URLs: turnURLs, Username: user, Credential: pass})
		}
		return servers
	}})
	srv := &http.Server{Addr: *listen, Handler: broker, ReadHeaderTimeout: 5 * time.Second, IdleTimeout: 60 * time.Second, MaxHeaderBytes: 16 << 10, BaseContext: func(net.Listener) context.Context { return ctx }}
	srv.ConnContext = signal.LegacyProxyContext(*listen, *accountDir, trustedProxy)
	go func() {
		<-ctx.Done()
		stop, cancel := context.WithTimeout(context.Background(), 3*time.Second)
		defer cancel()
		_ = srv.Shutdown(stop)
	}()
	listener, err := net.Listen("tcp", *listen)
	if err != nil {
		return err
	}
	log.Printf("signal listening on %s", listener.Addr())
	if err = srv.Serve(listener); errors.Is(err, http.ErrServerClosed) {
		return nil
	}
	return err
}

func relay(ctx context.Context, args []string) error {
	flags := flag.NewFlagSet("relay", flag.ExitOnError)
	listen := flags.String("listen", "127.0.0.1:3478", "TURN listen address (IPv4)")
	bind := flags.String("relay-bind", "127.0.0.1", "bind address for allocated UDP sockets")
	publicIP := flags.String("public-ip", "", "public IPv4 address advertised in allocations")
	minPort := flags.Uint("min-port", 49160, "lowest allocation port")
	maxPort := flags.Uint("max-port", 49259, "highest allocation port")
	tcp := flags.Bool("tcp", false, "also accept TURN clients over TCP")
	statsListen := flags.String("stats-listen", "", "loopback address for authenticated relay stats")
	testLoopback := flags.Bool("local-test", false, "allow relay to loopback when all bind addresses are loopback")
	flags.Parse(args)
	if *minPort > 65535 || *maxPort > 65535 {
		return fmt.Errorf("invalid relay port range")
	}
	r, err := turnrelay.Open(turnrelay.Config{StatsListen: *statsListen, Listen: *listen, RelayBind: *bind, PublicIP: net.ParseIP(*publicIP), MinPort: uint16(*minPort), MaxPort: uint16(*maxPort), Secret: appenv.Get("TURN_SECRET"), TCP: *tcp, AllowLoopback: *testLoopback})
	if err != nil {
		return err
	}
	defer r.Close()
	log.Printf("TURN listening on %s (TCP=%t)", r.Addr, *tcp)
	<-ctx.Done()
	return nil
}

func loopbackHost(host string) bool { return host == "localhost" || net.ParseIP(host).IsLoopback() }

func mailerFromEnv(allowDevLog bool) (signal.MailSender, error) {
	host := strings.TrimSpace(appenv.Get("SMTP_HOST"))
	if host == "" {
		if allowDevLog {
			log.Print("OPENREMOTE_SMTP_HOST not set on loopback; logging email verification codes to stderr")
			return signal.NewLogMailer(log.Printf), nil
		}
		return nil, nil
	}
	port := 0
	if rawPort := strings.TrimSpace(appenv.Get("SMTP_PORT")); rawPort != "" {
		parsed, err := strconv.Atoi(rawPort)
		if err != nil {
			return nil, fmt.Errorf("invalid OPENREMOTE_SMTP_PORT %q", rawPort)
		}
		port = parsed
	}
	return signal.NewSMTPMailer(signal.SMTPConfig{
		Host:     host,
		Port:     port,
		Username: appenv.Get("SMTP_USER"),
		Password: appenv.Get("SMTP_PASS"),
		From:     appenv.Get("SMTP_FROM"),
		TLSMode:  appenv.Get("SMTP_TLS"),
	})
}

func isLocalOrigin(origin string) bool {
	u, err := url.Parse(origin)
	return err == nil && loopbackHost(u.Hostname())
}
