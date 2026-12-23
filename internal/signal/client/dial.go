// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package client

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/http"
	"net/url"
	"regexp"
	"strconv"
	"strings"
	"time"

	"github.com/coder/websocket"
	"github.com/coder/websocket/wsjson"

	"github.com/pepedd864/open-remote/internal/appenv"
	"github.com/pepedd864/open-remote/internal/signal/proto"
)

var serverPrefix = regexp.MustCompile(`^(/[A-Za-z0-9_-]+)*/?$`)

// Endpoint accepts an HTTPS origin, or HTTP on literal loopback or LAN for development.
func Endpoint(origin, role string) (string, error) {
	u, err := url.Parse(origin)
	if err != nil || u.Hostname() == "" || u.User != nil || u.ForceQuery || u.RawQuery != "" || u.Fragment != "" || !serverPrefix.MatchString(u.EscapedPath()) {
		return "", fmt.Errorf("服务器地址必须是 HTTPS 站点地址")
	}
	if u.Scheme == "https" {
		u.Scheme = "wss"
	} else if u.Scheme == "http" && (IsLoopback(u.Hostname()) || isLocalNetwork(u.Hostname())) {
		u.Scheme = "ws"
	} else {
		return "", fmt.Errorf("外部服务器必须启用 HTTPS")
	}
	if role != "host" && role != "controller" && role != "account/host" && role != "account/terminal" && role != "account/files" && role != "account/display" && role != "account/presence" && role != "account/events" {
		return "", fmt.Errorf("无效的连接角色")
	}
	u.Path = strings.TrimSuffix(u.Path, "/") + "/api/" + role
	return u.String(), nil
}

func IsLoopback(host string) bool {
	if strings.EqualFold(host, "localhost") {
		return true
	}
	ip := net.ParseIP(host)
	return ip != nil && ip.IsLoopback()
}

// isLocalNetwork accepts a self-hosted server on the LAN without TLS: a
// private or link-local address, or a .local (mDNS) name.
func isLocalNetwork(host string) bool {
	if strings.HasSuffix(strings.ToLower(strings.TrimSuffix(host, ".")), ".local") {
		return true
	}
	ip := net.ParseIP(host)
	return ip != nil && (ip.IsPrivate() || ip.IsLinkLocalUnicast())
}

func Dial(ctx context.Context, origin, role string) (*websocket.Conn, error) {
	return dial(ctx, origin, role, nil)
}

func LocalCapability(origin, token string) bool {
	return len(token) == 64 && strings.HasPrefix(token, "lan:") && strings.HasPrefix(origin, "http://127.0.0.1:")
}

func DialAuthorized(ctx context.Context, origin, role, token string) (*websocket.Conn, error) {
	options := &websocket.DialOptions{HTTPHeader: make(http.Header)}
	if token != "" {
		options.HTTPHeader.Set("Authorization", "Bearer "+token)
	}
	if strings.HasPrefix(token, "lan:") {
		endpoint, err := Endpoint(origin, role)
		if err != nil || !LocalCapability(origin, token) {
			return nil, errors.New("无效的本地会话")
		}
		options.HTTPClient = &http.Client{Transport: &http.Transport{}, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
		conn, _, err := websocket.Dial(ctx, endpoint, options)
		if err == nil {
			conn.SetReadLimit(proto.MessageLimit)
		}
		return conn, err
	}
	return dial(ctx, origin, role, options)
}

func dial(ctx context.Context, origin, role string, options *websocket.DialOptions) (*websocket.Conn, error) {
	return dialWithRoute(ctx, origin, role, options, nil)
}

func dialWithRoute(ctx context.Context, origin, role string, options *websocket.DialOptions, route routeDialer) (*websocket.Conn, error) {
	endpoint, err := Endpoint(origin, role)
	if err != nil {
		return nil, err
	}
	if options == nil {
		options = &websocket.DialOptions{}
	}
	clients, ordered, err := signalHTTPClients()
	if err != nil {
		return nil, err
	}
	// Only an initial, non-proxied controller upgrade can supply a warm client.
	if route == nil && !ordered && role == "controller" && options.HTTPClient != nil {
		clients = []*http.Client{options.HTTPClient}
	}
	for index, client := range clients {
		if route != nil {
			// A handoff must not inherit idle connections from the old path.
			// Preserve proxy selection and certificate verification.
			base, _ := client.Transport.(*http.Transport)
			if base == nil {
				base = http.DefaultTransport.(*http.Transport)
			}
			transport := base.Clone()
			transport.DialContext = route
			client.Transport = transport
			defer transport.CloseIdleConnections()
		}
		options.HTTPClient = client
		attempt := ctx
		cancel := func() {}
		if ordered && len(clients) > 1 {
			limit := 3 * time.Second
			if deadline, ok := ctx.Deadline(); ok {
				share := time.Until(deadline) / time.Duration(len(clients)-index)
				if share < limit {
					limit = share
				}
			}
			if limit <= 0 {
				return nil, ctx.Err()
			}
			attempt, cancel = context.WithTimeout(ctx, limit)
		}
		conn, response, failure := websocket.Dial(attempt, endpoint, options)
		cancel()
		if failure == nil {
			conn.SetReadLimit(proto.MessageLimit)
			return conn, nil
		}
		client.CloseIdleConnections()
		if errors.Is(failure, errProxyAuth) || strings.Contains(failure.Error(), "no acceptable authentication methods") ||
			strings.Contains(failure.Error(), "unsupported authentication method") {
			return nil, fmt.Errorf("系统代理需要身份验证，暂不支持")
		}
		var verification *tls.CertificateVerificationError
		var unknownAuthority x509.UnknownAuthorityError
		if errors.As(failure, &verification) || errors.As(failure, &unknownAuthority) {
			return nil, fmt.Errorf("无法验证信令服务器证书")
		}
		if response != nil {
			if response.StatusCode == http.StatusProxyAuthRequired {
				return nil, fmt.Errorf("系统代理需要身份验证，暂不支持")
			}
			if response.StatusCode == http.StatusUnauthorized {
				if role == "host" {
					return nil, fmt.Errorf("服务器要求有效的主机注册密钥")
				}
				return nil, fmt.Errorf("账号登录已失效")
			}
			return nil, refused(response, failure) // An actual server/proxy response is not a route failure.
		}
		if !ordered || len(clients) == 1 {
			return nil, failure
		}
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
	}
	return nil, fmt.Errorf("信令连接失败，系统代理列表均不可用")
}

// ServerError is an HTTP answer that refused the WebSocket upgrade.
type ServerError struct {
	Code   string // proto.ErrServerFull or proto.ErrServerUnavailable
	Status int
	cause  error
}

func (e *ServerError) Error() string {
	if e.Code == proto.ErrServerFull {
		return "服务器连接数已满，请稍后再试"
	}
	return fmt.Sprintf("服务器暂时不可用，请稍后再试（HTTP %d）", e.Status)
}

func (e *ServerError) Unwrap() error { return e.cause }

func refused(response *http.Response, failure error) error {
	if response.Header.Get(proto.ReasonHeader) == proto.ErrServerFull {
		return &ServerError{Code: proto.ErrServerFull, Status: response.StatusCode, cause: failure}
	}
	if response.StatusCode >= 500 {
		return &ServerError{Code: proto.ErrServerUnavailable, Status: response.StatusCode, cause: failure}
	}
	return failure
}

var errProxyAuth = errors.New("代理需要身份验证")

// OPENREMOTE_PROXY_ROUTES is an ordered, credential-free PAC snapshot from the
// macOS app. DIRECT is only attempted if explicitly present in that snapshot.
func signalHTTPClients() ([]*http.Client, bool, error) {
	mode := appenv.Get("PROXY_MODE")
	if mode == "" {
		return []*http.Client{newSignalHTTPClient(nil, false)}, false, nil
	}
	var routes []string
	switch mode {
	case "direct":
		routes = []string{"direct"}
	case "proxy":
		routes = []string{appenv.Get("PROXY_URL")}
	case "routes":
		encoded := appenv.Get("PROXY_ROUTES")
		if len(encoded) > 8192 || json.Unmarshal([]byte(encoded), &routes) != nil || len(routes) == 0 || len(routes) > 16 {
			return nil, true, fmt.Errorf("代理设置无效")
		}
	default:
		return nil, true, fmt.Errorf("代理设置无效")
	}
	clients := make([]*http.Client, 0, len(routes))
	for _, route := range routes {
		if route == "direct" {
			clients = append(clients, newSignalHTTPClient(nil, true))
			continue
		}
		proxy, err := url.Parse(route)
		if err != nil || proxy.Hostname() == "" || proxy.Port() == "" || proxy.User != nil ||
			(proxy.Scheme != "http" && proxy.Scheme != "socks5") || proxy.RawQuery != "" || proxy.Fragment != "" || proxy.Path != "" {
			return nil, true, fmt.Errorf("代理设置无效")
		}
		port, err := strconv.Atoi(proxy.Port())
		if err != nil || port < 1 || port > 65535 {
			return nil, true, fmt.Errorf("代理设置无效")
		}
		clients = append(clients, newSignalHTTPClient(proxy, true))
	}
	return clients, true, nil
}

func newSignalHTTPClient(proxy *url.URL, explicit bool) *http.Client {
	client := &http.Client{CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	if explicit {
		transport := http.DefaultTransport.(*http.Transport).Clone()
		transport.Proxy = nil
		if proxy != nil {
			transport.Proxy = http.ProxyURL(proxy)
			transport.OnProxyConnectResponse = func(_ context.Context, _ *url.URL, _ *http.Request, response *http.Response) error {
				if response.StatusCode == http.StatusProxyAuthRequired {
					return errProxyAuth
				}
				return nil
			}
		}
		client.Transport = transport
	}
	return client
}

// Used by isolated transport probes as well as the signaling client.
func signalHTTPClient() (*http.Client, error) {
	clients, _, err := signalHTTPClients()
	if err != nil {
		return nil, err
	}
	return clients[0], nil
}

func Read(ctx context.Context, conn *websocket.Conn) (proto.Message, error) {
	var msg proto.Message
	err := wsjson.Read(ctx, conn, &msg)
	return msg, err
}

func Write(ctx context.Context, conn *websocket.Conn, msg proto.Message) error {
	return wsjson.Write(ctx, conn, msg)
}
