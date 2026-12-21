//go:build windows

package main

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"syscall"
	"unsafe"
)

var advDevin = syscall.NewLazyDLL("advapi32.dll")
var getNamedDevinSecurity = advDevin.NewProc("GetNamedSecurityInfoW")
var getDevinACE = advDevin.NewProc("GetAce")
var freeDevinSecurity = syscall.NewLazyDLL("kernel32.dll").NewProc("LocalFree")

type devinACL struct {
	Revision, Reserved     byte
	Size, Count, Reserved2 uint16
}
type devinACE struct {
	Type, Flags byte
	Size        uint16
	Mask        uint32
}

func checkDevinFilesLaunch(installDir, dataDir string, protectedDirs []string) error {
	exe, err := os.Executable()
	if err != nil {
		return err
	}
	if !devinExecutableName(filepath.Base(exe)) {
		return errors.New("the dedicated Windows executable must be named pcagent-devin-files.exe; do not reuse the production process name")
	}
	t, err := syscall.OpenCurrentProcessToken()
	if err != nil {
		return err
	}
	defer t.Close()
	const tokenElevation = 20
	var elevated, n uint32
	if err = syscall.GetTokenInformation(t, tokenElevation, (*byte)(unsafe.Pointer(&elevated)), 4, &n); err != nil {
		return fmt.Errorf("cannot verify Windows process elevation: %w", err)
	}
	if elevated != 0 {
		return errors.New("run the Devin file listener as a normal, non-elevated Windows user")
	}
	u, err := t.GetTokenUser()
	if err != nil {
		return err
	}
	sid, err := u.User.Sid.String()
	if err != nil {
		return err
	}
	trusted := func(s string) bool {
		return s == sid || s == "S-1-5-18" || s == "S-1-5-32-544"
	}
	if err = checkDevinDACL("executable", exe, false, trusted); err != nil {
		return err
	}
	if err = checkDevinDACL("dedicated installation", installDir, false, trusted); err != nil {
		return err
	}
	if err = checkDevinDACL("dedicated credential data", dataDir, true, trusted); err != nil {
		return err
	}
	existing := filepath.Join(dataDir, "oauth.json")
	if info, e := os.Lstat(existing); e == nil {
		if !info.Mode().IsRegular() {
			return errors.New("OAuth state file is not a regular file")
		}
		if err = checkDevinDACL("dedicated OAuth state file", existing, true, trusted); err != nil {
			return err
		}
	} else if !os.IsNotExist(e) {
		return fmt.Errorf("cannot verify dedicated OAuth state: %w", e)
	}
	for _, dir := range protectedDirs {
		if err = checkDevinDACL("protected directory", dir, false, trusted); err != nil {
			return err
		}
	}
	return nil
}

func checkDevinDACL(label, path string, private bool, trusted func(string) bool) error {
	// GetNamedSecurityInfo allocates one descriptor, including the owner
	// SID and DACL. Do not read file contents or alter the ACL.
	const fileObject = 1
	const ownerAndDACL = 5
	name, err := syscall.UTF16PtrFromString(path)
	if err != nil {
		return err
	}
	var owner *syscall.SID
	var dacl *devinACL
	var descriptor unsafe.Pointer
	code, _, _ := getNamedDevinSecurity.Call(uintptr(unsafe.Pointer(name)), fileObject, ownerAndDACL, uintptr(unsafe.Pointer(&owner)), 0, uintptr(unsafe.Pointer(&dacl)), 0, uintptr(unsafe.Pointer(&descriptor)))
	if descriptor != nil {
		defer freeDevinSecurity.Call(uintptr(descriptor))
	}
	if code != 0 {
		return fmt.Errorf("cannot verify %s ACL: %w", label, syscall.Errno(code))
	}
	if owner == nil || dacl == nil {
		return fmt.Errorf("%s lacks a verified owner or ACL", label)
	}
	own, err := owner.String()
	if err != nil || !trusted(own) {
		return fmt.Errorf("%s owner is not trusted", label)
	}
	// FILE_WRITE_DATA, FILE_APPEND_DATA, FILE_WRITE_EA,
	// FILE_DELETE_CHILD, FILE_WRITE_ATTRIBUTES, DELETE, WRITE_DAC,
	// WRITE_OWNER, GENERIC_WRITE, and GENERIC_ALL.
	const modifiable uint32 = 0x500d0156
	for i := uint16(0); i < dacl.Count; i++ {
		var raw unsafe.Pointer
		ok, _, e := getDevinACE.Call(uintptr(unsafe.Pointer(dacl)), uintptr(i), uintptr(unsafe.Pointer(&raw)))
		if ok == 0 || raw == nil {
			return fmt.Errorf("cannot verify %s ACL: %w", label, e)
		}
		ace := (*devinACE)(raw)
		switch ace.Type {
		case 1: // ACCESS_DENIED_ACE
			continue
		case 0: // ACCESS_ALLOWED_ACE
		default:
			return fmt.Errorf("%s has an unsupported ACL entry", label)
		}
		if ace.Size < 16 {
			return fmt.Errorf("%s has a malformed ACL entry", label)
		}
		grantee, err := (*syscall.SID)(unsafe.Add(raw, 8)).String()
		if err != nil {
			return fmt.Errorf("cannot verify %s ACL identity", label)
		}
		if trusted(grantee) || grantee == "S-1-3-4" || (grantee == "S-1-3-0" && ace.Flags&8 != 0) {
			continue
		}
		if (private && ace.Mask != 0) || ace.Mask&modifiable != 0 {
			return fmt.Errorf("%s grants unauthorized access; verify and restrict its Windows ACL before launch", label)
		}
	}
	return nil
}
