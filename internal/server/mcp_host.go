package server

import (
	"net/http"
	"net/url"
	"strings"
)

// The local Funnel proxy must preserve the public HTTP authority. Do not
// trust X-Forwarded-Host, Origin or other caller-controlled substitutes.
// HTTPS default port 443 may be explicit or omitted; nondefault ports must
// match exactly. DNS names are case-insensitive; trailing dots are not aliases.
func sameHTTPSAuthority(actual,expected string)bool{
	if actual=="" || expected==""{return false}
	if strings.EqualFold(actual,expected){return true}
	u,err:=url.Parse("https://"+expected)
	if err!=nil || u.Host!=expected{return false}
	switch u.Port(){
	case "":return strings.EqualFold(actual,expected+":443")
	case "443":return strings.EqualFold(actual,strings.TrimSuffix(expected,":443"))
	default:return false
	}
}
func (s *Server) guardMCPHost(next http.Handler) http.Handler{
	u,_:=url.Parse(s.cfg.MCPPublicURL) // already validated by NewPersistent
	return http.HandlerFunc(func(w http.ResponseWriter,r *http.Request){
		path:=r.URL.Path
		if path!="/mcp" && !strings.HasPrefix(path,"/mcp/") && path!="/oauth" && !strings.HasPrefix(path,"/oauth/") && !strings.HasPrefix(path,"/.well-known/oauth-"){
			next.ServeHTTP(w,r);return
		}
		// Do not log a browser wait ticket or arbitrary URL/query components.
		label:="oauth_request"
		method:="OAUTH"
		if path=="/mcp" || strings.HasPrefix(path,"/mcp/"){label="mcp_request";method="MCP"}
		ca:=clientAddrFor(r)
		entry:=auditEntry{Method:method,Path:label,Host:ca.Host,ClientIP:ca.ClientIP,RemoteAddr:ca.RemoteAddr}
		if u==nil || !sameHTTPSAuthority(r.Host,u.Host){
			entry.Result="reject:host_mismatch";s.audit(entry)
			w.Header().Set("Cache-Control","no-store")
			s.writeErr(w,r,http.StatusMisdirectedRequest,"public host mismatch","host_mismatch")
			return
		}
		entry.Result="received";s.audit(entry)
		next.ServeHTTP(w,r)
	})
}
