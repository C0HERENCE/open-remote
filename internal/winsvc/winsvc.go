// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

// Package winsvc is the OpenRemote Windows service: running as SYSTEM, it starts
// the desktop helper (OpenRemoteDesktopHelper.exe) in the console session for the app's
// host sessions, so the lock screen, the sign-in screen and UAC prompts can
// be seen and controlled. Other platforms have no service.
package winsvc

import (
	"encoding/json"
	"errors"
)

// Name is the service's stable key in the Windows Service Control Manager.
const Name = "OpenRemote"

// PipeName is where the app asks the service for a helper.
const legacyPipeName = `\\.\pipe\openremote-service`
const PipeName = legacyPipeName + "-v2"

// Request is one line from the app: start a helper in view/control mode, turn
// the virtual display "on" (Width×Height preferred) or "off", or raise
// Ctrl+Alt+Del (SAS) for a viewer.
type Request struct {
	Desk    string   `json:"desk,omitempty"`
	Display string   `json:"display,omitempty"`
	Width   int      `json:"width,omitempty"`
	Height  int      `json:"height,omitempty"`
	Count   int      `json:"count,omitempty"`
	Modes   [][2]int `json:"modes,omitempty"`
	SAS     bool     `json:"sas,omitempty"`
	Helper  uint32   `json:"helper,omitempty"`
}

// The envelope prevents old services from interpreting v2 operations.
type envelope struct {
	Version int     `json:"version"`
	Request Request `json:"request"`
}

func parseRequest(data []byte) (Request, bool) {
	var msg envelope
	if json.Unmarshal(data, &msg) != nil || msg.Version != 2 || !ValidRequest(msg.Request) {
		return Request{}, false
	}
	return msg.Request, true
}

type Reply struct {
	Version int     `json:"version"`
	PID     uint32  `json:"pid,omitempty"`
	Handle  uintptr `json:"handle,omitempty"`
	Error   string  `json:"error,omitempty"`
}

// ValidRequest: exactly one of a helper, a virtual display change or SAS.
func ValidRequest(r Request) bool {
	if r.SAS {
		return r.Helper != 0 && r.Desk == "" && r.Display == "" && r.Width == 0 && r.Height == 0 && r.Count == 0 && len(r.Modes) == 0
	}
	if r.Helper != 0 {
		return false
	}
	if r.Display != "" {
		if r.Desk != "" {
			return false
		}
		if r.Display == "off" {
			return r.Count == 0 && r.Width == 0 && r.Height == 0 && len(r.Modes) == 0
		}
		if r.Display != "on" || r.Count < 0 || r.Count > 4 || len(r.Modes) > 8 {
			return false
		}
		if r.Width != 0 || r.Height != 0 {
			if !validVDDSize(r.Width, r.Height) {
				return false
			}
		}
		for _, m := range r.Modes {
			if !validVDDSize(m[0], m[1]) {
				return false
			}
		}
		return true
	}
	return r.Count == 0 && len(r.Modes) == 0 && r.Width == 0 && r.Height == 0 && (r.Desk == "control" || r.Desk == "view")
}

// ErrUnsupported: not Windows.
var ErrUnsupported = errors.New("the OpenRemote service runs on Windows only")
