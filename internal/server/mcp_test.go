package server

import (
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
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
	w:=httptest.NewRecorder();handler.ServeHTTP(w,httptest.NewRequest("GET","/.well-known/oauth-authorization-server",nil));if w.Code!=200{t.Fatal("discovery not mounted")}
	for _,p:=range []string{"/mcp","/v1/status","/v1/exec"}{
		r:=httptest.NewRequest("POST",p,strings.NewReader("{}"));r.Header.Set("Authorization","Bearer not-a-valid-token");r.Header.Set("Content-Type","application/json")
		w=httptest.NewRecorder();handler.ServeHTTP(w,r);if w.Code!=401{t.Fatalf("unauthenticated %s: %d",p,w.Code)}
	}
	for _,p:=range []string{"/admin/mcp","/oauth/approve","/oauth/admin"}{w=httptest.NewRecorder();handler.ServeHTTP(w,httptest.NewRequest("POST",p,nil));if w.Code!=404{t.Fatal("public admin route")}}
	s.BeginShutdown()
	w=httptest.NewRecorder();handler.ServeHTTP(w,httptest.NewRequest("POST","/mcp",nil));if w.Code!=503{t.Fatal("MCP accepted request during shutdown")}
}
