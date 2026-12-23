// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package winsvc

import "testing"

func TestValidRequest(t *testing.T) {
	desk := "control"
	for _, c := range []struct {
		r  Request
		ok bool
	}{
		{Request{Desk: desk}, true},
		{Request{Desk: "view"}, true},
		{Request{Desk: "view", Width: 1}, false},
		{Request{Desk: `\\.\pipe\openremote-desk-0123456789abcdef`}, false},
		{Request{Desk: `\\.\pipe\other`}, false},
		{Request{Display: "on", Width: 1920, Height: 1080}, true},
		{Request{Display: "on", Width: 1080, Height: 2400, Count: 4}, true},
		{Request{Display: "on", Width: 540, Height: 1200, Count: 1}, true},
		{Request{Display: "on", Width: 1600, Height: 1200, Count: 4, Modes: [][2]int{{1080, 2400}}}, true},
		{Request{Display: "on", Width: 1080, Height: 2400, Modes: [][2]int{{100, 100}}}, false},
		{Request{Display: "off"}, true},
		{Request{Display: "off", Modes: [][2]int{{1920, 1080}}}, false},
		{Request{Display: "maybe"}, false},
		{Request{Display: "on", Desk: desk}, false},
		{Request{Display: "on", Width: 99999}, false},
		{Request{}, false},
		{Request{SAS: true}, false},
		{Request{SAS: true, Helper: 123}, true},
		{Request{SAS: true, Desk: desk}, false},
		{Request{SAS: true, Display: "on"}, false},
	} {
		if got := ValidRequest(c.r); got != c.ok {
			t.Errorf("ValidRequest(%+v) = %v, want %v", c.r, got, c.ok)
		}
	}
}
