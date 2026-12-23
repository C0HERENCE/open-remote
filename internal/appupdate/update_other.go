// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

//go:build !darwin && !windows && !linux

package appupdate

import (
	"context"
	"errors"
)

var unsupported = errors.New("unsupported update platform")

func installationRoot(string) (string, error)                      { return "", unsupported }
func preflight(string) error                                       { return unsupported }
func validate(string, string, string) error                        { return unsupported }
func waitForExit(context.Context, int) error                       { return unsupported }
func replace(string, string, func() error) error                   { return unsupported }
func relaunch(string, string, bool) error                          { return unsupported }
func relaunchAfterExit(context.Context, string, int, string) error { return unsupported }
