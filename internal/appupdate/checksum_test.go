// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package appupdate

import (
	"context"
	"errors"
	"io"
	"net/http"
	"strings"
	"testing"
	"time"
)

type checksumTransport func(*http.Request) (*http.Response, error)

func (f checksumTransport) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }

func TestChecksumRetries(t *testing.T) {
	digest := strings.Repeat("1", 64)
	for _, tc := range []struct {
		name             string
		status, attempts int
		network, success bool
	}{
		{"offline", 0, 4, true, false}, {"temporary", 503, 4, false, true}, {"timeout", 408, 4, true, false}, {"missing", 404, 1, false, false}, {"mismatch", 200, 1, false, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			n := 0
			c := &http.Client{Transport: checksumTransport(func(r *http.Request) (*http.Response, error) {
				n++
				if _, ok := r.Context().Deadline(); !ok {
					t.Fatal("missing total deadline")
				}
				if tc.status == 0 {
					return nil, errors.New("network down")
				}
				code, body := tc.status, "no match"
				if tc.success && n == 4 {
					code, body = 200, digest+"  open-remote-windows-x64.zip"
				}
				return &http.Response{StatusCode: code, Body: io.NopCloser(strings.NewReader(body))}, nil
			})}
			err := verifyChecksum(context.Background(), c, "https://example.invalid/", digest, 0)
			if n != tc.attempts || errors.Is(err, errChecksumNetwork) != tc.network || (err == nil) != tc.success {
				t.Fatalf("attempts %d, error %v", n, err)
			}
		})
	}
	ctx, cancel := context.WithTimeout(context.Background(), time.Millisecond)
	defer cancel()
	c := &http.Client{Transport: checksumTransport(func(r *http.Request) (*http.Response, error) {
		<-r.Context().Done()
		return nil, r.Context().Err()
	})}
	if err := verifyChecksum(ctx, c, "https://example.invalid/", digest, time.Second); !errors.Is(err, context.DeadlineExceeded) {
		t.Fatal(err)
	}
}
