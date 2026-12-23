// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package winsvc

import (
	"testing"
	"time"
)

func TestCallerBinding(t *testing.T) {
	console := login{4, "S-1-5-5-1-2"}
	id := processID{14, 80, console}
	app := callerManifest{Path: "C:/apps/OpenRemote.exe", Digest: "expected"}
	for _, tc := range []struct {
		name         string
		pid          uint32
		started      int64
		login        login
		path, digest string
		alive, want  bool
	}{
		{"match", 14, 80, console, app.Path, app.Digest, true, true},
		{"unrelated", 14, 80, console, "C:/apps/other.exe", app.Digest, true, false},
		{"same name elsewhere", 14, 80, console, "D:/OpenRemote.exe", app.Digest, true, false},
		{"changed image", 14, 80, console, app.Path, "changed", true, false},
		{"reused pid", 14, 101, console, app.Path, app.Digest, true, false},
		{"different pipe client", 15, 80, console, app.Path, app.Digest, true, false},
		{"exited", 14, 80, console, app.Path, app.Digest, false, false},
		{"other session", 14, 80, login{5, console.sid}, app.Path, app.Digest, true, false},
		{"different logon", 14, 80, login{4, "S-1-5-5-1-3"}, app.Path, app.Digest, true, false},
		{"missing login", 14, 80, login{}, app.Path, app.Digest, true, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			got := authorized(processID{id.pid, tc.started, tc.login}, console, tc.pid, 100, tc.alive, tc.path, tc.digest, app)
			if got != tc.want {
				t.Fatal("unexpected authorization", got)
			}
		})
	}
}

func TestSASBoundToControlHelper(t *testing.T) {
	first := processID{12, 10, login{4, "logon"}}
	other := first
	other.started++
	now := time.Now()
	if !allowSAS(first, first, true, true, time.Time{}, now) || allowSAS(first, other, true, true, time.Time{}, now) ||
		allowSAS(first, first, false, true, time.Time{}, now) || allowSAS(first, first, true, false, time.Time{}, now) ||
		allowSAS(first, first, true, true, now.Add(-time.Second), now) {
		t.Fatal("bad SAS authorization or throttle")
	}
}

func TestNoLegacyFallback(t *testing.T) {
	for _, data := range []string{
		`{"sas":true}`, `{"display":"on"}`, `{"version":1,"request":{"desk":"control"}}`,
		`{"version":2,"request":{"desk":"pipe-name"}}`, `{"version":2,"request":{"sas":true}}`,
	} {
		if _, ok := parseRequest([]byte(data)); ok {
			t.Fatalf("unexpected old or unbound request: %q", data)
		}
	}
	if r, ok := parseRequest([]byte(`{"version":2,"request":{"desk":"view"}}`)); !ok || r.Desk != "view" {
		t.Fatal("view request failed")
	}
}
