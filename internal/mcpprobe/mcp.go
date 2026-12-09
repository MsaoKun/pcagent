package mcpprobe

import (
	"encoding/json"
	"net/http"
	"strings"
)

type rpcRequest struct {
	JSONRPC string `json:"jsonrpc"`
	ID json.RawMessage `json:"id"`
	Method string `json:"method"`
	Params json.RawMessage `json:"params"`
}
func rpcError(w http.ResponseWriter,id json.RawMessage,code int,msg string) {
	writeJSON(w,200,map[string]any{"jsonrpc":"2.0","id":id,"error":map[string]any{"code":code,"message":msg}})
}
func rpcResult(w http.ResponseWriter,id json.RawMessage,result any){
	writeJSON(w,200,map[string]any{"jsonrpc":"2.0","id":id,"result":result})
}
func supported(v string) bool {return v=="2025-03-26" || v=="2025-06-18" || v==protocol}
func (p *Probe) mcp(w http.ResponseWriter,r *http.Request) {
	// No credentials from the production pcctl store are accepted here.
	a:=strings.Fields(r.Header.Get("Authorization"))
	if len(r.Header.Values("Authorization"))!=1 || len(a)!=2 || !strings.EqualFold(a[0],"Bearer"){p.event("mcp","missing_auth","","","");p.unauthorized(w);return}
	t,ok:=p.access[hash(a[1])];g,valid:=p.grants[t.Grant]
	if !ok || !valid || g.Revoked || g.Resource!=p.resource{p.event("mcp","invalid_auth","","","");p.unauthorized(w);return}
	// The only tool is read-only. A write-only token does not authorize it;
	// even dual-scope tokens cannot access any PC operation.
	if !scopeSubset(scope,t.Scope) || !scopeSubset(t.Scope,g.Scope){
		p.event("mcp","insufficient_scope",g.Client,"",t.Grant)
		w.Header().Set("WWW-Authenticate",`Bearer error="insufficient_scope", scope="mcp:read"`)
		fail(w,403,"insufficient_scope");return
	}
	if r.URL.RawQuery!=""{fail(w,400,"invalid_request");return}
	if r.Method!="POST"{method(w,"POST");return}
	if v:=r.Header.Get("MCP-Protocol-Version");v!="" && !supported(v){fail(w,400,"unsupported_protocol_version");return}
	var q rpcRequest
	if !decode(r,&q){p.event("mcp","invalid_json",g.Client,"",t.Grant);fail(w,400,"invalid_request");return}
	if q.JSONRPC!="2.0" || q.Method==""{rpcError(w,q.ID,-32600,"Invalid Request");return}
	if len(q.ID)>0 && q.ID[0]!='"' && q.ID[0]!='-' && (q.ID[0]<'0'||q.ID[0]>'9'){rpcError(w,nil,-32600,"Invalid ID");return}
	if len(q.ID)==0 {
		if q.Method=="notifications/initialized"{p.event("mcp_initialized","ok",g.Client,"",t.Grant)}
		w.WriteHeader(202);return
	}
	switch q.Method {
	case "initialize":
		var v struct{Version string `json:"protocolVersion"`}
		if json.Unmarshal(q.Params,&v)!=nil || v.Version==""{rpcError(w,q.ID,-32602,"Invalid params");return}
		version:=v.Version;if !supported(version){version=protocol}
		p.event("mcp_initialize","ok",g.Client,"",t.Grant)
		rpcResult(w,q.ID,map[string]any{"protocolVersion":version,"capabilities":map[string]any{"tools":map[string]any{}},"serverInfo":map[string]string{"name":"pcagent-mcp-probe","version":"0.1.0"},"instructions":"Read-only connection test with synthetic data. No access to files, PC state, or commands."})
	case "ping":rpcResult(w,q.ID,map[string]any{})
	case "tools/list":
		p.event("mcp_tools_list","ok",g.Client,"",t.Grant)
		rpcResult(w,q.ID,map[string]any{"tools":[]any{map[string]any{
			"name":"check_connection","description":"Verify the authorized test connection. Returns a fixed synthetic result without accessing the PC.",
			"inputSchema":map[string]any{"type":"object","properties":map[string]any{},"additionalProperties":false},
			"annotations":map[string]any{"readOnlyHint":true,"destructiveHint":false,"idempotentHint":true,"openWorldHint":false},
		}}})
	case "tools/call":
		var v struct{Name string `json:"name"`;Arguments map[string]json.RawMessage `json:"arguments"`}
		if json.Unmarshal(q.Params,&v)!=nil || v.Name!="check_connection" || len(v.Arguments)!=0{p.event("mcp_tools_call","rejected",g.Client,"",t.Grant);rpcError(w,q.ID,-32602,"Invalid tool or arguments");return}
		p.event("mcp_tools_call","ok",g.Client,"",t.Grant)
		rpcResult(w,q.ID,map[string]any{"content":[]any{map[string]string{"type":"text","text":"pcagent MCP probe: connection OK (synthetic read-only result)"}},"isError":false})
	default:rpcError(w,q.ID,-32601,"Method not found")
	}
}
