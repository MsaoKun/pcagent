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

func devinStageFile(f *os.File, old os.FileInfo) error {
	if old == nil {
		return nil
	}
	original, ok := old.Sys().(*syscall.Stat_t)
	if !ok {
		return errDevinPath
	}
	var created syscall.Stat_t
	if e := syscall.Fstat(int(f.Fd()), &created); e != nil {
		return e
	}
	if original.Uid != created.Uid || original.Gid != created.Gid {
		if e := f.Chown(int(original.Uid), int(original.Gid)); e != nil {
			return e
		}
	}
	return f.Chmod(old.Mode().Perm())
}

func devinCommitFile(_ *os.Root, parent *os.File, stage, dest string, exists bool) error {
	p := fmt.Sprintf("/proc/self/fd/%d/", parent.Fd())
	if !exists {
		return os.Link(p+stage, p+dest)
	}
	return os.Rename(p+stage, p+dest)
}
