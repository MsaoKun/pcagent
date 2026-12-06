//go:build windows

package server

import (
	"path/filepath"
	"strconv"
	"syscall"
	"testing"

	"pcagent/internal/proto"
)

func TestWindowsJobTree(t *testing.T) {
	e := newTestEnv(t)
	t.Cleanup(func() { shutdownForTest(t, e.srv) })
	marker := filepath.Join(t.TempDir(), "grandchild")
	code, _ := e.call(t, "POST", "/v1/exec", proto.ExecRequest{
		JobID: "windows-tree-test", Command: helperCommand(t, "parent", marker),
	}, nil)
	if code != 202 {
		t.Fatalf("submit: got %d", code)
	}
	pid, err := strconv.Atoi(awaitMarker(t, marker))
	if err != nil {
		t.Fatal(err)
	}
	// Hold a real process handle across shutdown to avoid PID reuse ambiguity.
	h, err := syscall.OpenProcess(0x00100000, false, uint32(pid))
	if err != nil {
		t.Fatal(err)
	}
	defer syscall.CloseHandle(h)
	shutdownForTest(t, e.srv)
	status, err := syscall.WaitForSingleObject(h, 5000)
	if err != nil || status != 0 {
		t.Fatalf("grandchild still running: wait=%d err=%v", status, err)
	}
}
