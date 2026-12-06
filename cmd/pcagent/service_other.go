//go:build !windows

package main

import "fmt"

func runService(args []string) error {
	return fmt.Errorf("service mode is Windows only")
}
