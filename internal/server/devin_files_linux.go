//go:build linux

package server

import (
	"fmt"
	"os"
	"strings"
	"syscall"
)

const devinNonblock = syscall.O_NONBLOCK

func devinFileKey(f *os.File) (string, uint64, error) {
	var st syscall.Stat_t
	if err := syscall.Fstat(int(f.Fd()), &st); err != nil {
		return "", 0, err
	}
	path, err := os.Readlink(fmt.Sprintf("/proc/self/fd/%d", f.Fd()))
	if err != nil || !strings.HasPrefix(path, "/") || strings.HasSuffix(path, " (deleted)") {
		return "", 0, errDevinPath
	}
	return path, uint64(st.Nlink), nil
}
