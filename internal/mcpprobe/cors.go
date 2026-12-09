package mcpprobe

import (
	"net/http"
	"strings"
)

const geminiOrigin = "https://gemini.google.com"

// CORS policy is intentionally explicit. Public OAuth endpoints accept
// protocol requests independent of Origin, but browser response access is
// granted only to the observed Gemini web origin and our own HTTPS origin.
// MCP retains the 2025-11-25 transport Origin validation requirement.
// No cookies, wildcard origin, reflected arbitrary headers or HTTP admin.
func corsRoute(path string) (name, methods, headers string) {
	switch path {
	case "/.well-known/oauth-protected-resource", "/.well-known/oauth-protected-resource/mcp":
		return "resource_metadata", "GET", "Accept"
	case "/.well-known/oauth-authorization-server":
		return "authorization_metadata", "GET", "Accept"
	case "/oauth/register":
		return "register", "POST", "Accept, Content-Type"
	case "/oauth/authorize":
		return "authorize", "GET", "Accept"
	case "/oauth/token":
		return "token", "POST", "Accept, Content-Type, Authorization"
	case "/oauth/revoke":
		return "revoke", "POST", "Accept, Content-Type, Authorization"
	case "/mcp":
		return "mcp", "GET, POST", "Accept, Content-Type, Authorization, MCP-Protocol-Version, MCP-Session-Id, Last-Event-ID"
	default:
		return "", "", ""
	}
}

func headerInList(value, list string) bool {
	for _, item := range strings.Split(list, ",") {
		if strings.EqualFold(strings.TrimSpace(item), value) {
			return true
		}
	}
	return false
}

func (p *Probe) browserRequest(w http.ResponseWriter, r *http.Request) bool {
	name, methods, headers := corsRoute(r.URL.Path)
	if name == "" {
		// Waiting page is normal top-level navigation, not a cross-origin API.
		// Unknown routes (including admin) do not gain CORS or OPTIONS support.
		return true
	}
	w.Header().Add("Vary", "Origin")
	origins := r.Header.Values("Origin")
	allowed := len(origins) == 1 && (origins[0] == geminiOrigin || origins[0] == p.base)
	if allowed {
		w.Header().Set("Access-Control-Allow-Origin", origins[0])
		w.Header().Set("Access-Control-Expose-Headers", "WWW-Authenticate, MCP-Protocol-Version, MCP-Session-Id, Allow")
	}
	if r.Method == http.MethodOptions {
		w.Header().Add("Vary", "Access-Control-Request-Method")
		w.Header().Add("Vary", "Access-Control-Request-Headers")
		// Preflight carries no bearer/client credentials and changes no state.
		// Never pass it to DCR, consent, or token handlers.
		if !allowed {
			p.event("cors_preflight_"+name, "origin_rejected", "", "", "")
			fail(w, http.StatusForbidden, "invalid_origin")
			return false
		}
		m := r.Header.Values("Access-Control-Request-Method")
		if len(m) != 1 || (m[0] != http.MethodGet && m[0] != http.MethodPost) || !headerInList(m[0], methods) {
			p.event("cors_preflight_"+name, "method_rejected", "", "", "")
			fail(w, http.StatusBadRequest, "invalid_preflight_method")
			return false
		}
		for _, line := range r.Header.Values("Access-Control-Request-Headers") {
			for _, item := range strings.Split(line, ",") {
				if !headerInList(strings.TrimSpace(item), headers) {
					p.event("cors_preflight_"+name, "header_rejected", "", "", "")
					fail(w, http.StatusBadRequest, "invalid_preflight_header")
					return false
				}
			}
		}
		w.Header().Set("Access-Control-Allow-Methods", methods)
		w.Header().Set("Access-Control-Allow-Headers", headers)
		p.event("cors_preflight_"+name, "ok", "", "", "")
		w.WriteHeader(http.StatusNoContent)
		return false
	}
	if name == "mcp" && len(origins) > 0 && !allowed {
		p.event("cors_mcp", "origin_rejected", "", "", "")
		fail(w, http.StatusForbidden, "invalid_origin")
		return false
	}
	return true
}
