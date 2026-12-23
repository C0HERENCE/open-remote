// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package rtc

import (
	"log"
	"unsafe"

	"golang.org/x/sys/windows"
)

var wlan = windows.NewLazySystemDLL("wlanapi.dll")

// BeginWirelessMedia requests per-client WLAN settings. Never write back a
// snapshot of the aggregate state: other streaming clients may still be live.
func BeginWirelessMedia() func() {
	// strategy: S1
	noop := func() {}
	open, closeHandle := wlan.NewProc("WlanOpenHandle"), wlan.NewProc("WlanCloseHandle")
	enum, free, set := wlan.NewProc("WlanEnumInterfaces"), wlan.NewProc("WlanFreeMemory"), wlan.NewProc("WlanSetInterface")
	for _, proc := range []*windows.LazyProc{open, closeHandle, enum, free, set} {
		if proc.Find() != nil {
			return noop
		}
	}
	var version uint32
	var handle windows.Handle
	if rc, _, _ := open.Call(2, 0, uintptr(unsafe.Pointer(&version)), uintptr(unsafe.Pointer(&handle))); rc != 0 {
		return noop
	}
	release := func() {
		closeHandle.Call(uintptr(handle), 0)
	}
	type info struct {
		guid        windows.GUID
		description [256]uint16
		state       uint32
	}
	var list *struct {
		count, index uint32
		first        info
	}
	if rc, _, _ := enum.Call(uintptr(handle), 0, uintptr(unsafe.Pointer(&list))); rc != 0 || list == nil {
		release()
		return noop
	}
	defer free.Call(uintptr(unsafe.Pointer(list)))
	const connected = 1
	const backgroundScan = 2
	const mediaStreaming = 3
	nics := unsafe.Slice(&list.first, list.count)
	for i := range nics {
		nic := &nics[i]
		if nic.state != connected {
			continue
		}
		request := func(op uintptr, v uint32) uintptr {
			rc, _, _ := set.Call(uintptr(handle), uintptr(unsafe.Pointer(&nic.guid)), op, 4, uintptr(unsafe.Pointer(&v)), 0)
			return rc
		}
		media, scan := request(mediaStreaming, 1), request(backgroundScan, 0)
		if media != 0 || scan != 0 {
			log.Printf("WLAN streaming status=%d background scan status=%d", media, scan)
		}
	}
	return release
}
