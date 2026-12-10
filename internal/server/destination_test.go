package server

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"pcagent/internal/proto"
)

func TestDestinationBindingAcrossSharedCredential(t *testing.T){
	a,b:=newTestEnv(t),newTestEnv(t)
	if a.srv.serverID==b.srv.serverID{t.Fatal("duplicate independent identity")}
	if err:=b.srv.Store().PutCredential(*a.cred);err!=nil{t.Fatal(err)}
	target:=filepath.Join(t.TempDir(),"should-not-exist.txt")
	body,err:=json.Marshal(proto.FilesWriteRequest{Path:target,Content:"authorized test"})
	if err!=nil{t.Fatal(err)}
	makeRequest:=func()*http.Request{
		// Preserve A's authority and signature, even though transport
		// delivery below deliberately invokes B's handler.
		return (&signedReq{method:"POST",url:"https://a.example.invalid/v1/files/write",body:body,token:a.token,keyPEM:string(a.key),keyID:a.keyID,serverID:a.srv.serverID}).build()
	}
	reject:=func(r *http.Request,code string){
		t.Helper()
		w:=httptest.NewRecorder();b.srv.Handler().ServeHTTP(w,r)
		if w.Code!=401 || !strings.Contains(w.Body.String(),code){t.Fatalf("want %s, got %d %s",code,w.Code,w.Body.String())}
		if _,err:=os.Stat(target);!os.IsNotExist(err){t.Fatal("wrong server wrote file")}
	}
	reject(makeRequest(),"server_id_mismatch")
	raw,err:=os.ReadFile(filepath.Join(b.srv.Store().Dir(),"audit.jsonl"));if err!=nil{t.Fatal(err)}
	if !strings.Contains(string(raw),`"host":"a.example.invalid"`) || !strings.Contains(string(raw),`"server_id":"`+b.srv.serverID+`"`) || !strings.Contains(string(raw),`"target_server_id":"`+a.srv.serverID+`"`){t.Fatalf("missing destination evidence: %s",raw)}
	r:=makeRequest();r.Header.Set(proto.ServerIDHeader,b.srv.serverID)
	reject(r,"bad_signature")
	r=makeRequest();r.Header.Del(proto.ServerIDHeader)
	reject(r,"invalid_server_id")
	r=makeRequest();r.Header.Add(proto.ServerIDHeader,b.srv.serverID)
	reject(r,"invalid_server_id")
	// A genuine pcagent/1 signature remains rejected even if a caller
	// supplies B's otherwise-correct ID separately.
	r=(&signedReq{method:"POST",url:"https://a.example.invalid/v1/files/write",body:body,token:a.token,keyPEM:string(a.key),keyID:a.keyID,legacy:true}).build()
	reject(r,"invalid_server_id")
	r=(&signedReq{method:"POST",url:"https://a.example.invalid/v1/files/write",body:body,token:a.token,keyPEM:string(a.key),keyID:a.keyID,legacy:true}).build()
	r.Header.Set(proto.ServerIDHeader,b.srv.serverID);reject(r,"bad_signature")
	w:=httptest.NewRecorder();a.srv.Handler().ServeHTTP(w,makeRequest())
	if w.Code!=200 || w.Header().Get(proto.ServerIDHeader)!=a.srv.serverID{t.Fatalf("correct destination rejected: %d %s",w.Code,w.Body.String())}
	got,err:=os.ReadFile(target);if err!=nil || string(got)!="authorized test"{t.Fatal("correct operation failed",err)}
}

func TestMCPDestinationHostMismatch(t *testing.T){
	dir:=filepath.Join(t.TempDir(),"private")
	if err:=os.Mkdir(dir,0700);err!=nil{t.Fatal(err)}
	s,err:=New(Config{DataDir:dir,MCPPublicURL:"https://b.example.invalid"});if err!=nil{t.Fatal(err)}
	defer s.BeginShutdown()
	h:=s.Handler()
	for _,path:=range []string{"/mcp","/oauth/register","/oauth/authorize","/oauth/token","/oauth/revoke","/oauth/wait/SECRET-TEST-TICKET","/.well-known/oauth-protected-resource","/.well-known/oauth-protected-resource/mcp","/.well-known/oauth-authorization-server"}{
		for _,method:=range []string{"POST","GET","OPTIONS"}{
			r:=httptest.NewRequest(method,"https://a.example.invalid"+path+"?state=SECRET-QUERY",nil)
			r.Header.Set("X-Forwarded-Host","b.example.invalid")
			r.Header.Set("Origin","https://gemini.google.com")
			w:=httptest.NewRecorder();h.ServeHTTP(w,r)
			if w.Code!=421 || !strings.Contains(w.Body.String(),"host_mismatch"){t.Fatalf("%s %s: %d",method,path,w.Code)}
		}
	}
	raw,err:=os.ReadFile(filepath.Join(dir,"audit.jsonl"));if err!=nil{t.Fatal(err)}
	if !strings.Contains(string(raw),`"host":"a.example.invalid"`) || !strings.Contains(string(raw),`"result":"reject:host_mismatch"`){t.Fatal("missing host mismatch audit")}
	if strings.Contains(string(raw),"SECRET-"){t.Fatal("sensitive path or query logged")}
	for _,host:=range []string{"b.example.invalid","B.EXAMPLE.INVALID:443"}{
		r:=httptest.NewRequest("GET","https://"+host+"/.well-known/oauth-authorization-server",nil)
		w:=httptest.NewRecorder();h.ServeHTTP(w,r);if w.Code!=200{t.Fatalf("correct authority %s: %d",host,w.Code)}
	}
	r:=httptest.NewRequest("POST","https://b.example.invalid/mcp",strings.NewReader("{}"))
	w:=httptest.NewRecorder();h.ServeHTTP(w,r);if w.Code!=401{t.Fatal("host match must not replace OAuth auth")}
	for _,pair:=range [][2]string{{"b.example.invalid:443","b.example.invalid:8443"},{"b.example.invalid:8443:443","b.example.invalid:8443"},{"b.example.invalid.","b.example.invalid"},{"127.0.0.1:18787","b.example.invalid"}}{
		if sameHTTPSAuthority(pair[0],pair[1]){t.Fatalf("invalid authority accepted: %v",pair)}
	}
	if !sameHTTPSAuthority("B.EXAMPLE.INVALID:8443","b.example.invalid:8443") || !sameHTTPSAuthority("b.example.invalid","b.example.invalid:443"){t.Fatal("valid authority rejected")}
}
