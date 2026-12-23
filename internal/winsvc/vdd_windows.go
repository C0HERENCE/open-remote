// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

//go:build windows

package winsvc

// The virtual display: a root device for the Virtual Display Driver
// (MttVDD, https://github.com/VirtualDrivers/Virtual-Display-Driver, MIT),
// whose files ship next to the app in vdd\. It stays disabled (an enabled
// MttVDD always shows at least one invisible extended screen); the service
// enables it while a session wants it (the monitor is off or missing) and
// disables it afterwards. Installing asks the user once to trust the
// driver's publisher (SignPath Foundation), so the app does it in the
// foreground (`open-remote service vdd-install`, elevated), never the service.
// Another program's MttVDD device (Sunshine) is left alone: two devices of
// the same driver share one settings file.

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"unsafe"

	"golang.org/x/sys/windows"
	"golang.org/x/sys/windows/registry"
)

const (
	vddHardwareID = `Root\MttVDD`
	// OpenRemote's own device: a fixed instance, so Windows keeps its display
	// settings across reinstalls.
	vddInstance = `ROOT\OPENREMOTEVIRTUALDISPLAY\0000`
	// The driver reads its settings file from VDDPATH here.
	vddDriverKey = `SOFTWARE\MikeTheTech\VirtualDisplayDriver`
	// Where OpenRemote records that the device is its own.
	vddRecordKey = `SOFTWARE\OpenRemote\VirtualDisplay`
)

var errForeignVDD = errors.New("another program already owns the Virtual Display Driver (MttVDD)")

var (
	setupapi                              = windows.NewLazySystemDLL("setupapi.dll")
	newdev                                = windows.NewLazySystemDLL("newdev.dll")
	cfgmgr                                = windows.NewLazySystemDLL("cfgmgr32.dll")
	procSetupDiCreateDeviceInfoList       = setupapi.NewProc("SetupDiCreateDeviceInfoList")
	procSetupDiCreateDeviceInfoW          = setupapi.NewProc("SetupDiCreateDeviceInfoW")
	procSetupDiOpenDeviceInfoW            = setupapi.NewProc("SetupDiOpenDeviceInfoW")
	procSetupDiSetDeviceRegistryPropertyW = setupapi.NewProc("SetupDiSetDeviceRegistryPropertyW")
	procSetupDiCallClassInstaller         = setupapi.NewProc("SetupDiCallClassInstaller")
	procSetupDiSetClassInstallParamsW     = setupapi.NewProc("SetupDiSetClassInstallParamsW")
	procSetupDiDestroyDeviceInfoList      = setupapi.NewProc("SetupDiDestroyDeviceInfoList")
	procSetupDiGetClassDevsW              = setupapi.NewProc("SetupDiGetClassDevsW")
	procSetupDiEnumDeviceInfo             = setupapi.NewProc("SetupDiEnumDeviceInfo")
	procSetupDiGetDeviceRegistryPropertyW = setupapi.NewProc("SetupDiGetDeviceRegistryPropertyW")
	procSetupDiGetDeviceInstanceIdW       = setupapi.NewProc("SetupDiGetDeviceInstanceIdW")
	procUpdateDriverForPlugAndPlayDevices = newdev.NewProc("UpdateDriverForPlugAndPlayDevicesW")
	procCMLocateDevNodeW                  = cfgmgr.NewProc("CM_Locate_DevNodeW")
	procCMGetDevNodeStatus                = cfgmgr.NewProc("CM_Get_DevNode_Status")
	procCMDisableDevNode                  = cfgmgr.NewProc("CM_Disable_DevNode")
)

// {4d36e968-e325-11ce-bfc1-08002be10318}
var guidDisplayClass = windows.GUID{Data1: 0x4d36e968, Data2: 0xe325, Data3: 0x11ce, Data4: [8]byte{0xbf, 0xc1, 0x08, 0x00, 0x2b, 0xe1, 0x03, 0x18}}

const (
	difRegisterDevice = 0x19
	difRemove         = 0x05
	difPropertyChange = 0x12
	dicsEnable        = 1
	dicsDisable       = 2
	dicsFlagGlobal    = 1
	spdrpHardwareID   = 1
	digcfPresent      = 2
	dnHasProblem      = 0x400
	cmProbDisabled    = 0x16
	invalidHandle     = ^uintptr(0)
)

type spDevinfoData struct {
	Size      uint32
	ClassGUID windows.GUID
	DevInst   uint32
	Reserved  uintptr
}

type spPropChangeParams struct {
	HeaderSize      uint32
	InstallFunction uint32
	StateChange     uint32
	Scope           uint32
	HwProfile       uint32
}

func wide(s string) *uint16 { p, _ := windows.UTF16PtrFromString(s); return p }

// multiSz encodes one string as a REG_MULTI_SZ.
func multiSz(s string) []byte {
	u := windows.StringToUTF16(s) // with its NUL
	u = append(u, 0)
	return unsafe.Slice((*byte)(unsafe.Pointer(&u[0])), len(u)*2)
}

// VirtualDisplayInstalled: OpenRemote's device exists.
func VirtualDisplayInstalled() bool {
	if k, err := registry.OpenKey(registry.LOCAL_MACHINE, vddRecordKey, registry.QUERY_VALUE); err == nil {
		defer k.Close()
		if v, _, err := k.GetStringValue("Instance"); err == nil && strings.EqualFold(v, vddInstance) {
			_, ok := devnode()
			return ok
		}
	}
	return false
}

func devnode() (uint32, bool) {
	var node uint32
	r, _, _ := procCMLocateDevNodeW.Call(uintptr(unsafe.Pointer(&node)), uintptr(unsafe.Pointer(wide(vddInstance))), 0)
	return node, r == 0
}

// VirtualDisplayEnabled: the device runs (a screen is there).
func VirtualDisplayEnabled() bool {
	node, ok := devnode()
	if !ok {
		return false
	}
	var status, problem uint32
	r, _, _ := procCMGetDevNodeStatus.Call(uintptr(unsafe.Pointer(&status)), uintptr(unsafe.Pointer(&problem)), uintptr(node), 0)
	return r == 0 && !(status&dnHasProblem != 0 && problem == cmProbDisabled)
}

func openDevice() (uintptr, *spDevinfoData, error) {
	set, _, err := procSetupDiCreateDeviceInfoList.Call(uintptr(unsafe.Pointer(&guidDisplayClass)), 0)
	if set == invalidHandle {
		return 0, nil, err
	}
	data := &spDevinfoData{Size: uint32(unsafe.Sizeof(spDevinfoData{}))}
	if r, _, err := procSetupDiOpenDeviceInfoW.Call(set, uintptr(unsafe.Pointer(wide(vddInstance))), 0, 0, uintptr(unsafe.Pointer(data))); r == 0 {
		procSetupDiDestroyDeviceInfoList.Call(set)
		return 0, nil, fmt.Errorf("open the virtual display device: %w", err)
	}
	return set, data, nil
}

// SetVirtualDisplay enables or disables the device (as SYSTEM or an
// administrator). [width]×[height] goes first in the settings it reads on
// enabling (its preferred mode).
func SetVirtualDisplay(on bool, width, height int) error {
	return setVirtualDisplay(on, width, height, 1, nil)
}

func setVirtualDisplay(on bool, width, height, count int, extraModes [][2]int) error {
	if !on {
		// SetupAPI can report a successful property change that only takes
		// effect after reboot (e.g. a DWM veto). Ask PnP directly and verify.
		const cmDisableNoUI, cmDisablePersist = 0x04, 0x08
		if !VirtualDisplayEnabled() {
			return nil
		}
		if node, ok := devnode(); ok {
			if cr, _, _ := procCMDisableDevNode.Call(uintptr(node), cmDisableNoUI|cmDisablePersist); cr == 0 && !VirtualDisplayEnabled() {
				return nil
			}
		}
		// Keep the class installer as a fallback on older systems.
	}
	if on {
		if err := writeVDDSettings(width, height, count, extraModes); err != nil {
			return err
		}
	}
	set, data, err := openDevice()
	if err != nil {
		return err
	}
	defer procSetupDiDestroyDeviceInfoList.Call(set)
	params := spPropChangeParams{HeaderSize: 8, InstallFunction: difPropertyChange, StateChange: dicsDisable, Scope: dicsFlagGlobal}
	if on {
		params.StateChange = dicsEnable
	}
	if r, _, err := procSetupDiSetClassInstallParamsW.Call(set, uintptr(unsafe.Pointer(data)), uintptr(unsafe.Pointer(&params)), unsafe.Sizeof(params)); r == 0 {
		return fmt.Errorf("class install params: %w", err)
	}
	if r, _, err := procSetupDiCallClassInstaller.Call(difPropertyChange, set, uintptr(unsafe.Pointer(data))); r == 0 {
		return fmt.Errorf("change the virtual display: %w", err)
	}
	if !on && VirtualDisplayEnabled() {
		return errors.New("the virtual display is still enabled after disable")
	}
	return nil
}

func vddSettingsDir() string {
	dir := os.Getenv("ProgramData")
	if dir == "" {
		dir = `C:\ProgramData`
	}
	return filepath.Join(dir, "OpenRemote", "VirtualDisplay")
}

func writeVDDSettings(width, height, count int, extraModes [][2]int) error {
	dir := vddSettingsDir()
	if _, err := os.Stat(dir); err != nil {
		if err := os.MkdirAll(filepath.Dir(dir), 0o755); err != nil {
			return err
		}
		// SYSTEM and administrators may change it; everyone else (the driver
		// runs as LOCAL SERVICE) only reads.
		sd, err := windows.SecurityDescriptorFromString("D:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;OICI;FR;;;WD)")
		if err != nil {
			return err
		}
		sa := &windows.SecurityAttributes{Length: uint32(unsafe.Sizeof(windows.SecurityAttributes{})), SecurityDescriptor: sd}
		if err := windows.CreateDirectory(wide(dir), sa); err != nil && !errors.Is(err, windows.ERROR_ALREADY_EXISTS) {
			return fmt.Errorf("create %s: %w", dir, err)
		}
	}
	return os.WriteFile(filepath.Join(dir, "vdd_settings.xml"), []byte(vddSettingsXML(width, height, count, extraModes)), 0o644)
}

// foreignVDD: another program's MttVDD device is present.
func foreignVDD() bool {
	set, _, _ := procSetupDiGetClassDevsW.Call(uintptr(unsafe.Pointer(&guidDisplayClass)), 0, 0, digcfPresent)
	if set == invalidHandle {
		return false
	}
	defer procSetupDiDestroyDeviceInfoList.Call(set)
	for i := uintptr(0); ; i++ {
		data := spDevinfoData{Size: uint32(unsafe.Sizeof(spDevinfoData{}))}
		if r, _, _ := procSetupDiEnumDeviceInfo.Call(set, i, uintptr(unsafe.Pointer(&data))); r == 0 {
			return false
		}
		buffer := make([]uint16, 512)
		var needed uint32
		if r, _, _ := procSetupDiGetDeviceRegistryPropertyW.Call(set, uintptr(unsafe.Pointer(&data)), spdrpHardwareID, 0,
			uintptr(unsafe.Pointer(&buffer[0])), uintptr(len(buffer)*2), uintptr(unsafe.Pointer(&needed))); r == 0 {
			continue
		}
		if !strings.EqualFold(windows.UTF16ToString(buffer), vddHardwareID) {
			continue
		}
		id := make([]uint16, 512)
		procSetupDiGetDeviceInstanceIdW.Call(set, uintptr(unsafe.Pointer(&data)), uintptr(unsafe.Pointer(&id[0])), uintptr(len(id)), 0)
		if !strings.EqualFold(windows.UTF16ToString(id), vddInstance) {
			return true
		}
	}
}

// installVDD creates the device and installs the driver from inf
// (administrator). The device ends up disabled.
func installVDD(inf string) error {
	if _, err := os.Stat(inf); err != nil {
		return fmt.Errorf("%s is missing: %w", inf, err)
	}
	if foreignVDD() {
		return errForeignVDD
	}
	if err := writeVDDSettings(1920, 1080, 1, nil); err != nil {
		return err
	}
	k, _, err := registry.CreateKey(registry.LOCAL_MACHINE, vddDriverKey, registry.SET_VALUE)
	if err != nil {
		return fmt.Errorf("需要管理员权限：%w", err)
	}
	k.SetStringValue("VDDPATH", vddSettingsDir())
	k.Close()

	created := false
	if _, ok := devnode(); !ok {
		set, _, err := procSetupDiCreateDeviceInfoList.Call(uintptr(unsafe.Pointer(&guidDisplayClass)), 0)
		if set == invalidHandle {
			return err
		}
		defer procSetupDiDestroyDeviceInfoList.Call(set)
		data := spDevinfoData{Size: uint32(unsafe.Sizeof(spDevinfoData{}))}
		if r, _, err := procSetupDiCreateDeviceInfoW.Call(set, uintptr(unsafe.Pointer(wide(vddInstance))), uintptr(unsafe.Pointer(&guidDisplayClass)), 0, 0, 0, uintptr(unsafe.Pointer(&data))); r == 0 {
			return fmt.Errorf("create the device: %w", err)
		}
		ids := multiSz(vddHardwareID)
		if r, _, err := procSetupDiSetDeviceRegistryPropertyW.Call(set, uintptr(unsafe.Pointer(&data)), spdrpHardwareID, uintptr(unsafe.Pointer(&ids[0])), uintptr(len(ids))); r == 0 {
			return fmt.Errorf("hardware id: %w", err)
		}
		if r, _, err := procSetupDiCallClassInstaller.Call(difRegisterDevice, set, uintptr(unsafe.Pointer(&data))); r == 0 {
			return fmt.Errorf("register the device: %w", err)
		}
		created = true
	}
	var reboot int32
	if r, _, err := procUpdateDriverForPlugAndPlayDevices.Call(0, uintptr(unsafe.Pointer(wide(vddHardwareID))), uintptr(unsafe.Pointer(wide(inf))), 0, uintptr(unsafe.Pointer(&reboot))); r == 0 {
		if created {
			removeVDDDevice()
		}
		return fmt.Errorf("install the driver (declined?): %w", err)
	}
	rk, _, err := registry.CreateKey(registry.LOCAL_MACHINE, vddRecordKey, registry.SET_VALUE)
	if err == nil {
		err = rk.SetStringValue("Instance", vddInstance)
		rk.Close()
	}
	if err != nil {
		err = fmt.Errorf("record virtual display instance: %w", err)
	}
	// Still turn the new display off if recording its instance failed.
	return errors.Join(err, SetVirtualDisplay(false, 0, 0))
}

func removeVDDDevice() error {
	set, data, err := openDevice()
	if err != nil {
		return err
	}
	defer procSetupDiDestroyDeviceInfoList.Call(set)
	if r, _, err := procSetupDiCallClassInstaller.Call(difRemove, set, uintptr(unsafe.Pointer(data))); r == 0 {
		return fmt.Errorf("remove the device: %w", err)
	}
	return nil
}

// uninstallVDD removes OpenRemote's device (the driver package stays in the
// driver store, as Windows keeps it for other devices).
func uninstallVDD() error {
	if !VirtualDisplayInstalled() {
		return nil
	}
	err := removeVDDDevice()
	registry.DeleteKey(registry.LOCAL_MACHINE, vddRecordKey)
	return err
}
