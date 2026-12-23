// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package appupdate

import (
	"context"
	"crypto/rand"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"time"
	"unsafe"

	"github.com/pepedd864/open-remote/internal/winsvc"
	"golang.org/x/sys/windows"
	"golang.org/x/sys/windows/svc"
	"golang.org/x/sys/windows/svc/mgr"
)

// SHELLEXECUTEINFOW. Keep the handle so cancellation, failure and success
// cannot be confused with merely dispatching the elevation request.
type shellExecuteInfo struct {
	size, mask                        uint32
	hwnd                              windows.HWND
	verb, file, parameters, directory *uint16
	show                              int32
	instance, idList                  uintptr
	class                             *uint16
	classKey                          windows.Handle
	hotKey                            uint32
	icon                              uintptr
	process                           windows.Handle
}

// Events only coordinate launch/rollback. No code, paths or file contents
// are accepted through this channel. Only the original desktop parent launches UI.
type signals [4]windows.Handle

const (
	ready = iota
	accepted
	failed
	offline
)

func (s *signals) close() {
	for _, h := range s {
		if h != 0 {
			windows.CloseHandle(h)
		}
	}
}
func (s *signals) open(token string, create bool) error {
	if len(token) != 32 || strings.ContainsAny(token, "\\/\x00") {
		return errors.New("invalid update token")
	}
	sd, err := windows.SecurityDescriptorFromString("D:P(A;;GA;;;SY)(A;;GA;;;BA)(A;;GA;;;OW)")
	if err != nil {
		return err
	}
	sa := windows.SecurityAttributes{Length: uint32(unsafe.Sizeof(windows.SecurityAttributes{})), SecurityDescriptor: sd}
	for i := range s {
		name, err := windows.UTF16PtrFromString(fmt.Sprintf("Local\\OpenRemote-update-%s-%d", token, i))
		if err != nil {
			return err
		}
		if create {
			s[i], err = windows.CreateEvent(&sa, 1, 0, name)
		} else {
			s[i], err = windows.OpenEvent(windows.SYNCHRONIZE|windows.EVENT_MODIFY_STATE, false, name)
		}
		if err != nil {
			return err
		}
	}
	return nil
}

func runElevated(worker string, staged plan, launch func() error) error {
	token := fmt.Sprintf("%x", randomToken())
	var events signals
	defer events.close()
	if err := events.open(token, true); err != nil {
		return err
	}
	info := shellExecuteInfo{mask: 0x40 | 0x100 | 0x400, show: windows.SW_HIDE} // NOCLOSEPROCESS, NOASYNC, FLAG_NO_UI
	info.size = uint32(unsafe.Sizeof(info))
	info.verb, _ = windows.UTF16PtrFromString("runas")
	info.file, _ = windows.UTF16PtrFromString(worker)
	info.directory, _ = windows.UTF16PtrFromString(filepath.Dir(worker))
	args := []string{"app-update", "elevated", staged.Archive, staged.Digest, staged.Version, staged.Executable, staged.Previous, token}
	var err error
	info.parameters, err = windows.UTF16PtrFromString(windows.ComposeCommandLine(args))
	if err != nil {
		return err
	}
	shellExecute := windows.NewLazySystemDLL("shell32.dll").NewProc("ShellExecuteExW")
	ok, _, err := shellExecute.Call(uintptr(unsafe.Pointer(&info)))
	if ok == 0 {
		return err
	}
	if info.process == 0 {
		return errors.New("missing elevated update handle")
	}
	defer windows.CloseHandle(info.process)
	result, err := windows.WaitForMultipleObjects([]windows.Handle{info.process, events[ready]}, false, windows.INFINITE)
	if err != nil {
		return err
	}
	if result != windows.WAIT_OBJECT_0+1 {
		if state, e := windows.WaitForSingleObject(events[offline], 0); e == nil && state == windows.WAIT_OBJECT_0 {
			return errChecksumNetwork
		}
		return errors.New("update failed before relaunch")
	}
	launchErr := launch()
	response := accepted
	if launchErr != nil {
		response = failed
	}
	if err = windows.SetEvent(events[response]); err != nil {
		return err
	}
	if _, err = windows.WaitForSingleObject(info.process, windows.INFINITE); err != nil {
		return err
	}
	var code uint32
	if err = windows.GetExitCodeProcess(info.process, &code); err != nil || code != 0 {
		return errors.Join(launchErr, err, fmt.Errorf("elevated updater exited with %d", code))
	}
	return launchErr
}

func randomToken() (token [16]byte) { rand.Read(token[:]); return }

func (s *signals) confirm() error {
	if err := windows.SetEvent(s[ready]); err != nil {
		return err
	}
	state, err := windows.WaitForMultipleObjects([]windows.Handle{s[accepted], s[failed]}, false, 30000)
	if err != nil {
		return err
	}
	if state != windows.WAIT_OBJECT_0 {
		return errors.New("normal user relaunch failed")
	}
	return nil
}

// Do not rely on a digest supplied by a writable plan alone.
func officialChecksum(version, digest string) error {
	client := http.Client{Timeout: 7 * time.Second, CheckRedirect: func(req *http.Request, via []*http.Request) error {
		if len(via) > 5 || req.URL.Scheme != "https" {
			return errors.New("invalid release redirect")
		}
		return nil
	}}
	return verifyChecksum(context.Background(), &client, "https://github.com/pepedd864/open-remote-releases/releases/download/v"+version+"/SHA256SUMS.txt", digest, 500*time.Millisecond)
}

func privateArchive(src, dest string) error {
	if !filepath.IsAbs(src) || len(filepath.VolumeName(src)) != 2 {
		return errors.New("local ZIP required")
	}
	name, err := windows.UTF16PtrFromString(src)
	if err != nil {
		return err
	}
	h, err := windows.CreateFile(name, windows.GENERIC_READ, windows.FILE_SHARE_READ, nil, windows.OPEN_EXISTING, windows.SECURITY_SQOS_PRESENT|windows.SECURITY_ANONYMOUS, 0)
	if err != nil {
		return err
	}
	in := os.NewFile(uintptr(h), src)
	defer in.Close()
	if info, err := in.Stat(); err != nil || !info.Mode().IsRegular() || info.Size() > 2<<30 {
		return errors.New("invalid Windows ZIP")
	}
	out, err := os.OpenFile(dest, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
	if err != nil {
		return err
	}
	_, err = io.Copy(out, in)
	return errors.Join(err, out.Close())
}

func elevatedUpdate(args []string) (err error) {
	if len(args) != 6 || !windows.GetCurrentProcessToken().IsElevated() {
		return errors.New("invalid elevated update")
	}
	archive, digest, version, executable, previous, token := args[0], args[1], args[2], args[3], args[4], args[5]
	next, err := releaseNumber(version)
	if err != nil {
		return err
	}
	root, err := installationRoot(executable)
	if err != nil {
		return err
	}
	machine, err := machineRoot()
	if err != nil {
		return err
	}
	worker, err := elevationWorker(executable)
	if err != nil {
		return err
	}
	self, err := os.Executable()
	if err != nil || !strings.EqualFold(worker, self) {
		return errors.New("unexpected elevation worker")
	}
	var events signals
	defer events.close()
	if err = events.open(token, false); err != nil {
		return err
	}
	pf := filepath.Dir(machine)
	if err = winsvc.Protected(pf); err != nil {
		return err
	}
	stage, err := os.MkdirTemp(pf, stagePrefix)
	if err != nil {
		return err
	}
	defer func() {
		if !errors.Is(err, errRecovery) {
			_ = os.RemoveAll(stage)
		}
	}()
	if err = winsvc.Protected(stage); err != nil {
		return err
	}
	zip := filepath.Join(stage, "download.zip")
	if err = privateArchive(archive, zip); err != nil {
		return err
	}
	actual, err := checksum(zip)
	if err != nil || actual != digest {
		return errors.New("Windows update archive changed")
	}
	if err = officialChecksum(version, actual); err != nil {
		if errors.Is(err, errChecksumNetwork) {
			_ = windows.SetEvent(events[offline])
		}
		return err
	}
	payload := filepath.Join(stage, "payload")
	if err = unpack(zip, payload, false); err != nil {
		return err
	}
	if err = validate(executable, payload, version); err != nil {
		return err
	}
	// Only the fixed Program Files installation is ever overwritten as admin.
	// A portable directory is an identity only, never an elevated destination.
	service, err := winsvc.ServiceFor(executable)
	if err != nil {
		return err
	}
	if !strings.EqualFold(root, machine) {
		if !strings.EqualFold(service, self) {
			return errors.New("portable service changed")
		}
		return winsvc.UpdateImage(filepath.Join(payload, "open-remote.exe"), filepath.Join(root, "open-remote.exe"), events.confirm)
	}
	executable = filepath.Join(machine, "OpenRemote.exe")
	if err = winsvc.Protected(executable); err != nil {
		return err
	}
	current, err := fileVersion(executable)
	if err != nil {
		return err
	}
	number, err := releaseNumber(current)
	if err != nil || next <= number {
		return errors.New("Windows version did not increase")
	}
	existing, err := checksum(executable)
	if err != nil || existing != previous {
		return errors.New("installed version changed")
	}
	change := func(bool) error { return nil }
	if service != "" {
		if !strings.EqualFold(service, filepath.Join(machine, "open-remote.exe")) {
			return errors.New("repair the installed service first")
		}
		m, err := mgr.Connect()
		if err != nil {
			return err
		}
		defer m.Disconnect()
		s, err := m.OpenService(winsvc.Name)
		if err != nil {
			return err
		}
		defer s.Close()
		status, err := s.Query()
		if err != nil {
			return err
		}
		if status.State != svc.Stopped {
			change = func(start bool) error { return winsvc.SetRunning(s, start) }
		}
	}
	return transaction(change, func() (func() error, error) {
		return overlayChecked(machine, payload, filepath.Join(stage, "previous"), winsvc.Protected)
	}, events.confirm)
}
