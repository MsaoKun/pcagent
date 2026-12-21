//go:build !windows && !linux

package server

import "os"

const devinNonblock = 0

func devinFileKey(f *os.File) (string, uint64, error) {
	return "", 0, errDevinPath
}
func devinStageFile(_ *os.File, _ os.FileInfo) error                    { return errDevinPath }
func devinCommitFile(_ *os.Root, _ *os.File, _, _ string, _ bool) error { return errDevinPath }
