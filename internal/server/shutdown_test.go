package server

import (
	"context"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"testing"
	"time"

	"pcagent/internal/proto"
)

// Invoke the test binary itself so these regression tests do not depend on a
// POSIX shell, PowerShell, or an external executable.
func TestLifecycleHelper(t *testing.T) {
	args := os.Args
	if len(args) < 3 || args[len(args)-3] != "pcagent-lifecycle-helper" {
		return
	}
	mode, marker := args[len(args)-2], args[len(args)-1]
	switch mode {
	case "parent":
		exe, err := os.Executable()
		if err != nil {
			t.Fatal(err)
		}
		child := exec.Command(exe, "-test.run=^TestLifecycleHelper$", "--", "pcagent-lifecycle-helper", "child", marker)
		if err := child.Run(); err != nil {
			t.Fatal(err)
		}
	case "child":
		if err := os.WriteFile(marker, []byte(fmt.Sprint(os.Getpid())), 0600); err != nil {
			t.Fatal(err)
		}
		time.Sleep(30 * time.Second)
	}
}

func helperCommand(t *testing.T, mode, marker string) []string {
	t.Helper()
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	return []string{exe, "-test.run=^TestLifecycleHelper$", "--", "pcagent-lifecycle-helper", mode, marker}
}

func awaitMarker(t *testing.T, marker string) string {
	t.Helper()
	deadline := time.Now().Add(10 * time.Second)
	for time.Now().Before(deadline) {
		if b, err := os.ReadFile(marker); err == nil && len(b) > 0 {
			return string(b)
		}
		time.Sleep(25 * time.Millisecond)
	}
	t.Fatal("helper did not start")
	return ""
}

func shutdownForTest(t *testing.T, s *Server) {
	t.Helper()
	s.BeginShutdown()
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	if err := s.WaitJobs(ctx); err != nil {
		t.Fatal(err)
	}
}

func TestShutdownCancelsQueuedJobs(t *testing.T) {
	e := newTestEnv(t)
	t.Cleanup(func() { shutdownForTest(t, e.srv) })
	dir := t.TempDir()
	ids := []string{"shutdown-job-1", "shutdown-job-2", "shutdown-job-3"}
	markers := []string{filepath.Join(dir, "a"), filepath.Join(dir, "b"), filepath.Join(dir, "queued")}
	for i, id := range ids {
		code, _ := e.call(t, "POST", "/v1/exec", proto.ExecRequest{
			JobID: id, Command: helperCommand(t, "child", markers[i]),
		}, nil)
		if code != 202 {
			t.Fatalf("submit: got %d", code)
		}
		if i < 2 {
			awaitMarker(t, markers[i])
		}
	}
	shutdownForTest(t, e.srv)
	for _, id := range ids {
		j, err := e.srv.Store().GetJob(id)
		if err != nil || j.Status != proto.JobStatusCancelled {
			t.Fatalf("job %s not cancelled: %v", id, err)
		}
	}
	if _, err := os.Stat(markers[2]); !os.IsNotExist(err) {
		t.Fatal("queued job executed during shutdown")
	}
	code, _ := e.call(t, "POST", "/v1/exec", proto.ExecRequest{
		JobID: "shutdown-rejected", Command: helperCommand(t, "child", markers[2]),
	}, nil)
	if code != 503 {
		t.Fatalf("new request after shutdown: got %d", code)
	}
}
