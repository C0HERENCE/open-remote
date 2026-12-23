// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

//go:build !windows

package winsvc

import "context"

// Main handles `open-remote service <install|uninstall|run>`.
func Main(ctx context.Context, args []string) error { return ErrUnsupported }

// InstallExitCode preserves the normal CLI failure status on other platforms.
func InstallExitCode(err error) int {
	if err == nil {
		return 0
	}
	return 1
}
