// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package appupdate

import (
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"strconv"
	"strings"
)

// The caller keeps the rollback directory if restoration itself fails.
func transaction(change func(bool) error, install func() (func() error, error), confirm func() error) error {
	if err := change(false); err != nil {
		return errors.Join(err, change(true))
	}
	undo, err := install()
	if err != nil {
		return errors.Join(err, change(true))
	}
	if err = change(true); err == nil {
		err = confirm()
	}
	if err == nil {
		return nil
	}
	if restore := errors.Join(change(false), undo(), change(true)); restore != nil {
		return errors.Join(err, errRecovery, restore)
	}
	return err
}

func releaseNumber(v string) (uint64, error) {
	fields := strings.Split(v, ".")
	if len(fields) == 3 {
		var n uint64
		for _, field := range fields {
			value, err := strconv.ParseUint(field, 10, 16)
			if err != nil || strconv.FormatUint(value, 10) != field {
				return 0, fmt.Errorf("invalid release version %q", v)
			}
			n = n<<16 | value
		}
		return n, nil
	}
	return 0, fmt.Errorf("invalid release version %q", v)
}

func matchRelease(sums, digest string) bool {
	if len(digest) != 64 {
		return false
	}
	for _, line := range strings.Split(sums, "\n") {
		if strings.TrimSpace(line) == digest+"  open-remote-windows-x64.zip" {
			return true
		}
	}
	return false
}

// A portable Windows install may share a folder with user files. Move only
// paths supplied by the package and record the old files for rollback.
func overlay(root, payload, backup string) (func() error, error) {
	return overlayChecked(root, payload, backup, nil)
}

func overlayChecked(root, payload, backup string, verify func(string) error) (func() error, error) {
	type move struct {
		destination string
		previous    string
		installed   bool
	}
	var moves []move
	var directories []string
	rollback := func() error {
		var result error
		for i := len(moves) - 1; i >= 0; i-- {
			m := moves[i]
			if m.installed {
				result = errors.Join(result, os.Remove(m.destination))
			}
			if m.previous != "" {
				result = errors.Join(result, os.Rename(m.previous, m.destination))
			}
		}
		for i := len(directories) - 1; i >= 0; i-- {
			result = errors.Join(result, os.Remove(directories[i]))
		}
		if result != nil {
			return errors.Join(errRecovery, result)
		}
		return nil
	}
	err := filepath.WalkDir(payload, func(path string, entry fs.DirEntry, err error) error {
		if err != nil || path == payload {
			return err
		}
		rel, err := filepath.Rel(payload, path)
		if err != nil {
			return err
		}
		destination := filepath.Join(root, rel)
		exists, err := checkDestination(destination, entry.IsDir())
		if err != nil {
			return err
		}
		if exists && verify != nil {
			if err := verify(destination); err != nil {
				return err
			}
		}
		if entry.IsDir() {
			if !exists {
				if err := os.Mkdir(destination, 0755); err != nil {
					return err
				}
				directories = append(directories, destination)
			}
			return nil
		}
		m := move{destination: destination}
		if exists {
			previous := filepath.Join(backup, rel)
			if err := os.MkdirAll(filepath.Dir(previous), 0700); err != nil {
				return err
			}
			if err := os.Rename(destination, previous); err != nil {
				return err
			}
			m.previous = previous
		}
		moves = append(moves, m)
		if err := os.Rename(path, destination); err != nil {
			return err
		}
		moves[len(moves)-1].installed = true
		return nil
	})
	if err != nil {
		return nil, errors.Join(err, rollback())
	}
	return rollback, nil
}
