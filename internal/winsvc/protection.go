// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package winsvc

// Only these principals may replace code run by SYSTEM. Reject unknown
// writers (including individual user SIDs), even if a deny ACE also exists.
func trustedOwner(sid string) bool {
	switch sid {
	case "S-1-5-18", "S-1-5-32-544", // LocalSystem, Administrators
		"S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464": // TrustedInstaller
		return true
	}
	return false
}

func unsafeGrant(sid string, mask uint32, driveRoot bool) bool {
	const replace = 0x10000000 | 0x40000000 | 0x000d0000 | 0x40 // generic all/write, delete, WRITE_DAC/OWNER, DELETE_CHILD
	const write = 2 | 4 | 16 | 256                              // add files/subdirs, EA, attributes
	// Windows normally allows adding unrelated siblings at the volume
	// root. The next component (Program Files) must already exist and
	// pass its own owner, ACL and reparse checks. Adding a sibling cannot
	// replace that existing entry. Never relax DELETE_CHILD, metadata,
	// ownership or DACL rights, or either add right below the root.
	forbidden := uint32(replace | write)
	if driveRoot {
		forbidden &^= 2 | 4
	}
	return !trustedOwner(sid) && mask&forbidden != 0
}

// TOKEN_ELEVATION_TYPE values. Default includes administrators without a
// split token (built-in Administrator or UAC disabled). A Full token has a
// linked limited token, so it must not launch UI or run an HKCU uninstaller.
const (
	elevationDefault = 1
	elevationFull    = 2
	elevationLimited = 3
)

func originalToken(kind uint32) bool { return kind == elevationDefault || kind == elevationLimited }
