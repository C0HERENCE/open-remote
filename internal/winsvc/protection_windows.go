// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package winsvc

import (
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"unsafe"

	"golang.org/x/sys/windows"
)

func ProgramFiles() (string, error) {
	return windows.KnownFolderPath(windows.FOLDERID_ProgramFilesX64, 0)
}

// Check each component from the trusted root down. Never follow junctions,
// accept a null DACL, or count inherit-only ACEs as grants on this object.
func Protected(path string) error {
	if !filepath.IsAbs(path) || len(filepath.VolumeName(path)) != 2 {
		return errors.New("expected a local absolute path")
	}
	parent := filepath.Dir(path)
	if parent != path {
		if err := Protected(parent); err != nil {
			return err
		}
	}
	name, err := windows.UTF16PtrFromString(path)
	if err != nil {
		return err
	}
	attrs, err := windows.GetFileAttributes(name)
	if err != nil {
		return err
	}
	if attrs&windows.FILE_ATTRIBUTE_REPARSE_POINT != 0 {
		return fmt.Errorf("reparse point: %s", path)
	}
	sd, err := windows.GetNamedSecurityInfo(path, windows.SE_FILE_OBJECT, windows.OWNER_SECURITY_INFORMATION|windows.DACL_SECURITY_INFORMATION)
	if err != nil {
		return err
	}
	owner, _, err := sd.Owner()
	if err != nil || owner == nil || !trustedOwner(owner.String()) {
		return fmt.Errorf("untrusted owner: %s", path)
	}
	acl, _, err := sd.DACL()
	if err != nil || acl == nil {
		return fmt.Errorf("missing ACL: %s", path)
	}
	for i := uint32(0); i < uint32(acl.AceCount); i++ {
		var ace *windows.ACCESS_ALLOWED_ACE
		if err := windows.GetAce(acl, i, &ace); err != nil {
			return err
		}
		if ace.Header.AceFlags&windows.INHERIT_ONLY_ACE != 0 || ace.Header.AceType == windows.ACCESS_DENIED_ACE_TYPE {
			continue
		}
		if ace.Header.AceType != windows.ACCESS_ALLOWED_ACE_TYPE || unsafeGrant((*windows.SID)(unsafe.Pointer(&ace.SidStart)).String(), uint32(ace.Mask), parent == path) {
			return fmt.Errorf("untrusted write access: %s", path)
		}
	}
	return nil
}

func ServiceRoot() (string, error) {
	pf, err := ProgramFiles()
	if err != nil {
		return "", err
	}
	return filepath.Join(pf, Name+" Service"), nil
}

// The last argument is attribution only. The service never executes it.
func ServiceOrigin(binary string) (worker, origin string, err error) {
	args, err := windows.DecomposeCommandLine(binary)
	if err != nil || (len(args) != 3 && len(args) != 4) || args[1] != "service" || args[2] != "run" {
		return "", "", errors.New("unknown service command")
	}
	if len(args) == 4 {
		root, err := ServiceRoot()
		if err != nil {
			return "", "", err
		}
		if !strings.EqualFold(filepath.Dir(filepath.Dir(args[0])), root) || !strings.EqualFold(filepath.Base(args[0]), "open-remote.exe") {
			return "", "", errors.New("unknown service location")
		}
		return args[0], args[3], nil
	}
	return args[0], args[0], nil
}

func copyPrivate(src, dst string) error {
	in, err := os.Open(src)
	if err != nil {
		return err
	}
	defer in.Close()
	if info, err := in.Stat(); err != nil || !info.Mode().IsRegular() {
		return fmt.Errorf("invalid service dependency: %s", src)
	}
	out, err := os.OpenFile(dst, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
	if err != nil {
		return err
	}
	_, err = io.Copy(out, in)
	return errors.Join(err, out.Close())
}

// A portable installation may move or be rewritten after elevation. Never
// run SYSTEM from it. Only copy the two binaries and their runtime imports.
// The VDD package is used only by the separate driver installation command.
func serviceImage(source, origin string) (string, error) {
	dir := filepath.Dir(source)
	files := []string{"open-remote.exe", desktopHelperExecutable}
	for _, group := range [][]string{
		{"ffmpeg/avutil-60.dll", "ffmpeg/avcodec-62.dll"},
		{"msvcp140.dll"}, {"msvcp140_1.dll"}, {"msvcp140_2.dll"}, {"vcruntime140.dll"}, {"vcruntime140_1.dll"},
	} {
		if _, err := os.Lstat(filepath.Join(dir, group[0])); !os.IsNotExist(err) {
			files = append(files, group...)
		}
	}
	direct := strings.EqualFold(source, origin) && Protected(filepath.Join(dir, "OpenRemote.exe")) == nil
	for _, name := range callerFiles {
		if direct && Protected(filepath.Join(dir, name)) != nil {
			direct = false
		}
	}
	for _, f := range files {
		path := filepath.Join(dir, f)
		if info, err := os.Lstat(path); err != nil || !info.Mode().IsRegular() {
			return "", fmt.Errorf("missing service file: %s", f)
		}
		if direct && Protected(path) != nil {
			direct = false
		}
	}
	if direct {
		return source, nil
	}
	root, err := ServiceRoot()
	if err != nil {
		return "", err
	}
	if err = Protected(filepath.Dir(root)); err != nil {
		return "", err
	}
	if err = os.Mkdir(root, 0755); err != nil && !os.IsExist(err) {
		return "", err
	}
	if err = Protected(root); err != nil {
		return "", err
	}
	target, err := os.MkdirTemp(root, "runtime-")
	if err != nil {
		return "", err
	}
	for _, f := range files {
		dest := filepath.Join(target, f)
		if err = os.MkdirAll(filepath.Dir(dest), 0755); err == nil {
			err = copyPrivate(filepath.Join(dir, f), dest)
		}
		if err == nil {
			err = Protected(dest)
		}
		if err != nil {
			os.RemoveAll(target)
			return "", err
		}
	}
	if err = registerCaller(target, source, origin); err != nil {
		os.RemoveAll(target)
		return "", err
	}
	return filepath.Join(target, "open-remote.exe"), nil
}

// Remove only generations created by this service. A helper still exiting
// may hold one open. Retry on the next install or uninstall.
func cleanImages(keep string) error {
	root, err := ServiceRoot()
	if err != nil {
		return err
	}
	if err = Protected(root); os.IsNotExist(err) {
		return nil
	} else if err != nil {
		return err
	}
	entries, err := os.ReadDir(root)
	if err != nil {
		return err
	}
	for _, entry := range entries {
		path := filepath.Join(root, entry.Name())
		if entry.IsDir() && strings.HasPrefix(entry.Name(), "runtime-") && !strings.EqualFold(path, filepath.Dir(keep)) {
			if e := Protected(path); e != nil {
				return e
			}
			err = errors.Join(err, os.RemoveAll(path))
		}
	}
	if keep == "" && err == nil {
		return os.Remove(root)
	}
	return err
}

func elevationType(token windows.Token) uint32 {
	var kind, size uint32
	n := uint32(unsafe.Sizeof(kind))
	if err := windows.GetTokenInformation(token, windows.TokenElevationType, (*byte)(unsafe.Pointer(&kind)), n, &size); err != nil || size != n {
		return 0
	}
	return kind
}

// NormalUser means the original desktop token, not necessarily a non-admin.
func NormalUser() bool { return originalToken(elevationType(windows.GetCurrentProcessToken())) }
