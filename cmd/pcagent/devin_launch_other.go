//go:build !windows

package main

import "errors"

func checkDevinFilesLaunch(_, _ string, _ []string) error {
	return errors.New("the dedicated Devin file listener is currently supported only on Windows")
}
