// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package appupdate

import (
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"unsafe"

	"github.com/pepedd864/open-remote/internal/winsvc"
	"golang.org/x/sys/windows"
)

func installationRoot(executable string) (string, error) {
	if !strings.EqualFold(filepath.Base(executable), "OpenRemote.exe") {
		return "", errors.New("OpenRemote is not running from an installed Windows bundle")
	}
	return filepath.Dir(executable), nil
}

func validate(executable, payload, version string) error {
	for _, name := range []string{
		"OpenRemote.exe", "open-remote.exe", "OpenRemoteDesktopHelper.exe",
		"flutter_windows.dll", "openremote_native_plugin.dll", filepath.Join("data", "app.so"),
		filepath.Join("data", "flutter_assets", "AssetManifest.bin"),
	} {
		info, err := os.Lstat(filepath.Join(payload, name))
		if err != nil || !info.Mode().IsRegular() {
			return fmt.Errorf("missing file in Windows bundle: %s", name)
		}
	}
	info, err := fileVersion(filepath.Join(payload, "OpenRemote.exe"))
	if err != nil || info != version {
		return errors.New("the Windows bundle version does not match the selected release")
	}
	return nil
}

func fileVersion(path string) (string, error) {
	var ignored windows.Handle
	size, err := windows.GetFileVersionInfoSize(path, &ignored)
	if err != nil {
		return "", err
	}
	data := make([]byte, size)
	if err := windows.GetFileVersionInfo(path, 0, size, unsafe.Pointer(&data[0])); err != nil {
		return "", err
	}
	var info *windows.VS_FIXEDFILEINFO
	var length uint32
	err = windows.VerQueryValue(unsafe.Pointer(&data[0]), "\\", unsafe.Pointer(&info), &length)
	if err != nil || info == nil {
		return "", errors.Join(errors.New("missing Windows executable version"), err)
	}
	return fmt.Sprintf("%d.%d.%d", info.FileVersionMS>>16, info.FileVersionMS&0xffff, info.FileVersionLS>>16), nil
}

func machineRoot() (string, error) {
	pf, err := winsvc.ProgramFiles()
	if err != nil {
		return "", err
	}
	return filepath.Join(pf, winsvc.Name), nil
}

func stageParent(root string) string {
	if machine, err := machineRoot(); err == nil && strings.EqualFold(machine, root) {
		return filepath.Clean(os.TempDir())
	}
	// MoveFile cannot move between volumes. Keep portable staging local.
	return root
}

func normalUser() error {
	if !winsvc.NormalUser() {
		return errors.New("update_normal_user_required")
	}
	return nil
}

func preflight(executable string) error {
	_, err := elevationWorker(executable)
	return err
}

func elevationWorker(executable string) (string, error) {
	machine, err := machineRoot()
	if err != nil {
		return "", err
	}
	worker, err := winsvc.ServiceFor(executable)
	if err != nil {
		return "", err
	}
	if strings.EqualFold(filepath.Dir(executable), machine) {
		// The installer reserves this entry point outside the ZIP. It stays
		// unlocked for setup, while the installed CLI can be replaced in-app.
		worker = filepath.Join(machine, "OpenRemoteUpdate.exe")
	}
	if worker != "" {
		if err = winsvc.Protected(worker); err != nil {
			return "", fmt.Errorf("update_reinstall_required: %w", err)
		}
	}
	return worker, nil
}

func waitForExit(ctx context.Context, pid int) error {
	handle, err := windows.OpenProcess(windows.SYNCHRONIZE, false, uint32(pid))
	if errors.Is(err, windows.ERROR_INVALID_PARAMETER) {
		return nil
	}
	if err != nil {
		return err
	}
	defer windows.CloseHandle(handle)
	for ctx.Err() == nil {
		result, err := windows.WaitForSingleObject(handle, 100)
		if err != nil || result == windows.WAIT_OBJECT_0 {
			return err
		}
	}
	return ctx.Err()
}

func replaceUpdate(staged plan, payload string, launch func() error) error {
	if !winsvc.NormalUser() {
		return errors.New("refusing elevated update parent")
	}
	root := filepath.Dir(staged.Executable)
	worker, err := elevationWorker(staged.Executable)
	if err != nil {
		return err
	}
	machine, err := machineRoot()
	if err != nil {
		return err
	}
	if strings.EqualFold(root, machine) {
		return runElevated(worker, staged, launch)
	}
	// A portable app always replaces its own files without elevation. If it
	// owns a protected service, only its new SYSTEM runtime needs approval.
	confirm := launch
	if worker != "" {
		confirm = func() error { return runElevated(worker, staged, launch) }
	}
	return transaction(func(bool) error { return nil }, func() (func() error, error) {
		return overlay(root, payload, filepath.Join(filepath.Dir(payload), "previous"))
	}, confirm)
}

func checkDestination(destination string, directory bool) (bool, error) {
	name, err := windows.UTF16PtrFromString(destination)
	if err != nil {
		return false, err
	}
	attrs, err := windows.GetFileAttributes(name)
	exists := err == nil
	if err != nil && !os.IsNotExist(err) {
		return false, err
	}
	if exists && (attrs&windows.FILE_ATTRIBUTE_REPARSE_POINT != 0 ||
		(attrs&windows.FILE_ATTRIBUTE_DIRECTORY != 0) != directory) {
		return false, fmt.Errorf("incompatible update path: %s", destination)
	}
	return exists, nil
}

func relaunch(executable, download string, failed bool) error {
	if !winsvc.NormalUser() {
		return errors.New("refusing elevated relaunch")
	}
	command := exec.Command(executable)
	command.Dir = filepath.Dir(executable)
	command.Env = restartEnvironment(download, failed)
	err := command.Start()
	return err
}

func relaunchFailure(executable, download string, cause error) error {
	err := relaunch(executable, download, true)
	title, _ := windows.UTF16PtrFromString("OpenRemote")
	text := "未更新。已取消授权或安装失败，请重试。\nUpdate not installed. Approval was cancelled or installation failed."
	if errors.Is(cause, errChecksumNetwork) && !errors.Is(cause, errRecovery) {
		text = "未更新。网络连接失败，无法核对发布校验值。没有更改任何应用文件，请检查网络后重试。\nNetwork error verifying the release. No application files were changed. Check your connection and retry."
	}
	message, _ := windows.UTF16PtrFromString(text)
	// The app was just relaunched and its window would cover this notice.
	windows.MessageBox(0, message, title, windows.MB_ICONWARNING|windows.MB_SETFOREGROUND|windows.MB_TOPMOST)
	return err
}

func relaunchAfterExit(context.Context, string, int, string) error {
	return errors.New("unsupported update command on Windows")
}
