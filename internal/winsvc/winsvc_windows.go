// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

//go:build windows

package winsvc

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
	"golang.org/x/sys/windows/svc"
	"golang.org/x/sys/windows/svc/mgr"
)

const (
	serviceDisplayName      = "Open Remote Service"
	desktopHelperExecutable = "OpenRemoteDesktopHelper.exe"
)

// Main handles `open-remote service <install|uninstall|run>`. Install and
// uninstall need an administrator.
func Main(ctx context.Context, args []string) error {
	if len(args) < 1 {
		return fmt.Errorf("usage: open-remote service {install|uninstall|run|vdd-install|vdd-uninstall}")
	}
	switch args[0] {
	case "install":
		return install()
	case "uninstall":
		return uninstall()
	case "run":
		return svc.Run(Name, &handler{})
	case "vdd-install":
		// The virtual display driver shipped in vdd\ next to the app.
		exe, err := os.Executable()
		if err != nil {
			return err
		}
		return installVDD(filepath.Join(filepath.Dir(exe), "vdd", "MttVDD.inf"))
	case "vdd-uninstall":
		return uninstallVDD()
	case "microphone-install":
		return installVBCable(ctx)
	case "vdd-status":
		fmt.Printf("installed=%v enabled=%v\n", VirtualDisplayInstalled(), VirtualDisplayEnabled())
		return nil
	case "vdd-preset":
		if !VirtualDisplayInstalled() {
			return fmt.Errorf("the virtual display driver is not installed")
		}
		if len(args) >= 2 && args[1] == "off" {
			return setVirtualDisplay(false, 0, 0, 1, nil)
		}
		width, height, count := 2560, 1440, 1
		if len(args) >= 3 {
			w, errW := strconv.Atoi(args[1])
			h, errH := strconv.Atoi(args[2])
			if errW != nil || errH != nil {
				return fmt.Errorf("usage: open-remote service vdd-preset [off | width height [count]]")
			}
			width, height = w, h
		}
		if len(args) >= 4 {
			c, errC := strconv.Atoi(args[3])
			if errC != nil || c < 1 || c > 4 {
				return fmt.Errorf("count must be 1..4")
			}
			count = c
		}
		return setVirtualDisplay(true, width, height, count, nil)
	case "serve":
		// In the foreground (debugging, as SYSTEM via psexec).
		return serve(ctx)
	}
	return fmt.Errorf("unknown service command %q", args[0])
}

// InstallExitCode reports a bounded reason to the desktop UI without exposing
// paths or raw system messages. Keep in sync with remote_channel.cpp.
func InstallExitCode(err error) int {
	switch {
	case err == nil:
		return 0
	case errors.Is(err, errForeignVDD):
		return 10
	case errors.Is(err, windows.ERROR_CANCELLED):
		return 11
	case errors.Is(err, os.ErrPermission):
		return 12
	case errors.Is(err, os.ErrNotExist):
		return 13
	default:
		return 1
	}
}

func install() error {
	exe, err := os.Executable()
	if err != nil {
		return err
	}
	if _, err := os.Stat(filepath.Join(filepath.Dir(exe), desktopHelperExecutable)); err != nil {
		return fmt.Errorf("%s is missing next to %s: %w", desktopHelperExecutable, exe, err)
	}
	m, err := mgr.Connect()
	if err != nil {
		return fmt.Errorf("需要管理员权限：%w", err)
	}
	defer m.Disconnect()
	if s, err := m.OpenService(Name); err == nil {
		// Reinstall: point it at this copy.
		defer s.Close()
		cfg, err := s.Config()
		if err != nil {
			return err
		}
		cfg.DisplayName = serviceDisplayName
		cfg.BinaryPathName = fmt.Sprintf(`"%s" service run`, exe)
		cfg.StartType = mgr.StartAutomatic
		if err := s.UpdateConfig(cfg); err != nil {
			return err
		}
		s.Control(svc.Stop)
		time.Sleep(time.Second)
		if VirtualDisplayInstalled() {
			_ = writeVDDSettings(1920, 1080, 1, nil)
		}
		return s.Start()
	}
	s, err := m.CreateService(Name, exe, mgr.Config{
		DisplayName: serviceDisplayName,
		Description: "Lets remote sessions see and control the lock screen, the sign-in screen and UAC prompts.",
		StartType:   mgr.StartAutomatic,
	}, "service", "run")
	if err != nil {
		return err
	}
	defer s.Close()
	s.SetRecoveryActions([]mgr.RecoveryAction{{Type: mgr.ServiceRestart, Delay: 5 * time.Second}}, 86400)
	if VirtualDisplayInstalled() {
		_ = writeVDDSettings(1920, 1080, 1, nil)
	}
	return s.Start()
}

func uninstall() error {
	m, err := mgr.Connect()
	if err != nil {
		return fmt.Errorf("需要管理员权限：%w", err)
	}
	defer m.Disconnect()
	s, err := m.OpenService(Name)
	if err != nil {
		return nil
	}
	defer s.Close()
	s.Control(svc.Stop)
	return s.Delete()
}

type handler struct{}

func (*handler) Execute(_ []string, requests <-chan svc.ChangeRequest, status chan<- svc.Status) (bool, uint32) {
	status <- svc.Status{State: svc.StartPending}
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() { done <- serve(ctx) }()
	status <- svc.Status{State: svc.Running, Accepts: svc.AcceptStop | svc.AcceptShutdown}
	for {
		select {
		case r := <-requests:
			switch r.Cmd {
			case svc.Interrogate:
				status <- r.CurrentStatus
			case svc.Stop, svc.Shutdown:
				cancel()
				status <- svc.Status{State: svc.StopPending}
				return false, 0
			}
		case <-done:
			cancel()
			return false, 1
		}
	}
}

// serve answers the app's requests on PipeName, one connection at a time.
func serve(ctx context.Context) error {
	// Preload common aspect-ratio & portrait modes without UAC whenever the
	// service starts with MttVDD installed and currently idle.
	if VirtualDisplayInstalled() && !VirtualDisplayEnabled() {
		_ = writeVDDSettings(1920, 1080, 1, nil)
	}
	// SYSTEM and administrators full access; signed-in users may connect
	// (the request is checked: console session only).
	sd, err := windows.SecurityDescriptorFromString("D:P(A;;GA;;;SY)(A;;GA;;;BA)(A;;GRGW;;;AU)")
	if err != nil {
		return err
	}
	attributes := &windows.SecurityAttributes{Length: uint32(unsafe.Sizeof(windows.SecurityAttributes{})), SecurityDescriptor: sd}
	name, _ := windows.UTF16PtrFromString(PipeName)
	for ctx.Err() == nil {
		pipe, err := windows.CreateNamedPipe(name, windows.PIPE_ACCESS_DUPLEX,
			windows.PIPE_TYPE_BYTE|windows.PIPE_READMODE_BYTE|windows.PIPE_WAIT|windows.PIPE_REJECT_REMOTE_CLIENTS,
			windows.PIPE_UNLIMITED_INSTANCES, 4096, 4096, 0, attributes)
		if err != nil {
			return fmt.Errorf("pipe: %w", err)
		}
		connected := make(chan error, 1)
		go func() { connected <- windows.ConnectNamedPipe(pipe, nil) }()
		select {
		case <-ctx.Done():
			windows.CloseHandle(pipe)
			return nil
		case err := <-connected:
			if err != nil && err != windows.ERROR_PIPE_CONNECTED {
				windows.CloseHandle(pipe)
				continue
			}
		}
		// Each connection on its own: a client that never writes holds only
		// its own instance.
		go func() {
			handle(pipe)
			windows.FlushFileBuffers(pipe)
			windows.DisconnectNamedPipe(pipe)
			windows.CloseHandle(pipe)
		}()
	}
	return nil
}

func handle(pipe windows.Handle) {
	reply := func(r Reply) {
		data, _ := json.Marshal(r)
		data = append(data, '\n')
		var done uint32
		windows.WriteFile(pipe, data, &done, nil)
	}
	var line []byte
	buffer := make([]byte, 512)
	for len(line) < 1024 && bytes.IndexByte(line, '\n') < 0 {
		var got uint32
		if windows.ReadFile(pipe, buffer, &got, nil) != nil || got == 0 {
			return
		}
		line = append(line, buffer[:got]...)
	}
	var request Request
	if json.Unmarshal(line, &request) != nil || !ValidRequest(request) {
		reply(Reply{Error: "invalid request"})
		return
	}
	console := windows.WTSGetActiveConsoleSessionId()
	var client uint32
	if err := getNamedPipeClientProcessID(pipe, &client); err != nil {
		reply(Reply{Error: "unknown client"})
		return
	}
	var session uint32
	if windows.ProcessIdToSessionId(client, &session) != nil || session != console {
		reply(Reply{Error: "only the console session's app may ask"})
		return
	}
	if request.SAS {
		if err := sendSAS(); err != nil {
			reply(Reply{Error: err.Error()})
			return
		}
		reply(Reply{})
		return
	}
	if request.Display != "" {
		if !VirtualDisplayInstalled() {
			reply(Reply{Error: "the virtual display driver is not installed"})
			return
		}
		if err := setVirtualDisplay(request.Display == "on", request.Width, request.Height, max(1, request.Count), request.Modes); err != nil {
			reply(Reply{Error: err.Error()})
			return
		}
		reply(Reply{})
		return
	}
	pid, err := launch(console, request.Desk)
	if err != nil {
		reply(Reply{Error: err.Error()})
		return
	}
	reply(Reply{PID: pid})
}

var procGetNamedPipeClientProcessId = windows.NewLazySystemDLL("kernel32.dll").NewProc("GetNamedPipeClientProcessId")

func getNamedPipeClientProcessID(pipe windows.Handle, pid *uint32) error {
	r, _, err := procGetNamedPipeClientProcessId.Call(uintptr(pipe), uintptr(unsafe.Pointer(pid)))
	if r == 0 {
		return err
	}
	return nil
}

// launch starts the desktop helper as SYSTEM in [session] on its interactive
// window station.
func launch(session uint32, desk string) (uint32, error) {
	exe, err := os.Executable()
	if err != nil {
		return 0, err
	}
	helper := filepath.Join(filepath.Dir(exe), desktopHelperExecutable)
	if _, err := os.Stat(helper); err != nil {
		return 0, fmt.Errorf("%s is unavailable: %w", desktopHelperExecutable, err)
	}
	var own windows.Token
	if err := windows.OpenProcessToken(windows.CurrentProcess(), windows.TOKEN_DUPLICATE|windows.TOKEN_QUERY|windows.TOKEN_ASSIGN_PRIMARY|windows.TOKEN_ADJUST_SESSIONID|windows.TOKEN_ADJUST_DEFAULT, &own); err != nil {
		return 0, fmt.Errorf("token: %w", err)
	}
	defer own.Close()
	var token windows.Token
	if err := windows.DuplicateTokenEx(own, windows.MAXIMUM_ALLOWED, nil, windows.SecurityIdentification, windows.TokenPrimary, &token); err != nil {
		return 0, fmt.Errorf("duplicate token: %w", err)
	}
	defer token.Close()
	if err := windows.SetTokenInformation(token, windows.TokenSessionId, (*byte)(unsafe.Pointer(&session)), uint32(unsafe.Sizeof(session))); err != nil {
		return 0, fmt.Errorf("session: %w", err)
	}
	desktop, _ := windows.UTF16PtrFromString(`winsta0\default`)
	startup := &windows.StartupInfo{Cb: uint32(unsafe.Sizeof(windows.StartupInfo{})), Desktop: desktop}
	var info windows.ProcessInformation
	command, _ := windows.UTF16PtrFromString(fmt.Sprintf(`"%s" %s`, helper, desk))
	app, _ := windows.UTF16PtrFromString(helper)
	if err := windows.CreateProcessAsUser(token, app, command, nil, nil, false, windows.CREATE_NO_WINDOW|windows.CREATE_UNICODE_ENVIRONMENT, nil, nil, startup, &info); err != nil {
		return 0, fmt.Errorf("start helper: %w", err)
	}
	windows.CloseHandle(info.Thread)
	windows.CloseHandle(info.Process)
	return info.ProcessId, nil
}
