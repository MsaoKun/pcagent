package server

import (
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"

	"pcagent/internal/mcpprobe"
)

func TestMCPDevinFilesDedicated(t *testing.T) {
	if runtime.GOOS != "linux" && runtime.GOOS != "windows" {
		t.Skip("requires handle provenance on Linux or Windows")
	}
	base := t.TempDir()
	makeDir := func(path string) string {
		t.Helper()
		dir := filepath.Join(base, path)
		if err := os.Mkdir(dir, 0700); err != nil {
			t.Fatal(err)
		}
		return dir
	}
	oldGoogle := makeDir("google-instance")
	publishedFiles := makeDir("devin-install")
	data := makeDir("devin-data")
	work := makeDir("normal-files")
	protected := filepath.Join(oldGoogle, "fixture-private.txt")
	if err := os.WriteFile(protected, []byte("protected disposable fixture"), 0600); err != nil {
		t.Fatal(err)
	}
	cfg := Config{DataDir: data, InstallDir: publishedFiles, MCPPublicURL: testMCPOrigin, MCPDevinFiles: true, MCPProtectedDirs: []string{oldGoogle}}
	newServer := func(c Config) *Server {
		t.Helper()
		s, err := New(c)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(s.BeginShutdown)
		return s
	}
	existing := newServer(Config{DataDir: oldGoogle, MCPPublicURL: testMCPOrigin})
	baseline := mcpHarness{t, oldGoogle, existing.Handler()}
	google, _, _ := baseline.enroll("mcp:read mcp:write", "pcagent remote operations")
	if _, ok := baseline.tools(google)["pc_exec"]; !ok {
		t.Fatal("Google regression fixture is missing its normal catalog")
	}
	baseline.request("POST", "/mcp", "{}", "application/json", "", 401)
	// Local provisioning cannot modify the original Google store.
	if _, err := provisionTestDev(baseline); err == nil {
		t.Fatal("a Devin file client was provisioned in the existing Google store")
	}
	shared := cfg
	shared.DataDir = oldGoogle
	if _, err := New(shared); err == nil {
		t.Fatal("the dedicated listener accepted the original store location")
	}

	s := newServer(cfg)
	h := mcpHarness{t, data, s.Handler()}
	as := decodeObject(t, h.request("GET", "/.well-known/oauth-authorization-server", "", "", "", 200).Body.Bytes())
	if as["registration_endpoint"] != nil {
		t.Fatal("dedicated listener advertised DCR")
	}
	h.admin("open")
	h.request("POST", "/oauth/register", "{}", "application/json", "", 404)
	clientID, err := provisionTestDev(h)
	if err != nil || clientID == "" {
		t.Fatalf("local provisioning failed: %v", err)
	}
	if _, err := provisionTestDev(h); err == nil {
		t.Fatal("a second client was provisioned in the dedicated store")
	}
	h.request("GET", "/oauth/authorize?client_id=cli_not_provisioned", "", "", "", 400)
	h.request("POST", "/v1/exec", "{}", "application/json", "", 404)
	h.request("POST", "/v1/files/write", "{}", "application/json", "", 404)
	h.request("POST", "/mcp", "{}", "application/json", google, 401)

	token, _, _, refresh := h.approveClient(testDevinCallback, "mcp:read mcp:write", "file operations only", clientID, "")
	admitted := h.tools(token)
	if len(admitted) != 4 {
		t.Fatalf("dedicated server returned %d tools, want four", len(admitted))
	}
	for _, name := range []string{"check_connection", "pc_ls", "pc_read", "pc_write"} {
		if admitted[name] == nil {
			t.Fatalf("missing admitted tool %s", name)
		}
	}
	h.call(token, "check_connection", map[string]any{}, false)
	ordinary := filepath.Join(work, "one", "fixture.txt")
	h.call(token, "pc_write", map[string]any{"path": ordinary, "content": "disposable", "mkdir": true}, false)
	h.call(token, "pc_write", map[string]any{"path": ordinary, "content": "shorter"}, false)
	big := filepath.Join(work, "oversize.txt")
	if err := os.WriteFile(big, make([]byte, MaxBodyBytes+1), 0600); err != nil {
		t.Fatal(err)
	}
	if got := h.call(token, "pc_read", map[string]any{"path": big}, true); !strings.Contains(got, "request budget") {
		t.Fatal("file read did not enforce the budget")
	}
	h.call(token, "pc_write", map[string]any{"path": filepath.Dir(ordinary), "content": "not allowed"}, true)
	if matches, err := filepath.Glob(filepath.Join(filepath.Dir(ordinary), ".pcagent-file-*")); err != nil || len(matches) != 0 {
		t.Fatal("staging or recovery files left behind on ordinary writes")
	}
	if got := h.call(token, "pc_read", map[string]any{"path": ordinary}, false); !strings.Contains(got, "shorter") || strings.Contains(got, "disposable") {
		t.Fatal("file read did not return the overwritten contents")
	}
	if got := h.call(token, "pc_ls", map[string]any{"path": filepath.Dir(ordinary)}, false); !strings.Contains(got, "fixture.txt") {
		t.Fatal("file list did not include the disposable fixture")
	}
	for _, name := range []string{"pc_status", "pc_exec", "pc_jobs", "pc_cancel", "pc_delete"} {
		h.call(token, name, map[string]any{"path": ordinary}, true)
	}
	h.call(token, "pc_read", map[string]any{"path": protected}, true)
	h.call(token, "pc_write", map[string]any{"path": protected, "content": "not allowed"}, true)
	h.call(token, "pc_write", map[string]any{"path": filepath.Join(oldGoogle, "new", "private.txt"), "content": "not allowed", "mkdir": true}, true)
	h.call(token, "pc_read", map[string]any{"path": filepath.Join(data, "oauth.json")}, true)
	if _, err := os.Stat(filepath.Join(oldGoogle, "new")); !os.IsNotExist(err) {
		t.Fatal("mkdir modified the existing protected installation")
	}
	// No other filesystem outside the disposable test tree is used.
	t.Run("directory_alias_preserves_protection", func(t *testing.T) {
		alias := filepath.Join(work, "protected-alias")
		if err := os.Symlink(oldGoogle, alias); err != nil {
			t.Skipf("directory links are not available in this test environment: %v", err)
		}
		h.call(token, "pc_ls", map[string]any{"path": alias}, true)
		h.call(token, "pc_read", map[string]any{"path": filepath.Join(alias, "fixture-private.txt")}, true)
		h.call(token, "pc_write", map[string]any{"path": filepath.Join(alias, "fixture-private.txt"), "content": "not allowed"}, true)
	})
	t.Run("file_link_preserves_protection", func(t *testing.T) {
		alias := filepath.Join(work, "protected-link.txt")
		if err := os.Link(protected, alias); err != nil {
			t.Skipf("file links are not available in this test environment: %v", err)
		}
		h.call(token, "pc_read", map[string]any{"path": alias}, true)
		h.call(token, "pc_write", map[string]any{"path": alias, "content": "not allowed"}, true)
	})
	t.Run("denied_overwrite_does_not_replace_file", func(t *testing.T) {
		dest := filepath.Join(work, "read-only.txt")
		if err := os.WriteFile(dest, []byte("unchanged"), 0600); err != nil {
			t.Fatal(err)
		}
		if err := os.Chmod(dest, 0400); err != nil {
			t.Fatal(err)
		}
		defer os.Chmod(dest, 0600)
		if f, e := os.OpenFile(dest, os.O_RDWR, 0); e == nil {
			f.Close()
			t.Skip("test principal can write a read-only file")
		}
		h.call(token, "pc_write", map[string]any{"path": dest, "content": "unexpected"}, true)
		got, err := os.ReadFile(dest)
		if err != nil || string(got) != "unchanged" {
			t.Fatal("existing readonly file was replaced")
		}
	})
	check, err := os.ReadFile(protected)
	if err != nil || string(check) != "protected disposable fixture" {
		t.Fatal("the other installation's protected file did not remain intact")
	}
	s.BeginShutdown()

	badMode := cfg
	badMode.MCPDevinFiles = false
	if _, err := New(badMode); err == nil {
		t.Fatal("the dedicated OAuth store was accepted in standard mode")
	}
	s = newServer(cfg)
	h.handler = s.Handler()
	after := decodeObject(t, h.request("POST", "/oauth/token", refresh.Encode(), "application/x-www-form-urlencoded", "", 200).Body.Bytes())
	if token2, ok := after["access_token"].(string); !ok || len(h.tools(token2)) != 4 {
		t.Fatal("file behavior changed during restart/refresh")
	}
	if _, ok := baseline.tools(google)["pc_exec"]; !ok {
		t.Fatal("the separate Google authorization was changed")
	}
}

func provisionTestDev(h mcpHarness) (string, error) {
	raw, err := mcpprobe.AdminPersistent(testMCPOrigin, h.dir, []string{"provision-devin-files"})
	if err != nil {
		return "", err
	}
	c := decodeObject(h.t, []byte(raw))
	id, _ := c["client_id"].(string)
	return id, nil
}
