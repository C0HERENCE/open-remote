// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

//go:build !windows

package appupdate

import (
	"errors"
	"os"
	"path/filepath"
)

func stageParent(root string) string { return filepath.Dir(root) }
func elevatedUpdate([]string) error  { return errors.New("unsupported update command") }
func replaceUpdate(staged plan, payload string, launch func() error) error {
	return replace(staged.Executable, payload, launch)
}

func normalUser() error { return nil }

func checkDestination(path string, directory bool) (bool, error) {
	info, err := os.Lstat(path)
	if os.IsNotExist(err) {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	if info.Mode()&os.ModeSymlink != 0 || info.IsDir() != directory {
		return false, errors.New("incompatible update path")
	}
	return true, nil
}

func relaunchFailure(executable, download string, _ error) error {
	return relaunch(executable, download, true)
}
