// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package winsvc

import "testing"

func TestServicePermissions(t *testing.T) {
	for _, c := range []struct {
		sid       string
		rights    uint32
		root, bad bool
	}{
		{"S-1-5-32-544", 0xffffffff, false, false}, {"S-1-5-18", 0xffffffff, false, false},
		{"S-1-5-32-545", 0x1200a9, false, false}, {"S-1-5-11", 4, true, false},
		{"S-1-5-11", 4, false, true}, {"S-1-1-0", 0x40, true, true},
		{"S-1-5-21-123", 0x40000, false, true}, {"S-1-5-21-123", 0x40000000, false, true},
		{"S-1-1-0", 2, false, true}, {"S-1-5-11", 0x10000, true, true},
	} {
		if unsafeGrant(c.sid, c.rights, c.root) != c.bad {
			t.Errorf("wrong grant decision: %+v", c)
		}
	}
	if trustedOwner("S-1-5-21-123") {
		t.Fatal("ordinary owner can rewrite DACL")
	}
}

func TestOriginalToken(t *testing.T) {
	for kind, want := range map[uint32]bool{0: false, 1: true, 2: false, 3: true, 4: false} {
		if originalToken(kind) != want {
			t.Errorf("unexpected launch permission for elevation type %d", kind)
		}
	}
}

func TestVolumeRootExceptionOnlyAllowsNewSiblings(t *testing.T) {
	const users = "S-1-5-11"
	for _, add := range []uint32{2, 4, 6} {
		if unsafeGrant(users, add, true) || !unsafeGrant(users, add, false) {
			t.Errorf("unexpected add rights %#x", add)
		}
		for _, right := range []uint32{16, 64, 256, 0x10000, 0x40000, 0x80000, 0x10000000, 0x40000000} {
			if !unsafeGrant(users, add|right, true) {
				t.Errorf("root accepted %#x", right)
			}
		}
	}
}
