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
	c,known:=p.clients[g.Client]
	if !ok || !valid || !known || !p.clientEnabled(c) || g.Revoked || g.Resource!=p.resource{p.event("mcp","invalid_auth","","","");p.unauthorized(w);return}
	// A pre-integration grant must never gain operation access through an
	// upgrade. Probe-only grants retain their original read-only behavior.
	operations:=g.Operations && len(p.tools)>0 && (!c.isDevinProbe() || (p.devinFilesOnly && c.DevinFiles))
	if !scopeSubset(t.Scope,g.Scope) || (!operations && !scopeSubset(scope,t.Scope)){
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
		name,instructions:="pcagent-mcp-probe","Read-only connection test with synthetic data. No access to files, PC state, or commands."
		if operations{
			if c.DevinFiles{name="pcagent-files";instructions="Authorized file listing, reading and writing. Respect user consent and client tool policies. No deletion, commands or jobs."}else{name="pcagent";instructions="Authorized remote PC operations. Commands run as the server account. Mutating tools may change the host; respect user consent and client tool policies. Exec submits an asynchronous job; use the same job_id for retries and poll its status."}
		}
		rpcResult(w,q.ID,map[string]any{"protocolVersion":version,"capabilities":map[string]any{"tools":map[string]any{}},"serverInfo":map[string]string{"name":name,"version":"0.1.0"},"instructions":instructions})
	case "ping":rpcResult(w,q.ID,map[string]any{})
	case "tools/list":
		p.event("mcp_tools_list","ok",g.Client,"",t.Grant)
		tools:=[]Tool{}
		if scopeSubset(scope,t.Scope){tools=append(tools,probeTool())}
		if operations{for _,tool:=range p.tools{if scopeSubset(tool.RequiredScope,t.Scope){tools=append(tools,tool)}}}
		rpcResult(w,q.ID,map[string]any{"tools":tools})
	case "tools/call":
		var v struct{Name string `json:"name"`;Arguments json.RawMessage `json:"arguments"`}
		if json.Unmarshal(q.Params,&v)!=nil{
			p.event("mcp_tools_call","rejected",g.Client,"",t.Grant);rpcError(w,q.ID,-32602,"Invalid tool or arguments");return
		}
		if len(v.Arguments)==0{v.Arguments=json.RawMessage("{}")}
		var args map[string]json.RawMessage
		if len(v.Arguments)>MaxOperationArguments || json.Unmarshal(v.Arguments,&args)!=nil || args==nil{
			p.event("mcp_tools_call","rejected",g.Client,"",t.Grant);rpcError(w,q.ID,-32602,"Invalid tool or arguments");return
		}
		if v.Name=="check_connection" && len(args)==0 && scopeSubset(scope,t.Scope){
			p.event("mcp_tools_call","ok",g.Client,"",t.Grant)
			toolResult(w,q.ID,"pcagent MCP probe: connection OK (synthetic read-only result)",false)
			return
		}
		if operations{
			for _,tool:=range p.tools{
				if tool.Name!=v.Name{continue}
				if !scopeSubset(tool.RequiredScope,t.Scope){
					p.event("mcp_tools_call","insufficient_scope",g.Client,"",t.Grant)
					rpcError(w,q.ID,-32602,"Insufficient scope");return
				}
				slot,ok:=r.Context().Value(deferredKey{}).(**deferredCall)
				if !ok || slot==nil{rpcError(w,q.ID,-32603,"Operation transport unavailable");return}
				// Only trusted, in-process code sees the authenticated principal.
				// Dispatch occurs after the OAuth transaction has committed.
				*slot=&deferredCall{id:q.ID,call:Invocation{Name:tool.Name,Arguments:v.Arguments,GrantID:t.Grant,ClientID:g.Client}}
				p.event("mcp_tools_call","accepted",g.Client,"",t.Grant);return
			}
		}
		p.event("mcp_tools_call","rejected",g.Client,"",t.Grant);rpcError(w,q.ID,-32602,"Invalid tool or arguments")
	default:rpcError(w,q.ID,-32601,"Method not found")
	}
}
