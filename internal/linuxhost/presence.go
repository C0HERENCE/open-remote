// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package linuxhost

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/url"
	"strings"
	"sync"
	"time"

	"github.com/coder/websocket"
	"github.com/pepedd864/open-remote/internal/devicetools"
	sigclient "github.com/pepedd864/open-remote/internal/signal/client"
	sigproto "github.com/pepedd864/open-remote/internal/signal/proto"
)

const toolChunkBytes = 32 << 10

type approvedPort struct {
	port    int
	expires int64
}

type presenceRuntime struct {
	cfg     Config
	details *sigproto.DeviceDetails
	mu      sync.Mutex
	ports   map[string]approvedPort
}

// RunPresence keeps the /api/account/presence WebSocket open for a Linux host
// and serves incoming device-tool operations (port mapping, WoL, power).
func RunPresence(ctx context.Context, cfg Config, details *sigproto.DeviceDetails) error {
	rt := &presenceRuntime{
		cfg:     cfg,
		details: details,
		ports:   make(map[string]approvedPort),
	}
	backoff := 500 * time.Millisecond
	for {
		err := rt.serveOnce(ctx, &backoff)
		if ctx.Err() != nil {
			return ctx.Err()
		}
		if err != nil {
			log.Printf("linux-host presence: %v (retrying in %s)", err, backoff)
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(backoff):
		}
		backoff = min(15*time.Second, backoff*2)
	}
}

func (r *presenceRuntime) serveOnce(ctx context.Context, backoff *time.Duration) error {
	dialCtx, stopDial := context.WithTimeout(ctx, 10*time.Second)
	ws, err := sigclient.DialAuthorized(dialCtx, r.cfg.Server, "account/presence", r.cfg.Token)
	stopDial()
	if err != nil {
		return fmt.Errorf("dial presence: %w", err)
	}
	defer ws.CloseNow()

	dev := sigproto.Device{
		ID:             r.cfg.DeviceID,
		Name:           r.cfg.DeviceName,
		Platform:       "linux",
		Accepts:        false,
		Tools:          true,
		WakeInterfaces: devicetools.Interfaces(),
		Details:        r.details,
	}
	regCtx, stopReg := context.WithTimeout(ctx, 8*time.Second)
	err = sigclient.Write(regCtx, ws, sigproto.Message{
		Kind:            "register",
		ReplacePresence: true,
		Device:          &dev,
	})
	stopReg()
	if err != nil {
		return fmt.Errorf("register presence: %w", err)
	}

	readyCtx, stopReady := context.WithTimeout(ctx, 8*time.Second)
	ready, err := sigclient.Read(readyCtx, ws)
	stopReady()
	if err != nil {
		return fmt.Errorf("await presence ready: %w", err)
	}
	if ready.Kind == "error" {
		return errors.New(ready.Error)
	}
	if ready.Kind != "ready" {
		return fmt.Errorf("unexpected presence message %q", ready.Kind)
	}
	*backoff = 500 * time.Millisecond
	log.Printf("linux-host presence: online as %s (%s)", r.cfg.DeviceName, r.cfg.DeviceID)

	for {
		msg, err := sigclient.Read(ctx, ws)
		if err != nil {
			return err
		}
		if msg.Kind == "device-tool" && msg.Tool != nil {
			raw, _ := json.Marshal(msg.Tool)
			var req incomingTool
			if json.Unmarshal(raw, &req) == nil && req.ID != "" {
				go r.handleTool(ctx, req)
			}
		}
	}
}

type incomingTool struct {
	ID        string                     `json:"id"`
	Operation string                     `json:"operation"`
	Port      int                        `json:"port,omitempty"`
	Tunnel    string                     `json:"tunnel,omitempty"`
	Wake      *devicetools.WakeInterface `json:"wake,omitempty"`
}

func (r *presenceRuntime) handleTool(ctx context.Context, req incomingTool) {
	now := time.Now().Unix()
	r.mu.Lock()
	for id, entry := range r.ports {
		if entry.expires <= now {
			delete(r.ports, id)
		}
	}
	if req.Operation == "stream" {
		approved, ok := r.ports[req.Tunnel]
		r.mu.Unlock()
		if ok && approved.port == req.Port {
			r.forwardStream(ctx, req.ID, req.Port)
		}
		return
	}
	r.mu.Unlock()

	if err := r.answerTool(ctx, req.ID, "allow"); err != nil {
		return
	}

	switch req.Operation {
	case "map":
		if req.Port < 1 || req.Port > 65535 {
			_ = r.answerTool(ctx, req.ID, "failed")
			return
		}
		r.mu.Lock()
		r.ports[req.ID] = approvedPort{port: req.Port, expires: now + 31*60}
		r.mu.Unlock()
		if err := r.answerTool(ctx, req.ID, "done"); err != nil {
			r.mu.Lock()
			delete(r.ports, req.ID)
			r.mu.Unlock()
		}
		log.Printf("linux-host tool: approved port mapping tunnel=%s port=%d", req.ID, req.Port)
	case "wake", "restart", "shutdown":
		payload := map[string]any{"operation": req.Operation}
		if req.Wake != nil {
			payload["wake"] = req.Wake
		}
		body, _ := json.Marshal(payload)
		var out bytes.Buffer
		if err := devicetools.Run(ctx, bytes.NewReader(body), &out); err != nil {
			log.Printf("linux-host tool %s failed: %v", req.Operation, err)
			_ = r.answerTool(ctx, req.ID, "failed")
			return
		}
		_ = r.answerTool(ctx, req.ID, "done")
	default:
		_ = r.answerTool(ctx, req.ID, "failed")
	}
}

func (r *presenceRuntime) answerTool(ctx context.Context, id, stage string) error {
	body, _ := json.Marshal(map[string]string{"stage": stage})
	endpoint := strings.TrimRight(r.cfg.Server, "/") + "/api/account/tools/requests/" + url.PathEscape(id)
	req, err := http.NewRequestWithContext(ctx, http.MethodPut, endpoint, bytes.NewReader(body))
	if err != nil {
		return err
	}
	req.Header.Set("Authorization", "Bearer "+r.cfg.Token)
	req.Header.Set("Content-Type", "application/json")
	resp, err := httpClient().Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode >= 300 {
		return fmt.Errorf("answer tool %s/%s: HTTP %d", id, stage, resp.StatusCode)
	}
	return nil
}

func (r *presenceRuntime) forwardStream(ctx context.Context, streamID string, port int) {
	dialer := net.Dialer{Timeout: 3 * time.Second}
	tcpConn, err := dialer.DialContext(ctx, "tcp4", fmt.Sprintf("127.0.0.1:%d", port))
	if err != nil {
		log.Printf("linux-host tool stream %s dial 127.0.0.1:%d failed: %v", streamID, port, err)
		return
	}
	defer tcpConn.Close()

	u, err := url.Parse(r.cfg.Server)
	if err != nil {
		return
	}
	if u.Scheme == "https" {
		u.Scheme = "wss"
	} else {
		u.Scheme = "ws"
	}
	u.Path = strings.TrimSuffix(u.Path, "/") + "/api/account/tools/streams/" + url.PathEscape(streamID)

	dialCtx, stopDial := context.WithTimeout(ctx, 8*time.Second)
	ws, _, err := websocket.Dial(dialCtx, u.String(), &websocket.DialOptions{
		HTTPHeader: http.Header{"Authorization": []string{"Bearer " + r.cfg.Token}},
	})
	stopDial()
	if err != nil {
		return
	}
	defer ws.CloseNow()
	ws.SetReadLimit(64 << 10)

	readyCtx, stopReady := context.WithTimeout(ctx, 10*time.Second)
	typ, data, err := ws.Read(readyCtx)
	stopReady()
	if err != nil || typ != websocket.MessageText || string(data) != "ready" {
		return
	}

	bridgeCtx, cancel := context.WithCancel(ctx)
	defer cancel()
	done := make(chan struct{}, 2)

	// WS -> local TCP
	go func() {
		defer func() { done <- struct{}{} }()
		for {
			msgType, payload, err := ws.Read(bridgeCtx)
			if err != nil {
				cancel()
				return
			}
			if msgType == websocket.MessageText && string(payload) == "eof" {
				if tc, ok := tcpConn.(*net.TCPConn); ok {
					_ = tc.CloseWrite()
				}
				return
			}
			if msgType != websocket.MessageBinary {
				cancel()
				return
			}
			if _, err := tcpConn.Write(payload); err != nil {
				cancel()
				return
			}
		}
	}()

	// local TCP -> WS
	go func() {
		defer func() { done <- struct{}{} }()
		buf := make([]byte, toolChunkBytes)
		for {
			n, err := tcpConn.Read(buf)
			if n > 0 {
				wctx, stop := context.WithTimeout(bridgeCtx, 10*time.Second)
				werr := ws.Write(wctx, websocket.MessageBinary, buf[:n])
				stop()
				if werr != nil {
					cancel()
					return
				}
			}
			if err != nil {
				if errors.Is(err, io.EOF) {
					wctx, stop := context.WithTimeout(bridgeCtx, 5*time.Second)
					_ = ws.Write(wctx, websocket.MessageText, []byte("eof"))
					stop()
				} else {
					cancel()
				}
				return
			}
		}
	}()

	<-done
	select {
	case <-done:
	case <-bridgeCtx.Done():
	case <-time.After(3 * time.Second):
	}
}
