//go:build windows

package server

import (
	"crypto/rand"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"syscall"
	"unsafe"
)

const devinNonblock = 0

var devinKernel = syscall.NewLazyDLL("kernel32.dll")
var getDevinFinalPath = devinKernel.NewProc("GetFinalPathNameByHandleW")
var moveDevinFile = devinKernel.NewProc("MoveFileExW")
var replaceDevinFile = devinKernel.NewProc("ReplaceFileW")

func devinFileKey(f *os.File) (string, uint64, error) {
	// The NT volume name expresses drive aliases with the same physical
	// prefix; the kernel reports the name of the opened file, not the path
	// supplied to the request. This name is only used for comparison.
	const volumeNameNT = 2
	var info syscall.ByHandleFileInformation
	h := syscall.Handle(f.Fd())
	if err := syscall.GetFileInformationByHandle(h, &info); err != nil {
		return "", 0, err
	}
	path, err := windowsPathForDevinHandle(f, volumeNameNT)
	return path, uint64(info.NumberOfLinks), err
}
func windowsPathForDevinHandle(f *os.File, flags uintptr) (string, error) {
	buf := make([]uint16, 32768)
	n, _, e := getDevinFinalPath.Call(f.Fd(), uintptr(unsafe.Pointer(&buf[0])), uintptr(len(buf)), flags)
	if n == 0 {
		return "", e
	}
	if n >= uintptr(len(buf)) {
		return "", errors.New("volume path too long")
	}
	return syscall.UTF16ToString(buf[:n]), nil
}

func devinStageFile(_ *os.File, _ os.FileInfo) error {
	// Existing ACLs are merged by ReplaceFileW; there is no permissive
	// retry if Windows cannot preserve them.
	return nil
}

func devinCommitFile(r *os.Root, parent *os.File, stage, dest string, exists bool) error {
	real, err := windowsPathForDevinHandle(parent, 0)
	if err != nil {
		return err
	}
	old, err := syscall.UTF16PtrFromString(filepath.Join(real, dest))
	if err != nil {
		return err
	}
	replacement, err := syscall.UTF16PtrFromString(filepath.Join(real, stage))
	if err != nil {
		return err
	}
	const moveWriteThrough = 8 // deliberately not MOVEFILE_REPLACE_EXISTING
	if !exists {
		ok, _, e := moveDevinFile.Call(uintptr(unsafe.Pointer(replacement)), uintptr(unsafe.Pointer(old)), moveWriteThrough)
		if ok == 0 {
			return e
		}
		return nil
	}
	backupName := ".pcagent-file-recovery-" + rand.Text()
	backup, err := syscall.UTF16PtrFromString(filepath.Join(real, backupName))
	if err != nil {
		return err
	}
	// Supply a same-directory backup. Do not ignore inaccessible or
	// unmergeable ACLs. When Windows reports a partial replacement, keep
	// the backup if it cannot safely be restored without overwriting.
	ok, _, e := replaceDevinFile.Call(uintptr(unsafe.Pointer(old)), uintptr(unsafe.Pointer(replacement)), uintptr(unsafe.Pointer(backup)), 0, 0, 0)
	if ok == 0 {
		if _, be := r.Stat(backupName); be == nil {
			if _, oe := r.Stat(dest); errors.Is(oe, os.ErrNotExist) {
				restored, _, _ := moveDevinFile.Call(uintptr(unsafe.Pointer(backup)), uintptr(unsafe.Pointer(old)), moveWriteThrough)
				if restored != 0 {
					return fmt.Errorf("replacement failed; original restored: %w", e)
				}
			}
			return fmt.Errorf("replacement failed; recovery file %s retained: %w", backupName, e)
		}
		return e
	}
	if err = r.Remove(backupName); err != nil && !errors.Is(err, os.ErrNotExist) {
		return fmt.Errorf("replacement committed; recovery file %s could not be removed: %w", backupName, err)
	}
	return nil
}
