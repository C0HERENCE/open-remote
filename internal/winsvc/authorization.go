// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package winsvc

import (
	"strings"
	"time"
)

type login struct {
	session uint32
	sid     string
}
type processID struct {
	pid     uint32
	started int64
	user    login
}
type callerManifest struct {
	Path, Digest string
	Dependencies map[string]string
}

func authorized(id processID, console login, pipePID uint32, accepted int64, alive bool, path, digest string, expected callerManifest) bool {
	return alive && id.pid != 0 && id.pid == pipePID && id.started > 0 && id.started <= accepted &&
		console.sid != "" && id.user == console && path != "" && strings.EqualFold(path, expected.Path) &&
		digest == expected.Digest
}

func allowSAS(caller, owner processID, control, alive bool, last, now time.Time) bool {
	return control && alive && caller == owner && (last.IsZero() || now.Sub(last) >= 5*time.Second)
}
