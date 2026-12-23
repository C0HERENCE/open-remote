// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package winsvc

import (
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"

	"golang.org/x/sys/windows"
)

var denied = errors.New("system helper caller not authorized")

func tokenLogin(session uint32, token windows.Token) (login, error) {
	// A split administrator may have a different logon SID on the full
	// token. Compare both sides using the OS-linked limited token only.
	// Never substitute an account SID for the per-logon SID.
	switch elevationType(token) {
	case elevationFull:
		linked, err := token.GetLinkedToken()
		if err != nil {
			return login{}, denied
		}
		defer linked.Close()
		if elevationType(linked) != elevationLimited {
			return login{}, denied
		}
		token = linked
	case elevationDefault, elevationLimited:
	default:
		return login{}, denied
	}
	groups, err := token.GetTokenGroups()
	if err != nil {
		return login{}, err
	}
	for _, g := range groups.AllGroups() {
		if g.Attributes&windows.SE_GROUP_LOGON_ID == windows.SE_GROUP_LOGON_ID && g.Sid != nil {
			if sid := g.Sid.String(); strings.HasPrefix(sid, "S-1-5-5-") {
				return login{session, sid}, nil
			}
		}
	}
	return login{}, denied
}

func consoleLogin() login {
	session := windows.WTSGetActiveConsoleSessionId()
	var token windows.Token
	if session == 0xffffffff || windows.WTSQueryUserToken(session, &token) != nil {
		return login{}
	}
	defer token.Close()
	current, _ := tokenLogin(session, token)
	return current
}

// Resolve the final name through the same handle used for hashing, disallow
// writer/delete sharing, and never follow a portable install to a device.
func imageDigest(path string) (string, error) {
	if !filepath.IsAbs(path) || len(filepath.VolumeName(path)) != 2 {
		return "", denied
	}
	name, err := windows.UTF16PtrFromString(path)
	if err != nil {
		return "", err
	}
	h, err := windows.CreateFile(name, windows.GENERIC_READ, windows.FILE_SHARE_READ, nil, windows.OPEN_EXISTING,
		windows.FILE_FLAG_OPEN_REPARSE_POINT|windows.SECURITY_SQOS_PRESENT|windows.SECURITY_ANONYMOUS, 0)
	if err != nil {
		return "", err
	}
	f := os.NewFile(uintptr(h), path)
	defer f.Close()
	buf := make([]uint16, 32768)
	n, err := windows.GetFinalPathNameByHandle(h, &buf[0], uint32(len(buf)), 0)
	if err != nil || n >= uint32(len(buf)) || !strings.EqualFold(strings.TrimPrefix(windows.UTF16ToString(buf), `\\?\`), path) {
		return "", denied
	}
	if info, err := f.Stat(); err != nil || !info.Mode().IsRegular() || info.Size() > 512<<20 {
		return "", denied
	}
	hash := sha256.New()
	if _, err = io.Copy(hash, f); err != nil {
		return "", err
	}
	return fmt.Sprintf("%x", hash.Sum(nil)), nil
}

// The runner loads native IPC code and the Flutter application from its
// directory. Pin these too, using fixed names rather than manifest paths.
var callerFiles = []string{"openremote_native_plugin.dll", "flutter_windows.dll", "data/app.so"}

func registerCaller(target, source, origin string) error {
	sum, err := imageDigest(filepath.Join(filepath.Dir(source), "OpenRemote.exe"))
	if err != nil {
		return err
	}
	manifest := callerManifest{Path: filepath.Join(filepath.Dir(origin), "OpenRemote.exe"), Digest: sum, Dependencies: make(map[string]string)}
	for _, name := range callerFiles {
		digest, err := imageDigest(filepath.Join(filepath.Dir(source), name))
		if err != nil {
			return err
		}
		manifest.Dependencies[name] = digest
	}
	data, err := json.Marshal(manifest)
	if err != nil {
		return err
	}
	path := filepath.Join(target, "caller.json")
	if err = os.WriteFile(path, data, 0600); err != nil {
		return err
	}
	return Protected(path)
}

func loadCaller() (callerManifest, error) {
	exe, err := os.Executable()
	if err != nil {
		return callerManifest{}, err
	}
	if err = Protected(exe); err != nil {
		return callerManifest{}, err
	}
	dir := filepath.Dir(exe)
	root, err := ServiceRoot()
	if err != nil {
		return callerManifest{}, err
	}
	if !strings.EqualFold(filepath.Dir(dir), root) {
		path := filepath.Join(dir, "OpenRemote.exe")
		return callerManifest{Path: path}, Protected(path)
	}
	file := filepath.Join(dir, "caller.json")
	if err = Protected(file); err != nil {
		return callerManifest{}, err
	}
	data, err := os.ReadFile(file)
	var record callerManifest
	if err != nil || json.Unmarshal(data, &record) != nil || len(record.Digest) != 64 ||
		!strings.EqualFold(filepath.Base(record.Path), "OpenRemote.exe") {
		return callerManifest{}, denied
	}
	return record, nil
}

func alive(h windows.Handle) bool {
	status, err := windows.WaitForSingleObject(h, 0)
	return err == nil && status == uint32(windows.WAIT_TIMEOUT)
}

type caller struct {
	processID
	process windows.Handle
}

func (c caller) current() bool { return alive(c.process) && c.user == consoleLogin() }

// Pin the client immediately on accept, before reading even the request.
// Reject processes created after acceptance, recheck the pipe PID, token,
// session and liveness, and deliver the desktop handle to this process only.
func authenticate(pipe windows.Handle, accepted int64, expected callerManifest) (client caller, err error) {
	var pid uint32
	if windows.GetNamedPipeClientProcessId(pipe, &pid) != nil {
		return caller{}, denied
	}
	process, err := windows.OpenProcess(windows.PROCESS_QUERY_LIMITED_INFORMATION|windows.PROCESS_DUP_HANDLE|windows.SYNCHRONIZE, false, pid)
	if err != nil {
		return caller{}, denied
	}
	defer func() {
		if err != nil {
			windows.CloseHandle(process)
		}
	}()
	var session uint32
	var created, exit, kernel, user windows.Filetime
	if windows.GetProcessTimes(process, &created, &exit, &kernel, &user) != nil || windows.ProcessIdToSessionId(pid, &session) != nil {
		return caller{}, denied
	}
	var token windows.Token
	if windows.OpenProcessToken(process, windows.TOKEN_QUERY, &token) != nil {
		return caller{}, denied
	}
	defer token.Close()
	logon, err := tokenLogin(session, token)
	if err != nil {
		return caller{}, denied
	}
	id := processID{pid, created.Nanoseconds(), logon}
	buf := make([]uint16, 32768)
	n := uint32(len(buf))
	if windows.QueryFullProcessImageName(process, 0, &buf[0], &n) != nil {
		return caller{}, denied
	}
	path := windows.UTF16ToString(buf)
	if !strings.EqualFold(path, expected.Path) {
		return caller{}, denied
	}
	digest := ""
	if expected.Digest != "" {
		digest, err = imageDigest(path)
		if err != nil {
			return caller{}, denied
		}
		for _, name := range callerFiles {
			hash, err := imageDigest(filepath.Join(filepath.Dir(path), name))
			if err != nil || hash != expected.Dependencies[name] {
				return caller{}, denied
			}
		}
	} else if Protected(path) != nil {
		return caller{}, denied
	}
	var peer uint32
	if windows.GetNamedPipeClientProcessId(pipe, &peer) != nil || !authorized(id, consoleLogin(), peer, accepted, alive(process), path, digest, expected) {
		return caller{}, denied
	}
	return caller{id, process}, nil
}
