// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package winsvc

import (
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
	"unsafe"

	"golang.org/x/sys/windows"
	"golang.org/x/sys/windows/registry"
	"golang.org/x/sys/windows/svc"
	"golang.org/x/sys/windows/svc/mgr"
)

const userUninstallKey = `Software\Microsoft\Windows\CurrentVersion\Uninstall\org.openremote.app_is1`

// Invoked by ExecAsOriginalUser, including over-the-shoulder elevation.
// Never execute an HKCU uninstall string with the installer's privileges.
func migrateUser() error {
	if !NormalUser() {
		return errors.New("no original user token")
	}
	exe, err := os.Executable()
	if err != nil {
		return err
	}
	pf, err := ProgramFiles()
	if err != nil {
		return err
	}
	if !strings.EqualFold(filepath.Dir(exe), filepath.Join(pf, Name)) {
		return errors.New("migration requires the machine installation")
	}
	key, err := registry.OpenKey(registry.CURRENT_USER, userUninstallKey, registry.QUERY_VALUE|registry.WOW64_64KEY)
	if errors.Is(err, registry.ErrNotExist) {
		return nil
	}
	if err != nil {
		return err
	}
	dir, _, err := key.GetStringValue("InstallLocation")
	raw, _, readErr := key.GetStringValue("UninstallString")
	key.Close()
	if readErr != nil {
		return readErr
	}
	if err != nil {
		return err
	}
	dir = filepath.Clean(dir)
	if !filepath.IsAbs(dir) || len(filepath.VolumeName(dir)) != 2 {
		return errors.New("unknown user installation")
	}
	path := strings.Trim(strings.TrimSpace(raw), `"`)
	if !strings.EqualFold(filepath.Dir(path), dir) || !regexp.MustCompile(`(?i)^unins[0-9]{3}\.exe$`).MatchString(filepath.Base(path)) {
		return errors.New("unexpected uninstall program")
	}
	if strings.EqualFold(dir, filepath.Dir(exe)) {
		return errors.New("overlapping installations")
	}
	oldApp := filepath.Join(dir, "OpenRemote.exe")
	if err = closeOldApp(oldApp); err != nil {
		return err
	}
	cmd := exec.Command(path, "/VERYSILENT", "/SUPPRESSMSGBOXES", "/NORESTART", "/CLOSEAPPLICATIONS", "/NORESTARTAPPLICATIONS")
	cmd.Dir = dir
	if err = cmd.Run(); err != nil {
		return err
	}
	check, err := registry.OpenKey(registry.CURRENT_USER, userUninstallKey, registry.QUERY_VALUE|registry.WOW64_64KEY)
	if errors.Is(err, registry.ErrNotExist) {
		return migrateLogin(oldApp, filepath.Join(filepath.Dir(exe), "OpenRemote.exe"))
	}
	if err != nil {
		return err
	}
	check.Close()
	return errors.New("old uninstall entry is still present")
}

func closeOldApp(path string) error {
	snap, err := windows.CreateToolhelp32Snapshot(windows.TH32CS_SNAPPROCESS, 0)
	if err != nil {
		return err
	}
	defer windows.CloseHandle(snap)
	entry := windows.ProcessEntry32{Size: uint32(unsafe.Sizeof(windows.ProcessEntry32{}))}
	for err = windows.Process32First(snap, &entry); err == nil; err = windows.Process32Next(snap, &entry) {
		if !strings.EqualFold(windows.UTF16ToString(entry.ExeFile[:]), filepath.Base(path)) {
			continue
		}
		if e := closeMatchingApp(entry.ProcessID, path); e != nil {
			return e
		}
	}
	if errors.Is(err, windows.ERROR_NO_MORE_FILES) {
		return nil
	}
	return err
}

func closeMatchingApp(pid uint32, path string) error {
	handle, err := windows.OpenProcess(windows.PROCESS_QUERY_LIMITED_INFORMATION|windows.SYNCHRONIZE|windows.PROCESS_TERMINATE, false, pid)
	if err != nil {
		return nil
	} // An inaccessible process may belong to another user.
	defer windows.CloseHandle(handle)
	buf := make([]uint16, 32768)
	size := uint32(len(buf))
	if windows.QueryFullProcessImageName(handle, 0, &buf[0], &size) != nil || !strings.EqualFold(path, windows.UTF16ToString(buf)) {
		return nil
	}
	post := windows.NewLazySystemDLL("user32.dll").NewProc("PostMessageW")
	callback := windows.NewCallback(func(hwnd windows.HWND, _ uintptr) uintptr {
		var id uint32
		windows.GetWindowThreadProcessId(hwnd, &id)
		if id == pid {
			post.Call(uintptr(hwnd), 0x0010, 0, 0)
		} // WM_CLOSE
		return 1
	})
	if err = windows.EnumWindows(callback, nil); err != nil {
		return err
	}
	result, err := windows.WaitForSingleObject(handle, 5000)
	if err != nil || result == windows.WAIT_OBJECT_0 {
		return err
	}
	// The tray setting may convert WM_CLOSE into Hide. Keep the original
	// handle throughout so PID reuse cannot target a different process.
	if err = windows.TerminateProcess(handle, 0); err != nil {
		return err
	}
	result, err = windows.WaitForSingleObject(handle, 5000)
	if err != nil {
		return err
	}
	if result != windows.WAIT_OBJECT_0 {
		return fmt.Errorf("old application did not exit: %s", path)
	}
	return nil
}

// ServiceFor returns the active registration only for the specified bundle.
// Query-only handles allow this check without prompting the user.
func ServiceFor(executable string) (string, error) {
	manager, err := windows.OpenSCManager(nil, nil, windows.SC_MANAGER_CONNECT)
	if err != nil {
		return "", err
	}
	defer windows.CloseServiceHandle(manager)
	name, err := windows.UTF16PtrFromString(Name)
	if err != nil {
		return "", err
	}
	handle, err := windows.OpenService(manager, name, windows.SERVICE_QUERY_CONFIG)
	if errors.Is(err, windows.ERROR_SERVICE_DOES_NOT_EXIST) {
		return "", nil
	}
	if err != nil {
		return "", err
	}
	query := &mgr.Service{Name: Name, Handle: handle}
	defer query.Close()
	cfg, err := query.Config()
	if err != nil {
		return "", err
	}
	worker, origin, err := ServiceOrigin(cfg.BinaryPathName)
	if err != nil {
		return "", err
	}
	if !strings.EqualFold(filepath.Clean(origin), filepath.Join(filepath.Dir(executable), "open-remote.exe")) {
		return "", nil
	}
	return worker, nil
}

func uninstallOwned() error {
	exe, err := os.Executable()
	if err != nil {
		return err
	}
	worker, err := ServiceFor(exe)
	if err != nil || worker == "" {
		return err
	}
	if !windows.GetCurrentProcessToken().IsElevated() {
		return errors.New("service removal requires approval")
	}
	return manage(true)
}

// Setup can be cancelled or fail after PrepareToInstall. Only restore the
// same previously running, protected service. The marker lives beside
// Inno's extracted worker and is removed with its temporary directory.
func setupService(resume bool) error {
	exe, err := os.Executable()
	if err != nil {
		return err
	}
	marker := exe + ".restart"
	m, err := mgr.Connect()
	if err != nil {
		return err
	}
	defer m.Disconnect()
	s, err := m.OpenService(Name)
	if errors.Is(err, windows.ERROR_SERVICE_DOES_NOT_EXIST) {
		return nil
	}
	if err != nil {
		return err
	}
	defer s.Close()
	cfg, err := s.Config()
	if err != nil {
		return err
	}
	worker, _, err := ServiceOrigin(cfg.BinaryPathName)
	if err != nil {
		return err
	}
	if resume {
		data, err := os.ReadFile(marker)
		if os.IsNotExist(err) {
			return nil
		}
		if err != nil || string(data) != cfg.BinaryPathName {
			return errors.New("service changed during setup")
		}
		if err = Protected(worker); err != nil {
			return err
		}
		return SetRunning(s, true)
	}
	state, err := s.Query()
	if err != nil {
		return err
	}
	if state.State == svc.Running && Protected(worker) == nil {
		f, err := os.OpenFile(marker, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
		if err != nil {
			return err
		}
		_, err = f.WriteString(cfg.BinaryPathName)
		if err = errors.Join(err, f.Close()); err != nil {
			return err
		}
	}
	return SetRunning(s, false)
}

// Match the quoted executable written by the Windows launch-at-login toggle.
// A disabled toggle or one configured for a different copy stays untouched.
func migrateLogin(oldApp, newApp string) error {
	key, err := registry.OpenKey(registry.CURRENT_USER, `Software\Microsoft\Windows\CurrentVersion\Run`, registry.QUERY_VALUE|registry.SET_VALUE)
	if errors.Is(err, registry.ErrNotExist) {
		return nil
	}
	if err != nil {
		return err
	}
	defer key.Close()
	value, _, err := key.GetStringValue(Name)
	if errors.Is(err, registry.ErrNotExist) {
		return nil
	}
	if err != nil {
		return err
	}
	if !strings.EqualFold(value, `"`+oldApp+`"`) {
		return nil
	}
	return key.SetStringValue(Name, `"`+newApp+`"`)
}
