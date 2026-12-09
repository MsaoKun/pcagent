//go:build windows

package mcpprobe

import (
	"errors"
	"syscall"
)

// An exclusive non-inheritable handle is released by Windows even when the
// existing GUI stops pcagent with taskkill /F. Never delete the lock file:
// a new process must acquire the same file, not a replacement inode.
func lockFile(path string) (func(), error) {
	name, err := syscall.UTF16PtrFromString(path)
	if err != nil { return nil, err }
	const openReparsePoint = 0x00200000
	h, err := syscall.CreateFile(name, syscall.GENERIC_READ|syscall.GENERIC_WRITE, 0, nil, syscall.OPEN_ALWAYS, syscall.FILE_ATTRIBUTE_NORMAL|openReparsePoint, 0)
	if err != nil { return nil, err }
	var info syscall.ByHandleFileInformation
	if err = syscall.GetFileInformationByHandle(h, &info); err != nil || info.FileAttributes&(syscall.FILE_ATTRIBUTE_DIRECTORY|syscall.FILE_ATTRIBUTE_REPARSE_POINT) != 0 {
		_ = syscall.CloseHandle(h)
		return nil, errors.New("unsafe OAuth lock file")
	}
	return func(){ _ = syscall.CloseHandle(h) }, nil
}
