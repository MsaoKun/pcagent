package server

import (
	"bytes"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"pcagent/internal/auth"
	"pcagent/internal/mcpprobe"
	"pcagent/internal/proto"
)

func TestMCPDisabledByDefault(t *testing.T){
	dir:=t.TempDir()
	s,err:=New(Config{DataDir:dir});if err!=nil{t.Fatal(err)}
	defer s.BeginShutdown()
	for _,p:=range []string{"/mcp","/.well-known/oauth-authorization-server","/oauth/register","/oauth/token","/oauth/revoke","/oauth/wait/test"}{
		w:=httptest.NewRecorder();s.Handler().ServeHTTP(w,httptest.NewRequest("GET",p,nil));if w.Code!=404{t.Fatalf("disabled route %s: %d",p,w.Code)}
	}
	if _,err=os.Stat(filepath.Join(dir,"oauth.json"));!os.IsNotExist(err){t.Fatal("disabled MCP created store")}
}
func TestMCPOptInRoutesAndAuthIsolation(t *testing.T){
	dir:=filepath.Join(t.TempDir(),"private")
	if err:=os.Mkdir(dir,0700);err!=nil{t.Fatal(err)}
	s,err:=New(Config{DataDir:dir,MCPPublicURL:"https://example.invalid"});if err!=nil{t.Fatal(err)}
	defer s.BeginShutdown()
	handler:=s.Handler()
	w:=httptest.NewRecorder();handler.ServeHTTP(w,httptest.NewRequest("GET","https://example.invalid/.well-known/oauth-authorization-server",nil));if w.Code!=200{t.Fatal("discovery not mounted")}
	for _,p:=range []string{"/mcp","/v1/status","/v1/exec"}{
		r:=httptest.NewRequest("POST","https://example.invalid"+p,strings.NewReader("{}"));r.Header.Set("Authorization","Bearer not-a-valid-token");r.Header.Set("Content-Type","application/json")
		w=httptest.NewRecorder();handler.ServeHTTP(w,r);if w.Code!=401{t.Fatalf("unauthenticated %s: %d",p,w.Code)}
	}
	for _,p:=range []string{"/admin/mcp","/oauth/approve","/oauth/admin"}{w=httptest.NewRecorder();handler.ServeHTTP(w,httptest.NewRequest("POST","https://example.invalid"+p,nil));if w.Code!=404{t.Fatal("public admin route")}}
	s.BeginShutdown()
	w=httptest.NewRecorder();handler.ServeHTTP(w,httptest.NewRequest("POST","https://example.invalid/mcp",nil));if w.Code!=503{t.Fatal("MCP accepted request during shutdown")}
}


const testMCPOrigin = "https://example.invalid"
const testMCPRedirect = "https://oauth-redirect.googleusercontent.com/r/test"

type mcpHarness struct {
	t *testing.T
	dir string
	handler http.Handler
}

func (h mcpHarness) request(method,path,body,kind,token string,status int)*httptest.ResponseRecorder{
	h.t.Helper()
	r:=httptest.NewRequest(method,path,strings.NewReader(body));r.Host="example.invalid"
	if kind!=""{r.Header.Set("Content-Type",kind)}
	if token!=""{r.Header.Set("Authorization","Bearer "+token)}
	r.Header.Set("Origin","https://gemini.google.com")
	r.RemoteAddr="127.0.0.1:1234"
	r.Header.Set("X-Forwarded-For","192.0.2.10")
	w:=httptest.NewRecorder();h.handler.ServeHTTP(w,r)
	if w.Code!=status{h.t.Fatalf("%s %s: HTTP %d want %d",method,strings.Split(path,"?")[0],w.Code,status)}
	return w
}
func (h mcpHarness) admin(args ...string)string{
	h.t.Helper()
	v,e:=mcpprobe.AdminPersistent(testMCPOrigin,h.dir,args)
	if e!=nil{h.t.Fatal(e)};return v
}
func jsonBytes(t *testing.T,v any)[]byte{
	t.Helper();b,e:=json.Marshal(v);if e!=nil{t.Fatal(e)};return b
}
func decodeObject(t *testing.T,b []byte)map[string]any{
	t.Helper();var v map[string]any;if e:=json.Unmarshal(b,&v);e!=nil || v==nil{t.Fatal("invalid JSON object")};return v
}
func (h mcpHarness) enroll(sc,capability string)(at,cid,gid string){
	h.t.Helper()
	at,cid,gid,_=h.enrollRedirect(testMCPRedirect,sc,capability)
	return
}
func (h mcpHarness) enrollRedirect(redirect,sc,capability string)(at,cid,gid string,refresh url.Values){
	h.t.Helper()
	h.admin("open")
	c:=decodeObject(h.t,h.request("POST","/oauth/register",string(jsonBytes(h.t,map[string]any{"redirect_uris":[]string{redirect},"token_endpoint_auth_method":"client_secret_post"})),"application/json","",201).Body.Bytes())
	return h.approveClient(redirect,sc,capability,c["client_id"].(string),c["client_secret"].(string))
}
func (h mcpHarness) approveClient(redirect,sc,capability,cid,secret string)(at,clientID,gid string,refresh url.Values){
	h.t.Helper()
	clientID=cid
	verifier:=strings.Repeat("a",43);hash:=sha256.Sum256([]byte(verifier))
	q:=url.Values{"client_id":{cid},"redirect_uri":{redirect},"response_type":{"code"},"scope":{sc},"state":{"test-state"},"resource":{testMCPOrigin+"/mcp"},"code_challenge":{base64.RawURLEncoding.EncodeToString(hash[:])},"code_challenge_method":{"S256"}}
	w:=h.request("GET","/oauth/authorize?"+q.Encode(),"","","",303);loc:=w.Header().Get("Location")
	page:=h.request("GET",loc,"","","",200)
	if !strings.Contains(page.Body.String(),capability){h.t.Fatal("browser did not disclose approval capability")}
	var rows []map[string]string
	if e:=json.Unmarshal([]byte(h.admin("list")),&rows);e!=nil{h.t.Fatal(e)}
	var rid string
	for _,row:=range rows{if row["client_id"]==cid && row["request_id"]!=""{
		rid=row["request_id"];if row["scope"]!=sc || row["redirect_uri"]!=redirect || !strings.Contains(row["capability"],capability){h.t.Fatal("local approval did not disclose scope/capability")}
	}}
	if rid==""{h.t.Fatal("missing pending approval")}
	h.admin("approve",rid);h.admin("close")
	cb:=h.request("GET",loc,"","","",302)
	u,e:=url.Parse(cb.Header().Get("Location"));if e!=nil{h.t.Fatal(e)}
	code,state:=u.Query().Get("code"),u.Query().Get("state")
	u.RawQuery=""
	if u.String()!=redirect || code=="" || state!="test-state"{h.t.Fatal("unexpected callback target or state")}
	v:=url.Values{"grant_type":{"authorization_code"},"client_id":{cid},"client_secret":{secret},"redirect_uri":{redirect},"code":{code},"code_verifier":{verifier},"resource":{testMCPOrigin+"/mcp"}}
	tokens:=decodeObject(h.t,h.request("POST","/oauth/token",v.Encode(),"application/x-www-form-urlencoded","",200).Body.Bytes())
	if tokens["scope"]!=sc{h.t.Fatal("unexpected issued scope")}
	at=tokens["access_token"].(string)
	refresh=url.Values{"grant_type":{"refresh_token"},"client_id":{cid},"client_secret":{secret},"refresh_token":{tokens["refresh_token"].(string)},"resource":{testMCPOrigin+"/mcp"}}
	rows=nil;if e=json.Unmarshal([]byte(h.admin("list")),&rows);e!=nil{h.t.Fatal(e)}
	for _,row:=range rows{if row["client_id"]==cid && row["grant_id"]!=""{gid=row["grant_id"]}}
	if gid==""{h.t.Fatal("missing grant")}
	return
}
func (h mcpHarness) rpc(at,method string,params any)map[string]any{
	h.t.Helper()
	payload:=map[string]any{"jsonrpc":"2.0","id":1,"method":method,"params":params}
	return decodeObject(h.t,h.request("POST","/mcp",string(jsonBytes(h.t,payload)),"application/json",at,200).Body.Bytes())
}
func (h mcpHarness) tools(at string)map[string]map[string]any{
	h.t.Helper();r:=h.rpc(at,"tools/list",map[string]any{})
	out:=map[string]map[string]any{}
	for _,v:=range r["result"].(map[string]any)["tools"].([]any){t:=v.(map[string]any);out[t["name"].(string)]=t}
	return out
}
func (h mcpHarness) call(at,name string,args any,wantError bool)string{
	h.t.Helper();r:=h.rpc(at,"tools/call",map[string]any{"name":name,"arguments":args})
	if e,ok:=r["error"];ok{if !wantError{h.t.Fatalf("%s: unexpected RPC error %v",name,e)};return fmt.Sprint(e)}
	result:=r["result"].(map[string]any)
	if result["isError"]!=wantError{h.t.Fatalf("%s: wrong error flag",name)}
	return result["content"].([]any)[0].(map[string]any)["text"].(string)
}
func (h mcpHarness) poll(at,id,want string)proto.Job{
	h.t.Helper()
	deadline:=time.Now().Add(12*time.Second)
	for time.Now().Before(deadline){
		var j proto.JobResponse
		if e:=json.Unmarshal([]byte(h.call(at,"pc_job",map[string]any{"job_id":id},false)),&j);e!=nil{h.t.Fatal(e)}
		if j.Job.Status==want{return j.Job}
		if j.Job.Status!=proto.JobStatusRunning && j.Job.Status!=proto.JobStatusPending{h.t.Fatalf("job %s reached %s, want %s",id,j.Job.Status,want)}
		time.Sleep(40*time.Millisecond)
	}
	h.t.Fatalf("job %s did not reach %s",id,want);return proto.Job{}
}

// Harmless subprocess for cross-platform async/dedup tests; no shell,
// network, production credentials or user files are involved.
func TestMCPExecHelper(t *testing.T){
	if len(os.Args)<2 || os.Args[len(os.Args)-2]!="pcagent-mcp-helper"{return}
	f,e:=os.OpenFile(os.Args[len(os.Args)-1],os.O_CREATE|os.O_APPEND|os.O_WRONLY,0600)
	if e!=nil{t.Fatal(e)}
	if _,e=f.WriteString("one\n");e!=nil{_ = f.Close();t.Fatal(e)}
	if e=f.Close();e!=nil{t.Fatal(e)}
	fmt.Println("mcp-job-ok")
}

func TestMCPOperationIntegration(t *testing.T){
	root:=t.TempDir();install:=filepath.Join(root,"install");data:=filepath.Join(install,"data")
	if e:=os.MkdirAll(data,0700);e!=nil{t.Fatal(e)}
	// An old synthetic-only grant must not silently gain real PC access.
	old,err:=mcpprobe.NewPersistent(testMCPOrigin,data);if err!=nil{t.Fatal(err)}
	oldHarness:=mcpHarness{t,data,old}
	oldAT,_,_:=oldHarness.enroll("mcp:read mcp:write","synthetic connection test only")
	old.Close()
	s,err:=New(Config{DataDir:data,InstallDir:install,MCPPublicURL:testMCPOrigin,MaxConcurrent:2});if err!=nil{t.Fatal(err)}
	defer shutdownForTest(t,s)
	h:=mcpHarness{t,data,s.Handler()}
	empty:=map[string]any{}
	if len(h.tools(oldAT))!=1{t.Fatal("probe grant escalated on upgrade")}
	h.call(oldAT,"check_connection",empty,false)
	h.call(oldAT,"pc_status",empty,true)
	full,cid,gid:=h.enroll("mcp:read mcp:write","pcagent remote operations")
	read,_,_:=h.enroll("mcp:read","pcagent remote operations")
	write,_,_:=h.enroll("mcp:write","pcagent remote operations")
	tools:=h.tools(full)
	for _,name:=range []string{"check_connection","pc_status","pc_ls","pc_read","pc_write","pc_delete","pc_exec","pc_jobs","pc_job","pc_cancel"}{if tools[name]==nil{t.Fatalf("missing tool %s",name)}}
	if len(tools)!=10{t.Fatal("unexpected tools")}
	if a:=tools["pc_exec"]["annotations"].(map[string]any);a["readOnlyHint"]!=false || a["destructiveHint"]!=true || a["openWorldHint"]!=true{t.Fatal("exec annotations hide risk")}
	if len(h.tools(read))!=6 || len(h.tools(write))!=3{t.Fatal("scope-specific catalog differs")}
	h.call(read,"pc_exec",empty,true);h.call(write,"pc_read",empty,true);h.call(write,"pc_exec",empty,true)
	h.call(full,"pc_unknown",empty,true)
	h.call(full,"pc_status",map[string]any{"path":"/v1/exec"},true)
	if !strings.Contains(h.call(full,"pc_status",empty,false),proto.ProtocolVersion){t.Fatal("status parity")}
	target:=filepath.Join(root,"workspace","message.txt")
	content:=strings.Repeat("hello\n",10000) // >32 KiB; existing body limit applies
	h.call(full,"pc_write",map[string]any{"path":target,"content":content,"mkdir":true},false)
	h.call(read,"pc_write",map[string]any{"path":target,"content":"bad"},true)
	h.call(full,"pc_write",map[string]any{"path":target},true)
	h.call(full,"pc_write",map[string]any{"path":target,"content":nil},true)
	got:=decodeObject(t,[]byte(h.call(read,"pc_read",map[string]any{"path":target},false)))
	if got["content"]!=content{t.Fatal("file content changed")}
	if !strings.Contains(h.call(full,"pc_ls",map[string]any{"path":filepath.Dir(target)},false),"message.txt"){t.Fatal("list missing file")}
	for _,name:=range []string{"pc_read","pc_ls","pc_delete"}{
		if !strings.Contains(h.call(full,name,map[string]any{"path":install},true),"path_forbidden"){t.Fatal("protected path guard missing")}
	}
	if !strings.Contains(h.call(full,"pc_write",map[string]any{"path":filepath.Join(install,"x"),"content":"bad"},true),"path_forbidden"){t.Fatal("protected write accepted")}
	h.call(write,"pc_delete",map[string]any{"path":target},false)
	if _,e:=os.Stat(target);!os.IsNotExist(e){t.Fatal("delete failed")}

	// A real legacy signed request shares the same store/runner, but not
	// the MCP bearer authentication or grant.
	priv,pub,e:=auth.NewKeyPair();if e!=nil{t.Fatal(e)}
	legacyToken,e:=auth.NewToken();if e!=nil{t.Fatal(e)}
	legacyID:=auth.CredentialID(pub)
	cred:=proto.Credential{CredentialID:legacyID,PublicKey:auth.PublicKeyString(pub),TokenHash:auth.HashToken(legacyToken),CreatedAt:time.Now().Format(time.RFC3339),ExpiresAt:time.Now().Add(time.Hour).Format(time.RFC3339),Enabled:true}
	if e=s.Store().PutCredential(cred);e!=nil{t.Fatal(e)}
	rest:=func(method,path string,body any,token string,status int)[]byte{
		t.Helper()
		req:=(&signedReq{method:method,url:"http://example.invalid"+path,body:jsonBytes(t,body),token:token,keyPEM:auth.FormatPrivateKey(priv),keyID:legacyID,serverID:s.serverID}).build()
		w:=httptest.NewRecorder();h.handler.ServeHTTP(w,req)
		if w.Code!=status{t.Fatalf("REST %s: got %d want %d",path,w.Code,status)};return w.Body.Bytes()
	}
	rest("POST","/v1/status",empty,legacyToken,200)
	rest("POST","/v1/status",empty,full,401)
	h.request("POST","/mcp",string(jsonBytes(t,map[string]any{"jsonrpc":"2.0","id":1,"method":"tools/list"})),"application/json",legacyToken,401)

	exe,e:=os.Executable();if e!=nil{t.Fatal(e)}
	marker:=filepath.Join(root,"exec-marker")
	req:=proto.ExecRequest{JobID:"mcp-dedup-job",Command:[]string{exe,"-test.run=^TestMCPExecHelper$","--","pcagent-mcp-helper",marker},Cwd:root,Timeout:15}
	h.call(full,"pc_exec",req,false)
	// Repeating across protocols and same protocol must return the same job.
	rest("POST","/v1/exec",req,legacyToken,200)
	h.call(full,"pc_exec",req,false)
	conflict:=req;conflict.Timeout=16
	if !strings.Contains(h.call(full,"pc_exec",conflict,true),"job_id_conflict"){t.Fatal("idempotency conflict not preserved")}
	job:=h.poll(full,req.JobID,proto.JobStatusSucceeded)
	if !strings.Contains(job.Stdout,"mcp-job-ok"){t.Fatal("job output missing")}
	b,e:=os.ReadFile(marker);if e!=nil || string(b)!="one\n"{t.Fatal("job executed more than once")}
	if !bytes.Contains(rest("GET","/v1/jobs/"+req.JobID,empty,legacyToken,200),[]byte("mcp-job-ok")){t.Fatal("REST cannot fetch MCP job")}
	if !strings.Contains(h.call(full,"pc_jobs",empty,false),req.JobID){t.Fatal("job list not shared")}

	// Cancel through MCP a job submitted by REST, and verify the existing
	// async timeout/cancel mechanisms through MCP polling.
	cancelID:="mcp-cancel-job"
	cancelMarker:=filepath.Join(root,"cancel-marker")
	rest("POST","/v1/exec",proto.ExecRequest{JobID:cancelID,Command:helperCommand(t,"child",cancelMarker),Cwd:root,Timeout:30},legacyToken,202)
	awaitMarker(t,cancelMarker)
	h.call(read,"pc_cancel",map[string]any{"job_id":cancelID},true)
	h.call(full,"pc_cancel",map[string]any{"job_id":cancelID},false)
	h.poll(full,cancelID,proto.JobStatusCancelled)
	timeoutID:="mcp-timeout-job"
	start:=time.Now()
	h.call(full,"pc_exec",proto.ExecRequest{JobID:timeoutID,Command:helperCommand(t,"child",filepath.Join(root,"timeout-marker")),Cwd:root,Timeout:1},false)
	if time.Since(start)>10*time.Second{t.Fatal("exec call waited for the job")}
	h.poll(full,timeoutID,proto.JobStatusTimeout)

	// Subsequent calls after grant revocation fail; other credentials remain.
	h.admin("revoke",gid)
	h.request("POST","/mcp",string(jsonBytes(t,map[string]any{"jsonrpc":"2.0","id":1,"method":"tools/list"})),"application/json",full,401)
	h.call(read,"pc_status",empty,false)
	rest("POST","/v1/status",empty,legacyToken,200)
	shutdownForTest(t,s)
	log,e:=os.ReadFile(filepath.Join(data,"audit.jsonl"));if e!=nil{t.Fatal(e)}
	foundCall,foundJob:=false,false
	for _,line:=range bytes.Split(log,[]byte{'\n'}){
		if len(line)==0{continue};row:=decodeObject(t,line)
		if row["grant_id"]==gid && row["client_id"]==cid && row["path"]=="pc_exec" && row["job_id"]==req.JobID{
			if row["method"]=="MCP" && row["result"]=="ok"{foundCall=true}
			if row["method"]=="EXEC" && row["result"]==proto.JobStatusSucceeded && row["client_ip"]=="192.0.2.10"{foundJob=true}
		}
	}
	if !foundCall || !foundJob{t.Fatal("missing correlated MCP operation or async completion audit")}
	if bytes.Contains(log,[]byte(full)) || bytes.Contains(log,[]byte(legacyToken)) || bytes.Contains(log,[]byte("pcagent-mcp-helper")) || bytes.Contains(log,[]byte(content)){t.Fatal("secret or MCP operation arguments written into audit")}
}
