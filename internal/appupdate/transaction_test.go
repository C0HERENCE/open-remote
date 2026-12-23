// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package appupdate

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestTransaction(t *testing.T) {
	for _, tc := range []struct {
		fail, sequence string
		recovery       bool
	}{
		{"", "stop install start launch", false},
		{"stop", "stop start", false},
		{"install", "stop install start", false},
		{"start", "stop install start stop undo start", false},
		{"launch", "stop install start launch stop undo start", false},
		{"cancel", "stop install start cancel stop undo start", false},
		{"undo", "stop install start launch stop undo start", true},
	} {
		t.Run("fail-"+tc.fail, func(t *testing.T) {
			var steps []string
			fault := errors.New("fault")
			failed := false
			step := func(name string) error {
				steps = append(steps, name)
				if tc.fail == "undo" && name == "launch" {
					return errors.New("launch failed")
				}
				if !failed && tc.fail == name {
					failed = true
					return fault
				}
				return nil
			}
			err := transaction(func(start bool) error {
				if start {
					return step("start")
				}
				return step("stop")
			}, func() (func() error, error) { return func() error { return step("undo") }, step("install") }, func() error {
				if tc.fail == "cancel" {
					return step("cancel")
				}
				return step("launch")
			})
			if strings.Join(steps, " ") != tc.sequence || errors.Is(err, errRecovery) != tc.recovery || errors.Is(err, fault) != (tc.fail != "") {
				t.Fatalf("steps %v, err %v", steps, err)
			}
		})
	}
}

func TestReleaseBinding(t *testing.T) {
	for _, v := range []string{"v1.0.0", "0.1.0/../", "0.1.2.3", "01.2.3", "0.0.65536"} {
		if _, err := releaseNumber(v); err == nil {
			t.Fatalf("accepted %q", v)
		}
	}
	a, err := releaseNumber("0.3.10")
	b, _ := releaseNumber("0.3.9")
	if err != nil || a <= b {
		t.Fatal("lexical version ordering")
	}
	digest := strings.Repeat("a", 64)
	sums := digest + "  open-remote-windows-x64.zip\r\n"
	if !matchRelease(sums, digest) || matchRelease(sums, strings.Repeat("b", 64)) || matchRelease(strings.ReplaceAll(sums, ".zip", ".exe"), digest) {
		t.Fatal("digest must match exact ZIP")
	}
}

func TestPortableRollback(t *testing.T) {
	for _, cancel := range []bool{false, true} {
		root := t.TempDir()
		payload := filepath.Join(root, "stage")
		for _, d := range []string{payload, filepath.Join(root, "z")} {
			if err := os.Mkdir(d, 0700); err != nil {
				t.Fatal(err)
			}
		}
		files := map[string]string{"app": "old", "personal": "keep", "stage/app": "new", "stage/extra": "added"}
		if !cancel {
			files["stage/z"] = "collision"
		}
		for name, data := range files {
			if err := os.WriteFile(filepath.Join(root, name), []byte(data), 0600); err != nil {
				t.Fatal(err)
			}
		}
		cancelled := errors.New("UAC cancelled")
		err := transaction(func(bool) error { return nil }, func() (func() error, error) {
			return overlay(root, payload, filepath.Join(root, "backup"))
		}, func() error { return cancelled })
		if err == nil || errors.Is(err, cancelled) != cancel || errors.Is(err, errRecovery) {
			t.Fatal(err)
		}
		for _, f := range []string{"app", "personal"} {
			if got, err := os.ReadFile(filepath.Join(root, f)); err != nil || string(got) != files[f] {
				t.Fatal("failed rollback", f, err)
			}
		}
		if _, err := os.Stat(filepath.Join(root, "extra")); !os.IsNotExist(err) {
			t.Fatal("new file left behind")
		}
	}
}
