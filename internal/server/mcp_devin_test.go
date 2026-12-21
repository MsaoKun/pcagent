package server

import (
	"net/http"
	"os"
	"path/filepath"
	"testing"
)

// This callback is a public URL displayed by Devin Cloud's custom MCP form.
// All requests below go to httptest handlers and never navigate to Devin.
const testDevinCallback = "https://api.devin.ai/mcp/oauth/callback"

func TestMCPDevinProbeIsolation(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "private")
	if err := os.Mkdir(dir, 0700); err != nil {
		t.Fatal(err)
	}
	if _, err := New(Config{DataDir: dir, MCPDevinProbe: true}); err == nil {
		t.Fatal("Devin opt-in without an MCP origin was accepted")
	}
	start := func(enable bool) (*Server, mcpHarness) {
		t.Helper()
		s, err := New(Config{DataDir: dir, MCPPublicURL: testMCPOrigin, MCPDevinProbe: enable})
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(s.BeginShutdown)
		server := s.Handler()
		// Exercise the server-to-server transport with no Origin header. OAuth's
		// authorization page is a top-level navigation, not cross-origin fetch.
		backend := http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
			req.Header.Del("Origin")
			server.ServeHTTP(w, req)
		})
		return s, mcpHarness{t, dir, backend}
	}
	register := func(h mcpHarness, redirects []string, requested string, want int, expectedError string) {
		t.Helper()
		data := map[string]any{"redirect_uris": redirects, "scope": requested, "client_name": "unverified label"}
		w := h.request("POST", "/oauth/register", string(jsonBytes(t, data)), "application/json", "", want)
		if expectedError != "" && decodeObject(t, w.Body.Bytes())["error"] != expectedError {
			t.Fatalf("wrong enrollment failure for %s", expectedError)
		}
	}
	listWithoutValidAuth := func(h mcpHarness, at string) {
		t.Helper()
		h.request("POST", "/mcp", `{"jsonrpc":"2.0","id":1,"method":"tools/list"}`, "application/json", at, 401)
	}
	googleUnchanged := func(h mcpHarness, at string) {
		t.Helper()
		tools := h.tools(at)
		if _, ok := tools["pc_exec"]; !ok {
			t.Fatal("existing Google grant lost its authorized catalog")
		}
		if _, ok := tools["check_connection"]; !ok {
			t.Fatal("existing Google grant lost its probe")
		}
	}
	probeOnly := func(h mcpHarness, at string) {
		t.Helper()
		info := h.rpc(at, "initialize", map[string]any{"protocolVersion": "2025-11-25", "capabilities": map[string]any{}, "clientInfo": map[string]any{"name": "test-client", "version": "1"}})
		if _, ok := info["result"]; !ok {
			t.Fatal("initialize did not succeed")
		}
		tools := h.tools(at)
		if _, ok := tools["check_connection"]; !ok || len(tools) != 1 {
			t.Fatal("the Devin grant must expose only the synthetic connection check")
		}
		h.call(at, "check_connection", map[string]any{}, false)
		// A read-only scope for a regular operations grant can read files.
		// A Devin probe grant must not dispatch even read operation handlers.
		h.call(at, "pc_status", map[string]any{}, true)
		h.call(at, "pc_read", map[string]any{}, true)
	}
	disabled, h := start(false)
	h.admin("open")
	register(h, []string{testDevinCallback}, "mcp:read", 400, "invalid_redirect_uri")
	google, _, _ := h.enroll("mcp:read mcp:write", "pcagent remote operations")
	googleUnchanged(h, google)
	disabled.BeginShutdown()

	enabled, h := start(true)
	resource := decodeObject(t, h.request("GET", "/.well-known/oauth-protected-resource/mcp", "", "", "", 200).Body.Bytes())
	if resource["resource"] != testMCPOrigin+"/mcp" {
		t.Fatal("incorrect protected resource")
	}
	discovery := decodeObject(t, h.request("GET", "/.well-known/oauth-authorization-server", "", "", "", 200).Body.Bytes())
	if discovery["issuer"] != testMCPOrigin || discovery["registration_endpoint"] != testMCPOrigin+"/oauth/register" {
		t.Fatal("incorrect discovery for dynamic client registration")
	}
	googleUnchanged(h, google)
	register(h, []string{testDevinCallback}, "mcp:read", 429, "registration_closed")
	h.admin("open")
	for _, redirects := range [][]string{
		{testDevinCallback + "/"},
		{testDevinCallback + "?flow=test"},
		{testDevinCallback, testMCPRedirect},
		{testMCPRedirect, testDevinCallback},
	} {
		register(h, redirects, "mcp:read", 400, "invalid_redirect_uri")
	}
	register(h, []string{testDevinCallback}, "mcp:read mcp:write", 400, "invalid_client_metadata")
	devin, _, devinGrant, refresh := h.enrollRedirect(testDevinCallback, "mcp:read", "synthetic connection test only; no PC access")
	probeOnly(h, devin)
	// Google remains authorized across both modes and Devin's enrollment.
	googleUnchanged(h, google)
	enabled.BeginShutdown()

	disabledAgain, h := start(false)
	listWithoutValidAuth(h, devin)
	h.request("POST", "/oauth/token", refresh.Encode(), "application/x-www-form-urlencoded", "", 401)
	googleUnchanged(h, google)
	// The owner can still manage a muted Devin grant; no migration or
	// workaround in the existing Google credential store is necessary.
	h.admin("revoke", devinGrant)
	disabledAgain.BeginShutdown()

	_, h = start(true)
	listWithoutValidAuth(h, devin)
	h.request("POST", "/oauth/token", refresh.Encode(), "application/x-www-form-urlencoded", "", 400)
	googleUnchanged(h, google)
}

func TestMCPDevinProbeRefreshPreservesBoundary(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "private")
	if err := os.Mkdir(dir, 0700); err != nil {
		t.Fatal(err)
	}
	cfg := Config{DataDir: dir, MCPPublicURL: testMCPOrigin, MCPDevinProbe: true}
	s, err := New(cfg)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(s.BeginShutdown)
	h := mcpHarness{t, dir, s.Handler()}
	_, _, _, refresh := h.enrollRedirect(testDevinCallback, "mcp:read", "synthetic connection test only; no PC access")
	s.BeginShutdown()

	restarted, err := New(cfg)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(restarted.BeginShutdown)
	h.handler = restarted.Handler()
	refresh.Set("scope", "mcp:read mcp:write")
	w := h.request("POST", "/oauth/token", refresh.Encode(), "application/x-www-form-urlencoded", "", 400)
	if decodeObject(t, w.Body.Bytes())["error"] != "invalid_scope" {
		t.Fatal("refresh did not reject expansion")
	}
	refresh.Del("scope")
	refresh.Set("resource", "https://other.invalid/mcp")
	w = h.request("POST", "/oauth/token", refresh.Encode(), "application/x-www-form-urlencoded", "", 400)
	if decodeObject(t, w.Body.Bytes())["error"] != "invalid_target" {
		t.Fatal("refresh did not reject a different resource")
	}
	refresh.Del("resource")
	// The existing single-resource refresh contract also applies to Devin.
	issued := decodeObject(t, h.request("POST", "/oauth/token", refresh.Encode(), "application/x-www-form-urlencoded", "", 200).Body.Bytes())
	at, ok := issued["access_token"].(string)
	if !ok || issued["scope"] != "mcp:read" {
		t.Fatal("refresh returned an invalid probe token")
	}
	if tools := h.tools(at); len(tools) != 1 || tools["check_connection"] == nil {
		t.Fatal("refresh gained operations")
	}
}
