package server

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"strings"

	"pcagent/internal/mcpprobe"
	"pcagent/internal/proto"
)

// A single fixed catalog maps MCP tools to the existing operation handlers.
// There is no arbitrary path/method tool, internal HTTP request to REST, fake
// signature, alternate job runner or public management endpoint.
type operation struct{
	tool mcpprobe.Tool
	method,path string
	handler func(*Server,http.ResponseWriter,*http.Request)
}
func schemaString(description string)map[string]any{return map[string]any{"type":"string","description":description}}
func tool(name,description,scope string,properties map[string]any,required []string,readOnly,destructive,idempotent,openWorld bool)mcpprobe.Tool{
	if properties==nil{properties=map[string]any{}}
	schema:=map[string]any{"type":"object","properties":properties,"additionalProperties":false}
	if len(required)>0{schema["required"]=required}
	return mcpprobe.Tool{Name:name,Description:description,RequiredScope:scope,InputSchema:schema,Annotations:map[string]bool{"readOnlyHint":readOnly,"destructiveHint":destructive,"idempotentHint":idempotent,"openWorldHint":openWorld}}
}
const readScope="mcp:read"
const writeScope="mcp:write"

func operations() []operation{
	path:=map[string]any{"path":schemaString("Path on the PC. Existing protected-directory rules apply.")}
	jobID:=map[string]any{"type":"string","description":"Existing job ID (8–64 letters, digits, underscores or hyphens).","minLength":8,"maxLength":64,"pattern":"^[A-Za-z0-9_-]+$"}
	return []operation{
		{tool("pc_status","Read the pcagent server status.",readScope,nil,nil,true,false,true,false),"POST","/v1/status",(*Server).handleStatus},
		{tool("pc_ls","List the contents of a directory on the PC.",readScope,path,[]string{"path"},true,false,true,true),"POST","/v1/files/list",(*Server).handleFilesList},
		{tool("pc_read","Read a text file on the PC.",readScope,path,[]string{"path"},true,false,true,true),"POST","/v1/files/read",(*Server).handleFilesRead},
		{tool("pc_write","Write text to a file on the PC; replaces existing content.",writeScope,map[string]any{"path":path["path"],"content":schemaString("Complete text to write (empty string is allowed)."),"mkdir":map[string]any{"type":"boolean","description":"Create parent directories when needed."}},[]string{"path","content"},false,true,true,true),"POST","/v1/files/write",(*Server).handleFilesWrite},
		{tool("pc_delete","Remove a file or empty directory on the PC. This can permanently delete data.",writeScope,path,[]string{"path"},false,true,true,true),"POST","/v1/files/delete",(*Server).handleFilesDelete},
		{tool("pc_exec","Submit an asynchronous command on the PC as the server account. Can change files, processes and external systems. Supply a unique stable job_id; retry the identical arguments with the same ID, then poll pc_job. Do not wait for execution in this call.",readScope+" "+writeScope,map[string]any{"job_id":jobID,"command":map[string]any{"type":"array","items":map[string]any{"type":"string"},"minItems":1,"description":"Executable followed by separate arguments, as in pcctl."},"cwd":schemaString("Working directory; omit for the server default."),"timeout":map[string]any{"type":"integer","description":"Execution timeout in seconds; 0 or omission uses the existing server default."}},[]string{"job_id","command"},false,true,true,true),"POST","/v1/exec",(*Server).handleExec},
		{tool("pc_jobs","List the existing shared job store (REST and MCP).",readScope,nil,nil,true,false,true,false),"GET","/v1/jobs",(*Server).handleJobsList},
		{tool("pc_job","Read status and output for an existing job ID.",readScope,map[string]any{"job_id":jobID},[]string{"job_id"},true,false,true,false),"GET","/v1/jobs/",(*Server).handleJobsSub},
		{tool("pc_cancel","Request cancellation of an existing pending or running job, using the existing process-tree cancellation.",writeScope,map[string]any{"job_id":jobID},[]string{"job_id"},false,true,true,false),"POST","/v1/jobs/",(*Server).handleJobsSub},
	}
}
func devinFileTool(name string)bool{
	switch name{case "pc_ls","pc_read","pc_write":return true}
	return false
}
func operationTools(filesOnly bool)[]mcpprobe.Tool{
	out:=[]mcpprobe.Tool{}
	for _,op:=range operations(){if !filesOnly || devinFileTool(op.tool.Name){out=append(out,op.tool)}}
	return out
}

// Check the declared input object before calling the existing handler. In
// particular, missing content must not silently turn into an empty overwrite.
func validateArgs(t mcpprobe.Tool,raw json.RawMessage)(map[string]json.RawMessage,error){
	var args map[string]json.RawMessage
	if len(raw)>MaxBodyBytes || json.Unmarshal(raw,&args)!=nil || args==nil{return nil,fmt.Errorf("invalid arguments object")}
	props:=t.InputSchema["properties"].(map[string]any)
	if required,ok:=t.InputSchema["required"].([]string);ok{for _,name:=range required{if _,ok:=args[name];!ok{return nil,fmt.Errorf("missing required argument %s",name)}}}
	for name,value:=range args{
		spec,ok:=props[name].(map[string]any)
		if !ok || string(value)=="null"{return nil,fmt.Errorf("invalid or unknown argument")}
		var target any
		switch spec["type"]{case "string":target=new(string);case "boolean":target=new(bool);case "integer":target=new(int);case "array":target=new([]json.RawMessage);default:return nil,fmt.Errorf("invalid schema")}
		if err:=json.Unmarshal(value,target);err!=nil{return nil,fmt.Errorf("invalid argument type")}
		if arr,ok:=target.(*[]json.RawMessage);ok{
			for _,v:=range *arr{var s string;if string(v)=="null" || json.Unmarshal(v,&s)!=nil{return nil,fmt.Errorf("command arguments must be strings")}}
		}
	}
	return args,nil
}

type operationResponse struct{header http.Header; status int;body bytes.Buffer}
func (w *operationResponse) Header()http.Header{return w.header}
func (w *operationResponse) WriteHeader(n int){if w.status==0{w.status=n}}
func (w *operationResponse) Write(b []byte)(int,error){if w.status==0{w.status=200};return w.body.Write(b)}

func (s *Server) invokeMCP(source *http.Request,call mcpprobe.Invocation)mcpprobe.Result{
	// The transport constructs Invocation only after a valid, locally
	// approved grant and matching scope have passed the OAuth transaction.
	s.lifecycleMu.Lock();stopping:=s.stopping;s.lifecycleMu.Unlock()
	if stopping{return mcpprobe.Result{Text:"server_stopping",IsError:true}}
	if s.cfg.MCPDevinFiles && !devinFileTool(call.Name){return mcpprobe.Result{Text:"unknown_tool",IsError:true}}
	for _,op:=range operations(){
		if op.tool.Name!=call.Name{continue}
		ca:=clientAddrFor(source);ca.GrantID=call.GrantID;ca.ClientID=call.ClientID
		entry:=auditEntry{Method:"MCP",Path:op.tool.Name,GrantID:call.GrantID,ClientID:call.ClientID,ClientIP:ca.ClientIP,RemoteAddr:ca.RemoteAddr,Host:ca.Host}
		args,err:=validateArgs(op.tool,call.Arguments)
		if err!=nil{entry.Result="reject:invalid_arguments";s.audit(entry);return mcpprobe.Result{Text:err.Error(),IsError:true}}
		if v,ok:=args["job_id"];ok{
			_ = json.Unmarshal(v,&entry.JobID)
			if !validJobID(entry.JobID){entry.JobID="";entry.Result="reject:bad_job_id";s.audit(entry);return mcpprobe.Result{Text:"bad_job_id",IsError:true}}
		}
		path:=op.path
		if op.tool.Name=="pc_job" || op.tool.Name=="pc_cancel"{
			path+=entry.JobID
			if op.tool.Name=="pc_cancel"{path+="/cancel"}
		}
		// Reuse the exact decoded request types, validation and operation code
		// of REST. No call enters wrap() and no authorization header is copied.
		ctx:=context.WithValue(source.Context(),ctxKeyRemoteAddr,ca)
		req,err:=http.NewRequestWithContext(ctx,op.method,path,bytes.NewReader(call.Arguments))
		if err!=nil{return mcpprobe.Result{Text:"invalid_request",IsError:true}}
		req.Header.Set("Content-Type","application/json")
		entry.Result="accepted";s.audit(entry)
		w:=&operationResponse{header:make(http.Header)}
		op.handler(s,w,req)
		entry.Result="ok"
		if w.status<200 || w.status>=300{
			var e proto.ErrorResponse
			if json.Unmarshal(w.body.Bytes(),&e)==nil && e.Code!=""{entry.Result="error:"+e.Code}else{entry.Result="error"}
		}
		s.audit(entry)
		// Keep the existing REST response shape, including job status,
		// conflict errors and capped stdout/stderr, as JSON text in MCP.
		return mcpprobe.Result{Text:strings.TrimSpace(w.body.String()),IsError:w.status<200 || w.status>=300}
	}
	return mcpprobe.Result{Text:"unknown_tool",IsError:true}
}
