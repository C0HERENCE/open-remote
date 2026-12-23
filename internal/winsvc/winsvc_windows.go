// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

//go:build windows

package winsvc

import (
	"context"
	"crypto/rand"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
	"golang.org/x/sys/windows/svc"
	"golang.org/x/sys/windows/svc/mgr"
)

const (
	serviceDisplayName      = "OpenRemoteService v2"
	desktopHelperExecutable = "OpenRemoteDesktopHelper.exe"
)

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

// Main handles `open-remote service <install|uninstall|run>`. Install and
// uninstall need an administrator.
func Main(ctx context.Context, args []string) error {
	if len(args) < 1 {
		return fmt.Errorf("usage: open-remote service {install|uninstall|run|vdd-install|vdd-uninstall}")
	}
	switch args[0] {
	case "install":
		exe, err := os.Executable()
		if err != nil {
			return err
		}
		return InstallImage(exe, exe)
	case "migrate-user":
		return migrateUser()
	case "uninstall-owned":
		return uninstallOwned()
	case "stop":
		return manage(false)
	case "stop-setup":
		return setupService(false)
	case "resume-safe":
		return setupService(true)
	case "check-setup":
		pf, err := ProgramFiles()
		if err != nil {
			return err
		}
		if len(args) != 2 || !strings.EqualFold(filepath.Join(pf, Name), args[1]) {
			return errors.New("unexpected installation directory")
		}
		if err = Protected(pf); err != nil {
			return err
		}
		if _, err = os.Lstat(args[1]); os.IsNotExist(err) {
			return nil
		}
		return filepath.WalkDir(args[1], func(path string, _ os.DirEntry, err error) error {
			if err != nil {
				return err
			}
			return Protected(path)
		})
	case "launch":
		if !NormalUser() {
			return errors.New("refusing to launch elevated")
		}
		exe, err := os.Executable()
		if err != nil {
			return err
		}
		cmd := exec.Command(filepath.Join(filepath.Dir(exe), "OpenRemote.exe"))
		cmd.Dir = filepath.Dir(exe)
		return cmd.Start()
	case "uninstall":
		return manage(true)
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
		return serve(ctx, nil)
	}
	return fmt.Errorf("unknown service command %q", args[0])
}

// SetRunning waits for the SCM state, including a stop already in progress.
func SetRunning(s *mgr.Service, running bool) error {
	target := svc.Stopped
	if running {
		target = svc.Running
	}
	sent := false
	for until := time.Now().Add(20 * time.Second); time.Now().Before(until); time.Sleep(150 * time.Millisecond) {
		status, err := s.Query()
		if err != nil {
			return err
		}
		if status.State == target {
			return nil
		}
		if status.State == svc.StopPending || status.State == svc.StartPending {
			continue
		}
		if sent {
			if running && status.State == svc.Stopped {
				return errors.New("service exited during startup")
			}
			continue
		}
		if running {
			err = s.Start()
			if errors.Is(err, windows.ERROR_SERVICE_ALREADY_RUNNING) {
				err = nil
			}
		} else {
			_, err = s.Control(svc.Stop)
			if errors.Is(err, windows.ERROR_SERVICE_NOT_ACTIVE) {
				err = nil
			}
		}
		if err != nil {
			return err
		}
		sent = true
	}
	return errors.New("service state change timed out")
}

// InstallImage installs the local helper or a verified update for a portable
// app. Never use the attribution argument to locate files to copy or execute.
func InstallImage(source, origin string) error {
	return UpdateImage(source, origin, nil)
}

// UpdateImage can hold the previous registration until the ordinary
// application confirms it started. A portable update cannot create a service.
func UpdateImage(source, origin string, confirm func() error) error {
	m, err := mgr.Connect()
	if err != nil {
		return err
	}
	defer m.Disconnect()
	exe, err := serviceImage(source, origin)
	if err != nil {
		return err
	}
	args := []string{"service", "run"}
	if !strings.EqualFold(exe, origin) {
		args = append(args, origin)
	}
	s, err := m.OpenService(Name)
	if errors.Is(err, windows.ERROR_SERVICE_DOES_NOT_EXIST) {
		if confirm != nil {
			return errors.New("portable service disappeared")
		}
		s, err = m.CreateService(Name, exe, mgr.Config{DisplayName: serviceDisplayName,
			Description: "Lets remote sessions see and control the lock screen, the sign-in screen and UAC prompts.",
			StartType:   mgr.StartAutomatic}, args...)
		if err != nil {
			return err
		}
		defer s.Close()
		s.SetRecoveryActions([]mgr.RecoveryAction{{Type: mgr.ServiceRestart, Delay: 5 * time.Second}}, 86400)
		if err = SetRunning(s, true); err != nil {
			return errors.Join(err, s.Delete())
		}
	} else {
		if err != nil {
			return err
		}
		defer s.Close()
		old, err := s.Config()
		if err != nil {
			return err
		}
		if confirm != nil {
			current, path, err := ServiceOrigin(old.BinaryPathName)
			self, e := os.Executable()
			if err != nil || e != nil || !strings.EqualFold(current, self) || !strings.EqualFold(path, origin) {
				return errors.New("portable service changed")
			}
		}
		state, err := s.Query()
		if err != nil {
			return err
		}
		if err = SetRunning(s, false); err != nil {
			return err
		}
		cfg := old
		cfg.BinaryPathName = windows.ComposeCommandLine(append([]string{exe}, args...))
		cfg.DisplayName = serviceDisplayName
		cfg.StartType = mgr.StartAutomatic
		if err = s.UpdateConfig(cfg); err == nil {
			err = SetRunning(s, true)
		}
		if err == nil && confirm != nil {
			if err = confirm(); err != nil {
				if stop := SetRunning(s, false); stop != nil {
					return errors.Join(err, stop)
				}
			}
		}
		if err != nil {
			// Never restore an old SYSTEM registration in a writable location.
			previous, _, parseErr := ServiceOrigin(old.BinaryPathName)
			if parseErr != nil || Protected(previous) != nil {
				return errors.Join(err, s.Delete())
			}
			if restore := s.UpdateConfig(old); restore != nil {
				return errors.Join(err, restore)
			}
			if state.State == svc.Running {
				return errors.Join(err, SetRunning(s, true))
			}
			return err
		}
	}
	_ = cleanImages(exe)
	return nil
}

func manage(remove bool) error {
	m, err := mgr.Connect()
	if err != nil {
		return err
	}
	defer m.Disconnect()
	s, err := m.OpenService(Name)
	if errors.Is(err, windows.ERROR_SERVICE_DOES_NOT_EXIST) {
		if remove {
			return cleanImages("")
		}
		return nil
	}
	if err != nil {
		return err
	}
	defer s.Close()
	if err = SetRunning(s, false); err != nil || !remove {
		return err
	}
	if err = s.Delete(); err != nil {
		return err
	}
	return cleanImages("")
}

type handler struct{}

func (*handler) Execute(_ []string, requests <-chan svc.ChangeRequest, status chan<- svc.Status) (bool, uint32) {
	status <- svc.Status{State: svc.StartPending}
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	ready := make(chan struct{})
	go func() { done <- serve(ctx, ready) }()
	select {
	case <-ready:
	case <-done:
		cancel()
		return false, 1
	}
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
				select {
				case <-done:
				case <-time.After(6 * time.Second):
				}
				return false, 0
			}
		case <-done:
			cancel()
			return false, 1
		}
	}
}

// launch starts the desktop helper as SYSTEM in [session] on its interactive
// window station.
func launch(session uint32, desk, mode string) (windows.ProcessInformation, error) {
	exe, err := os.Executable()
	if err != nil {
		return windows.ProcessInformation{}, err
	}
	helper := filepath.Join(filepath.Dir(exe), desktopHelperExecutable)
	if err := Protected(helper); err != nil {
		return windows.ProcessInformation{}, fmt.Errorf("%s is unavailable: %w", desktopHelperExecutable, err)
	}
	var own windows.Token
	if err := windows.OpenProcessToken(windows.CurrentProcess(), windows.TOKEN_DUPLICATE|windows.TOKEN_QUERY|windows.TOKEN_ASSIGN_PRIMARY|windows.TOKEN_ADJUST_SESSIONID|windows.TOKEN_ADJUST_DEFAULT, &own); err != nil {
		return windows.ProcessInformation{}, fmt.Errorf("token: %w", err)
	}
	defer own.Close()
	var token windows.Token
	if err := windows.DuplicateTokenEx(own, windows.MAXIMUM_ALLOWED, nil, windows.SecurityIdentification, windows.TokenPrimary, &token); err != nil {
		return windows.ProcessInformation{}, fmt.Errorf("duplicate token: %w", err)
	}
	defer token.Close()
	if err := windows.SetTokenInformation(token, windows.TokenSessionId, (*byte)(unsafe.Pointer(&session)), uint32(unsafe.Sizeof(session))); err != nil {
		return windows.ProcessInformation{}, fmt.Errorf("session: %w", err)
	}
	desktop, _ := windows.UTF16PtrFromString(`winsta0\default`)
	startup := &windows.StartupInfo{Cb: uint32(unsafe.Sizeof(windows.StartupInfo{})), Desktop: desktop}
	var info windows.ProcessInformation
	command, _ := windows.UTF16PtrFromString(windows.ComposeCommandLine([]string{helper, "--protected-v2", desk, mode, strconv.Itoa(os.Getpid())}))
	app, _ := windows.UTF16PtrFromString(helper)
	if err := windows.CreateProcessAsUser(token, app, command, nil, nil, false, windows.CREATE_NO_WINDOW|windows.CREATE_UNICODE_ENVIRONMENT, nil, nil, startup, &info); err != nil {
		return windows.ProcessInformation{}, fmt.Errorf("start helper: %w", err)
	}
	windows.CloseHandle(info.Thread)
	return info, nil
}

// Bounded overlapped operations keep idle clients from stalling shutdown.
// Drain cancellation before releasing the OVERLAPPED and its buffer.
func pipeIO(pipe windows.Handle, timeout uint32, op func(*windows.Overlapped) error) (uint32, error) {
	event, err := windows.CreateEvent(nil, 1, 0, nil)
	if err != nil {
		return 0, err
	}
	defer windows.CloseHandle(event)
	ov := windows.Overlapped{HEvent: event}
	err = op(&ov)
	if err != nil && err != windows.ERROR_IO_PENDING {
		return 0, err
	}
	var n uint32
	if err == windows.ERROR_IO_PENDING {
		state, e := windows.WaitForSingleObject(event, timeout)
		if e != nil || state != windows.WAIT_OBJECT_0 {
			windows.CancelIoEx(pipe, &ov)
			if err = windows.GetOverlappedResult(pipe, &ov, &n, true); err != nil {
				return 0, err
			}
			return n, nil
		}
	}
	err = windows.GetOverlappedResult(pipe, &ov, &n, true)
	return n, err
}

func connect(pipe windows.Handle, timeout uint32) error {
	_, err := pipeIO(pipe, timeout, func(o *windows.Overlapped) error { return windows.ConnectNamedPipe(pipe, o) })
	if err == windows.ERROR_PIPE_CONNECTED {
		return nil
	}
	return err
}

func pipeACL(user login, legacy bool) (*windows.SecurityAttributes, error) {
	// Data, read attributes and synchronize only. GENERIC_WRITE would
	// also grant FILE_CREATE_PIPE_INSTANCE, allowing extra servers.
	dacl := "D:P(A;;GA;;;SY)(A;;GA;;;BA)"
	if user.sid != "" {
		access := "0x00100083"
		if legacy {
			access = "GRGW"
		} // one permanently occupied warning-only instance
		dacl += "(A;;" + access + ";;;" + user.sid + ")"
	}
	sd, err := windows.SecurityDescriptorFromString(dacl)
	if err != nil {
		return nil, err
	}
	return &windows.SecurityAttributes{Length: uint32(unsafe.Sizeof(windows.SecurityAttributes{})), SecurityDescriptor: sd}, nil
}

type desktopGrant struct {
	owner   processID
	control bool
	helper  windows.Handle
}

type broker struct {
	mu      sync.Mutex
	grants  map[uint32]desktopGrant
	lastSAS time.Time
	tasks   sync.WaitGroup
}

func serve(ctx context.Context, ready chan struct{}) error {
	expected, err := loadCaller()
	if err != nil {
		return err
	}
	if VirtualDisplayInstalled() && !VirtualDisplayEnabled() {
		_ = writeVDDSettings(1920, 1080, 1, nil)
	}
	b := broker{grants: make(map[uint32]desktopGrant)}
	ctx, cancel := context.WithCancel(ctx)
	defer b.tasks.Wait()
	defer cancel()
	name, _ := windows.UTF16PtrFromString(PipeName)
	user := consoleLogin()
	attrs, err := pipeACL(user, false)
	if err != nil {
		return err
	}
	create := func(first uint32) (windows.Handle, error) {
		return windows.CreateNamedPipe(name, windows.PIPE_ACCESS_DUPLEX|windows.FILE_FLAG_OVERLAPPED|windows.WRITE_DAC|first,
			windows.PIPE_TYPE_BYTE|windows.PIPE_READMODE_BYTE|windows.PIPE_WAIT|windows.PIPE_REJECT_REMOTE_CLIENTS,
			windows.PIPE_UNLIMITED_INSTANCES, 4096, 4096, 0, attrs)
	}
	pipe, err := create(windows.FILE_FLAG_FIRST_PIPE_INSTANCE)
	if err != nil {
		return err
	}
	defer func() { windows.CloseHandle(pipe) }()
	b.tasks.Add(1)
	go func() { defer b.tasks.Done(); legacyNotice(ctx, expected) }()
	if ready != nil {
		close(ready)
	}
	slots := make(chan struct{}, 16)
	for ctx.Err() == nil {
		if current := consoleLogin(); current != user {
			user = current
			if attrs, err = pipeACL(user, false); err != nil {
				return err
			}
			acl, _, err := attrs.SecurityDescriptor.DACL()
			if err != nil {
				return err
			}
			if err = windows.SetSecurityInfo(pipe, windows.SE_KERNEL_OBJECT, windows.DACL_SECURITY_INFORMATION, nil, nil, acl, nil); err != nil {
				return err
			}
		}
		err = connect(pipe, 1000)
		if err == windows.ERROR_OPERATION_ABORTED {
			continue
		}
		var stamp windows.Filetime
		windows.GetSystemTimePreciseAsFileTime(&stamp)
		// Keep one instance open across accepts, including login transitions.
		next, e := create(0)
		if e != nil {
			return e
		}
		client := pipe
		pipe = next
		if err != nil {
			windows.CloseHandle(client)
			continue
		}
		select {
		case slots <- struct{}{}:
			b.tasks.Add(1)
			go func(h windows.Handle, accepted int64) {
				defer b.tasks.Done()
				defer func() { <-slots }()
				defer windows.CloseHandle(h)
				b.handle(ctx, h, accepted, expected)
			}(client, stamp.Nanoseconds())
		default:
			windows.CloseHandle(client)
		}
	}
	return nil
}

func (b *broker) handle(ctx context.Context, pipe windows.Handle, accepted int64, expected callerManifest) {
	client, err := authenticate(pipe, accepted, expected)
	if err != nil {
		return
	}
	defer windows.CloseHandle(client.process)
	var line [4096]byte
	var done uint32
	deadline := time.Now().Add(3 * time.Second)
	used := 0
	for used < len(line) && time.Now().Before(deadline) {
		n, err := pipeIO(pipe, 2000, func(o *windows.Overlapped) error { return windows.ReadFile(pipe, line[used:], &done, o) })
		if err != nil || n == 0 {
			return
		}
		used += int(n)
		if line[used-1] == '\n' {
			break
		}
	}
	request, valid := parseRequest(line[:used])
	reply := Reply{Error: "Update OpenRemote and the system helper together"}
	if used > 0 && line[used-1] == '\n' && valid && client.current() && ctx.Err() == nil {
		reply = b.dispatch(ctx, client, request)
	}
	reply.Version = 2
	data, _ := json.Marshal(reply)
	data = append(data, '\n')
	_, _ = pipeIO(pipe, 2000, func(o *windows.Overlapped) error { return windows.WriteFile(pipe, data, &done, o) })
}

func (b *broker) dispatch(ctx context.Context, c caller, r Request) Reply {
	if r.SAS {
		b.mu.Lock()
		grant, ok := b.grants[r.Helper]
		now := time.Now()
		permit := ok && allowSAS(c.processID, grant.owner, grant.control, alive(grant.helper), b.lastSAS, now)
		if permit {
			b.lastSAS = now
		}
		b.mu.Unlock()
		if !permit {
			return Reply{Error: "SAS requires a live control session and a five second interval"}
		}
		if err := sendSAS(); err != nil {
			return Reply{Error: err.Error()}
		}
		return Reply{}
	}
	if r.Display != "" {
		if !VirtualDisplayInstalled() {
			return Reply{Error: "the virtual display driver is not installed"}
		}
		if err := setVirtualDisplay(r.Display == "on", r.Width, r.Height, max(1, r.Count), r.Modes); err != nil {
			return Reply{Error: err.Error()}
		}
		return Reply{}
	}
	return b.desktop(ctx, c, r.Desk)
}

// The caller never supplies a pipe name. Only SYSTEM may open the client
// end. Check the child while retaining its original process handle, then
// duplicate the connected server end into the pinned application process.
func (b *broker) desktop(ctx context.Context, c caller, mode string) Reply {
	failure := Reply{Error: "protected desktop helper unavailable"}
	var nonce [24]byte
	rand.Read(nonce[:])
	path := fmt.Sprintf(`\\.\pipe\openremote-desk-%x`, nonce)
	name, _ := windows.UTF16PtrFromString(path)
	sd, err := windows.SecurityDescriptorFromString("D:P(A;;GA;;;SY)")
	if err != nil {
		return failure
	}
	attrs := windows.SecurityAttributes{Length: uint32(unsafe.Sizeof(windows.SecurityAttributes{})), SecurityDescriptor: sd}
	pipe, err := windows.CreateNamedPipe(name, windows.PIPE_ACCESS_DUPLEX|windows.FILE_FLAG_FIRST_PIPE_INSTANCE|windows.FILE_FLAG_OVERLAPPED,
		windows.PIPE_TYPE_BYTE|windows.PIPE_WAIT|windows.PIPE_REJECT_REMOTE_CLIENTS, 1, 1<<20, 1<<16, 0, &attrs)
	if err != nil {
		return failure
	}
	defer windows.CloseHandle(pipe)
	child, err := launch(c.user.session, path, mode)
	if err != nil {
		return failure
	}
	handedOff := false
	defer func() {
		if !handedOff {
			windows.TerminateProcess(child.Process, 1)
			windows.CloseHandle(child.Process)
		}
	}()
	var peer uint32
	if connect(pipe, 5000) != nil || windows.GetNamedPipeClientProcessId(pipe, &peer) != nil || peer != child.ProcessId ||
		!alive(child.Process) || !c.current() || ctx.Err() != nil {
		return failure
	}
	var out, watch windows.Handle
	self := windows.CurrentProcess()
	if windows.DuplicateHandle(self, c.process, self, &watch, windows.SYNCHRONIZE, false, 0) != nil {
		return failure
	}
	if windows.DuplicateHandle(self, pipe, c.process, &out, windows.FILE_READ_DATA|windows.FILE_WRITE_DATA|windows.FILE_READ_ATTRIBUTES|windows.SYNCHRONIZE, false, 0) != nil {
		windows.CloseHandle(watch)
		return failure
	}
	handedOff = true
	b.mu.Lock()
	b.grants[peer] = desktopGrant{c.processID, mode == "control", child.Process}
	b.mu.Unlock()
	b.tasks.Add(1)
	go func() {
		defer b.tasks.Done()
		defer windows.CloseHandle(watch)
		defer windows.CloseHandle(child.Process)
		for alive(child.Process) {
			if ctx.Err() != nil || !alive(watch) || c.user != consoleLogin() {
				windows.TerminateProcess(child.Process, 1)
				windows.WaitForSingleObject(child.Process, 1500)
				break
			}
			windows.WaitForSingleObject(child.Process, 500)
		}
		b.mu.Lock()
		if b.grants[peer].helper == child.Process {
			delete(b.grants, peer)
		}
		b.mu.Unlock()
	}()
	return Reply{PID: peer, Handle: uintptr(out)}
}

// Pre-v2 clients request GENERIC_WRITE and cannot connect to the restricted
// endpoint. Reserve their old name with exactly ONE instance for its entire
// lifetime. It never reads a command, dispatches an operation or grants a
// handle. The previous client ignores error text, so notify its logon directly.
func legacyNotice(ctx context.Context, expected callerManifest) {
	user := consoleLogin()
	attrs, err := pipeACL(user, true)
	if err != nil {
		return
	}
	name, _ := windows.UTF16PtrFromString(legacyPipeName)
	pipe, err := windows.CreateNamedPipe(name, windows.PIPE_ACCESS_DUPLEX|windows.FILE_FLAG_FIRST_PIPE_INSTANCE|windows.FILE_FLAG_OVERLAPPED|windows.WRITE_DAC,
		windows.PIPE_TYPE_BYTE|windows.PIPE_WAIT|windows.PIPE_REJECT_REMOTE_CLIENTS, 1, 512, 4096, 0, attrs)
	if err != nil {
		return
	}
	defer windows.CloseHandle(pipe)
	var warned login
	for ctx.Err() == nil {
		if loginNow := consoleLogin(); loginNow != user {
			user = loginNow
			attrs, err = pipeACL(user, true)
			if err != nil {
				return
			}
			acl, _, err := attrs.SecurityDescriptor.DACL()
			if err != nil || windows.SetSecurityInfo(pipe, windows.SE_KERNEL_OBJECT, windows.DACL_SECURITY_INFORMATION, nil, nil, acl, nil) != nil {
				return
			}
		}
		err = connect(pipe, 1000)
		if err == windows.ERROR_OPERATION_ABORTED {
			continue
		}
		if err == nil && warned != user {
			var stamp windows.Filetime
			windows.GetSystemTimePreciseAsFileTime(&stamp)
			if c, err := authenticate(pipe, stamp.Nanoseconds(), expected); err == nil {
				if c.current() && c.user == user {
					warned = user
					warnLegacy(user.session)
				}
				windows.CloseHandle(c.process)
			}
		}
		windows.DisconnectNamedPipe(pipe)
	}
}

func warnLegacy(session uint32) {
	title, _ := windows.UTF16FromString("OpenRemote")
	message, _ := windows.UTF16FromString("应用和系统助手版本不匹配。请使用新版安装程序同时更新。\nUpdate OpenRemote and its system helper together using the latest installer.")
	var response uint32
	windows.NewLazySystemDLL("wtsapi32.dll").NewProc("WTSSendMessageW").Call(0, uintptr(session),
		uintptr(unsafe.Pointer(&title[0])), uintptr((len(title)-1)*2),
		uintptr(unsafe.Pointer(&message[0])), uintptr((len(message)-1)*2), windows.MB_ICONWARNING, 30,
		uintptr(unsafe.Pointer(&response)), 0)
}
