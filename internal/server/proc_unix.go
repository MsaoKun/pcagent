//go:build !windows

package server

import (
	"os/exec"
	"syscall"
)

// configureProc puts the child in its own process group so that killing the
// group (cancel/timeout) takes down the whole tree, not just the direct child.
func configureProc(cmd *exec.Cmd) {
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
}

// killTree terminates the child's process group. Used as a safety net after
// context cancellation.
func killTree(cmd *exec.Cmd) {
	if cmd.Process == nil {
		return
	}
	syscall.Kill(-cmd.Process.Pid, syscall.SIGKILL)
}

// attachToJob is a no-op on Unix: process-group setup in configureProc plus
// killTree provides the same tree-kill guarantee that Windows gets from Job
// Objects.
func attachToJob(cmd *exec.Cmd) error { return nil }

// detachJob releases per-command state; nothing to do on Unix.
func detachJob(cmd *exec.Cmd) {}
