//go:build windows

package server

import (
	"errors"
	"os"
	"syscall"
	"unsafe"
)

const devinNonblock = 0

var getDevinFinalPath = syscall.NewLazyDLL("kernel32.dll").NewProc("GetFinalPathNameByHandleW")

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
	buf := make([]uint16, 32768)
	n, _, e := getDevinFinalPath.Call(uintptr(h), uintptr(unsafe.Pointer(&buf[0])), uintptr(len(buf)), volumeNameNT)
	if n == 0 {
		return "", 0, e
	}
	if n >= uintptr(len(buf)) {
		return "", 0, errors.New("volume path too long")
	}
	return syscall.UTF16ToString(buf[:n]), uint64(info.NumberOfLinks), nil
}
