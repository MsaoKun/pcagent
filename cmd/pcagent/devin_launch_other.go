//go:build !windows

package main

func checkDevinFilesLaunch(_, _ string, _ []string) error { return nil }
