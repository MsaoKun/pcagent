//go:build !windows && !linux

package server

import "os"

const devinNonblock = 0

func devinFileKey(f *os.File) (string, uint64, error) {
	return "", 0, errDevinPath
}
