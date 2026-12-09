package mcpprobe

import (
	"encoding/json"
	"net/http"
)

// MaxOperationArguments matches the existing REST body limit. The JSON-RPC
// envelope has its own small allowance; OAuth and the standalone probe keep
// their original 32 KiB limit.
const MaxOperationArguments = 1 << 20

type Tool struct {
	Name string `json:"name"`
	Description string `json:"description"`
	InputSchema map[string]any `json:"inputSchema"`
	Annotations map[string]bool `json:"annotations"`
	RequiredScope string `json:"-"`
}
type Invocation struct {
	Name string
	Arguments json.RawMessage
	GrantID, ClientID string
}
type Result struct { Text string; IsError bool }
type deferredKey struct{}
type deferredCall struct { id json.RawMessage;call Invocation }

func (p *Probe) bodyLimit(path string) int64 {
	if path=="/mcp" && len(p.tools)>0{return MaxOperationArguments+(32<<10)}
	return 32<<10
}
func capabilityLabel(operations bool) string {
	if operations{return "pcagent remote operations: file access and changes, command execution, shared jobs/cancellation within the approved scope; commands run as the server account"}
	return "synthetic connection test only; no PC access"
}
func probeTool() Tool {
	return Tool{Name:"check_connection",Description:"Verify the authorized test connection. Returns a fixed synthetic result without accessing the PC.",
		InputSchema:map[string]any{"type":"object","properties":map[string]any{},"additionalProperties":false},
		Annotations:map[string]bool{"readOnlyHint":true,"destructiveHint":false,"idempotentHint":true,"openWorldHint":false},RequiredScope:scope}
}
func toolResult(w http.ResponseWriter,id json.RawMessage,text string,isError bool){
	rpcResult(w,id,map[string]any{"content":[]any{map[string]string{"type":"text","text":text}},"isError":isError})
}
