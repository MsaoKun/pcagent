package mcpprobe

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"errors"
	"net/http/httptest"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
)

type persistentHarness struct { t *testing.T; dir string; s *Persistent }
func newPersistentHarness(t *testing.T) *persistentHarness {
	t.Helper()
	dir:=filepath.Join(t.TempDir(),"private")
	if e:=os.Mkdir(dir,0700);e!=nil{t.Fatal(e)}
	h:=&persistentHarness{t:t,dir:dir}
	h.start()
	t.Cleanup(func(){h.s.Close()})
	return h
}
func (h *persistentHarness) start(){
	h.t.Helper()
	s,e:=NewPersistent(origin,h.dir);if e!=nil{h.t.Fatal(e)}
	h.s=s
}
func (h *persistentHarness) admin(args ...string)string{
	h.t.Helper()
	v,e:=AdminPersistent(origin,h.dir,args);if e!=nil{h.t.Fatal(e)};return v
}
func (h *persistentHarness) request(method,path,body,kind,token string,status int)*httptest.ResponseRecorder{
	h.t.Helper()
	r:=httptest.NewRequest(method,path,strings.NewReader(body))
	if kind!=""{r.Header.Set("Content-Type",kind)}
	if token!=""{r.Header.Set("Authorization","Bearer "+token)}
	r.Header.Set("Origin",geminiOrigin)
	w:=httptest.NewRecorder();h.s.ServeHTTP(w,r)
	if w.Code!=status{h.t.Fatalf("%s %s: got %d want %d",method,strings.Split(path,"?")[0],w.Code,status)}
	return w
}
func (h *persistentHarness) raw()[]byte{
	h.t.Helper();b,e:=os.ReadFile(filepath.Join(h.dir,"oauth.json"));if e!=nil{h.t.Fatal(e)};return b
}
func (h *persistentHarness) register() (string,string){
	h.t.Helper()
	c:=obj(h.t,h.request("POST","/oauth/register",`{"redirect_uris":["`+redirect+`"],"token_endpoint_auth_method":"client_secret_post"}`,"application/json","",201))
	return c["client_id"].(string),c["client_secret"].(string)
}
func (h *persistentHarness) authorize(cid,verifier,state string)(string,string){
	h.t.Helper()
	sum:=hash(verifier)
	q:=url.Values{"client_id":{cid},"redirect_uri":{redirect},"response_type":{"code"},"scope":{allScopes},"state":{state},"resource":{origin+"/mcp"},"code_challenge":{base64.RawURLEncoding.EncodeToString(sum[:])},"code_challenge_method":{"S256"}}
	w:=h.request("GET","/oauth/authorize?"+q.Encode(),"","","",303)
	loc:=w.Header().Get("Location")
	h.request("GET",loc,"","","",200)
	var rows []map[string]string
	if e:=json.Unmarshal([]byte(h.admin("list")),&rows);e!=nil{h.t.Fatal(e)}
	for _,row:=range rows{if row["client_id"]==cid && row["request_id"]!=""{return loc,row["request_id"]}}
	h.t.Fatal("pending request not visible to separate admin");return "",""
}
func (h *persistentHarness) exchange(v url.Values,status int)*httptest.ResponseRecorder{
	h.t.Helper();return h.request("POST","/oauth/token",v.Encode(),"application/x-www-form-urlencoded","",status)
}
func (h *persistentHarness) call(at string,status int)*httptest.ResponseRecorder{
	return h.request("POST","/mcp",`{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"check_connection","arguments":{}}}`,"application/json",at,status)
}
func (h *persistentHarness) issue()(cid,secret,at,rt,gid string){
	h.t.Helper()
	h.admin("open")
	cid,secret=h.register()
	verifier:=strings.Repeat("a",43)
	const state="browser-state-must-not-persist"
	loc,rid:=h.authorize(cid,verifier,state)
	if bytes.Contains(h.raw(),[]byte(state)) || bytes.Contains(h.raw(),[]byte(loc)){h.t.Fatal("browser state or ticket persisted")}
	h.admin("approve",rid)
	h.admin("close")
	cb:=h.request("GET",loc,"","","",302)
	u,e:=url.Parse(cb.Header().Get("Location"));if e!=nil{h.t.Fatal(e)}
	if u.Query().Get("state")!=state{h.t.Fatal("admin transaction lost original browser state")}
	raw:=u.Query().Get("code")
	v:=url.Values{"grant_type":{"authorization_code"},"client_id":{cid},"client_secret":{secret},"redirect_uri":{redirect},"code":{raw},"code_verifier":{verifier}}
	h.exchange(v,400) // authorization code still requires an explicit resource
	v.Set("resource",origin+"/mcp")
	tokens:=obj(h.t,h.exchange(v,200))
	at,rt=tokens["access_token"].(string),tokens["refresh_token"].(string)
	h.exchange(v,400)
	if tokens["scope"]!=allScopes{h.t.Fatal("dual scope not preserved")}
	var rows []map[string]string
	if e=json.Unmarshal([]byte(h.admin("list")),&rows);e!=nil{h.t.Fatal(e)}
	for _,row:=range rows{if row["client_id"]==cid && row["grant_id"]!=""{gid=row["grant_id"]}}
	if gid==""{h.t.Fatal("grant not listed")}
	for _,v:=range []string{secret,at,rt,raw,verifier,state,loc}{if bytes.Contains(h.raw(),[]byte(v)){h.t.Fatal("secret persisted")}}
	b:=h.raw()
	for _,v:=range []string{secret,at,rt}{d:=hash(v);enc,_:=d.MarshalText();if !bytes.Contains(b,enc){h.t.Fatal("expected hash missing")}}
	return
}

func TestPersistentRestartRefreshAndRevocation(t *testing.T){
	h:=newPersistentHarness(t)
	if _,err:=NewPersistent(origin,h.dir);err==nil{t.Fatal("second server accepted")}
	cid,secret,at,rt,gid:=h.issue()
	_,_,other,_,otherGrant:=h.issue()
	h.call(at,200);h.call(other,200)
	h.s.Close();h.start()
	h.call(at,200)
	h.call(other,200)
	h.request("POST","/oauth/register",`{"redirect_uris":["`+redirect+`"]}`,"application/json","",429)
	// An explicitly wrong/empty resource must not consume the refresh token.
	v:=url.Values{"grant_type":{"refresh_token"},"client_id":{cid},"client_secret":{secret},"refresh_token":{rt},"resource":{"https://wrong.invalid/mcp"}}
	h.exchange(v,400);v.Set("resource","");h.exchange(v,400)
	v.Del("resource")
	tokens:=obj(t,h.exchange(v,200))
	newAT,newRT:=tokens["access_token"].(string),tokens["refresh_token"].(string)
	if newRT==rt || tokens["scope"]!=allScopes{t.Fatal("refresh did not rotate or lost scope")}
	h.call(at,401);h.call(newAT,200)
	h.s.Close();h.start()
	h.call(newAT,200)
	h.exchange(v,400) // spent hash survived restart, revokes the grant
	h.call(newAT,401)
	v.Set("refresh_token",newRT);h.exchange(v,400)
	h.call(other,200)
	h.admin("revoke",otherGrant)
	h.call(other,401)
	h.s.Close();h.start();h.call(other,401)
	if _,err:=AdminPersistent("https://wrong.invalid",h.dir,[]string{"list"});err==nil{t.Fatal("cross-resource admin accepted")}
	b,e:=os.ReadFile(filepath.Join(h.dir,"audit.jsonl"));if e!=nil{t.Fatal(e)}
	for _,s:=range []string{cid,gid,otherGrant,"code_exchanged","rotated","reuse_detected","revoke","mcp_tools_call"}{if !bytes.Contains(b,[]byte(s)){t.Fatalf("missing audit %s",s)}}
	for _,s:=range []string{secret,at,rt,newAT,newRT,other}{if bytes.Contains(b,[]byte(s)){t.Fatal("secret in audit")}}
	if _,err:=AdminPersistent(origin,h.dir,[]string{"revoke","unknown"});err==nil{t.Fatal("unknown grant success")}
}

func TestPersistentRestartClearsPending(t *testing.T){
	h:=newPersistentHarness(t);h.admin("open")
	cid,_:=h.register()
	loc,rid:=h.authorize(cid,strings.Repeat("a",43),"ephemeral")
	h.admin("approve",rid)
	h.s.Close();h.start()
	h.request("GET",loc,"","","",410)
	if _,err:=AdminPersistent(origin,h.dir,[]string{"approve",rid});err==nil{t.Fatal("stale consent accepted")}
	h.request("POST","/oauth/register",`{"redirect_uris":["`+redirect+`"]}`,"application/json","",429)
}

func TestPersistentStoreFailureIsClosed(t *testing.T){
	h:=newPersistentHarness(t);_,_,at,_,_:=h.issue()
	path:=filepath.Join(h.dir,"oauth.json")
	original:=h.raw()
	unlock,e:=lockFile(path+".lock");if e!=nil{t.Fatal(e)}
	h.call(at,503)
	if _,err:=AdminPersistent(origin,h.dir,[]string{"list"});err==nil{t.Fatal("admin ignored lock")}
	unlock()
	h.call(at,200)
	if e:=os.WriteFile(path,[]byte("{bad json"),0600);e!=nil{t.Fatal(e)}
	h.call(at,503)
	if _,err:=AdminPersistent(origin,h.dir,[]string{"open"});err==nil{t.Fatal("admin silently reset corruption")}
	if e:=os.WriteFile(path,original,0600);e!=nil{t.Fatal(e)}
	h.call(at,200)
	if e:=os.Remove(path);e!=nil{t.Fatal(e)}
	h.call(at,503)
	if _,err:=AdminPersistent(origin,h.dir,[]string{"open"});err==nil{t.Fatal("admin created missing state")}
	if _,e:=os.Stat(path);!os.IsNotExist(e){t.Fatal("missing store silently recreated")}
}

func TestPersistentConcurrentRefresh(t *testing.T){
	h:=newPersistentHarness(t)
	cid,secret,_,rt,_:=h.issue()
	v:=url.Values{"grant_type":{"refresh_token"},"client_id":{cid},"client_secret":{secret},"refresh_token":{rt}}
	var wg sync.WaitGroup
	responses:=make(chan *httptest.ResponseRecorder,2)
	for i:=0;i<2;i++{wg.Add(1);go func(){defer wg.Done();r:=httptest.NewRequest("POST","/oauth/token",strings.NewReader(v.Encode()));r.Header.Set("Content-Type","application/x-www-form-urlencoded");w:=httptest.NewRecorder();h.s.ServeHTTP(w,r);responses<-w}()}
	wg.Wait();close(responses)
	var at string;bad:=0
	for w:=range responses{switch w.Code{case 200:at=obj(t,w)["access_token"].(string);case 400:bad++;default:t.Fatalf("unexpected refresh status %d",w.Code)}}
	if at=="" || bad!=1{t.Fatal("refresh did not serialize")}
	h.call(at,401)
}

func TestPersistentExpiredAccess(t *testing.T){
	h:=newPersistentHarness(t);_,_,at,_,_:=h.issue()
	h.s.p.now=func()time.Time{return time.Now().Add(2*time.Hour)}
	h.call(at,401)
}

// A failed state write must not release freshly issued client secrets.
func TestPersistentCommitBeforeResponse(t *testing.T){
	h:=newPersistentHarness(t);h.admin("open")
	before:=h.raw()
	h.s.writeState=func([]byte)error{return errors.New("injected write failure")}
	w:=h.request("POST","/oauth/register",`{"redirect_uris":["`+redirect+`"]}`,"application/json","",503)
	if strings.Contains(w.Body.String(),"client_secret") || strings.Contains(w.Body.String(),"client_id"){t.Fatal("uncommitted credentials returned")}
	if !bytes.Equal(before,h.raw()){t.Fatal("failed transaction persisted credentials")}
	h.s.writeState=h.s.save
	cid,_:=h.register()
	if cid==""{t.Fatal("store did not recover after transient failure")}
}

func TestPersistentLockProcessHelper(t *testing.T){
	if len(os.Args)<4 || os.Args[len(os.Args)-3]!="pcagent-lock-helper"{return}
	path,marker:=os.Args[len(os.Args)-2],os.Args[len(os.Args)-1]
	unlock,e:=lockFile(path);if e!=nil{t.Fatal(e)};defer unlock()
	if e=os.WriteFile(marker,[]byte("ready"),0600);e!=nil{t.Fatal(e)}
	time.Sleep(30*time.Second)
}

func TestPersistentLockReleasedAfterForcedExit(t *testing.T){
	h:=newPersistentHarness(t);_,_,at,_,_:=h.issue()
	h.s.Close()
	exe,e:=os.Executable();if e!=nil{t.Fatal(e)}
	for _,suffix:=range []string{".lock",".server.lock"}{
		path:=filepath.Join(h.dir,"oauth.json"+suffix)
		marker:=filepath.Join(h.dir,"marker"+suffix)
		cmd:=exec.Command(exe,"-test.run=^TestPersistentLockProcessHelper$","--","pcagent-lock-helper",path,marker)
		if e=cmd.Start();e!=nil{t.Fatal(e)}
		func(){
			defer func(){if cmd.ProcessState==nil{_ = cmd.Process.Kill();_ = cmd.Wait()}}()
			deadline:=time.Now().Add(10*time.Second)
			for {if _,e=os.Stat(marker);e==nil{break};if time.Now().After(deadline){t.Fatal("lock helper failed")};time.Sleep(25*time.Millisecond)}
			if u,e:=lockFile(path);e==nil{u();t.Fatal("second owner acquired lock")}
			if e=cmd.Process.Kill();e!=nil{t.Fatal(e)}
			_ = cmd.Wait()
			u,e:=lockFile(path);if e!=nil{t.Fatal("forced exit did not release lock",e)};u()
		}()
	}
	h.start()
	h.call(at,200)
}

func TestPersistentShortContentionRecovers(t *testing.T){
	h:=newPersistentHarness(t);_,_,at,_,_:=h.issue()
	unlock,e:=lockFile(filepath.Join(h.dir,"oauth.json.lock"));if e!=nil{t.Fatal(e)}
	done:=make(chan struct{})
	go func(){time.Sleep(100*time.Millisecond);unlock();close(done)}()
	h.call(at,200)
	<-done
}

func TestPersistentFreshStartupCreatesStore(t *testing.T) {
	h:=newPersistentHarness(t)
	// Startup must commit an empty, closed store before exposing Discovery.
	var state diskState
	if e:=json.Unmarshal(h.raw(),&state);e!=nil{t.Fatal(e)}
	if e:=state.validate(origin+"/mcp");e!=nil{t.Fatal(e)}
	if !state.OpenUntil.IsZero() || len(state.Clients)!=0 || len(state.Grants)!=0{t.Fatal("fresh store must be empty and closed")}
	if got:=h.admin("list");got!="[]"{t.Fatal("fresh store list must succeed")}
	h.request("GET","/.well-known/oauth-authorization-server","","","",200)
	h.admin("open")
	h.register()
	// No lazy recreation of a missing live store, even for local admin.
	if e:=os.Remove(filepath.Join(h.dir,"oauth.json"));e!=nil{t.Fatal(e)}
	h.request("GET","/.well-known/oauth-authorization-server","","","",503)
	for _,action:=range []string{"list","open"} {
		if _,e:=AdminPersistent(origin,h.dir,[]string{action});e==nil{t.Fatalf("missing store accepted by %s",action)}
	}
	if _,e:=os.Stat(filepath.Join(h.dir,"oauth.json"));!os.IsNotExist(e){t.Fatal("missing live store recreated")}
}

func TestPersistentVerifiedDevinAdmin(t *testing.T) {
	google := newPersistentHarness(t)
	before := google.raw()
	for _, args := range [][]string{{"status"}, {"open"}, {"close"}, {"list"}, {"provision-devin-files"}, {"approve", "req_fixture"}, {"revoke", "grant_fixture"}} {
		if _, err := AdminPersistentForMode(origin, google.dir, "devin-files", args); err == nil {
			t.Fatalf("Devin GUI %q accepted a Google store", args[0])
		}
	}
	if !bytes.Equal(before, google.raw()) {
		t.Fatal("a rejected action modified the Google store")
	}

	dir := filepath.Join(t.TempDir(), "devin")
	if err := os.Mkdir(dir, 0700); err != nil {
		t.Fatal(err)
	}
	s, err := newPersistent(origin, dir, true)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(s.Close)
	s.p.tools = []Tool{{Name: "fixture_read", RequiredScope: scope}}
	h := &persistentHarness{t: t, dir: dir, s: s}
	raw := h.raw()
	admin := func(args ...string) string {
		t.Helper()
		out, err := AdminPersistentForMode(origin, dir, "devin-files", args)
		if err != nil {
			t.Fatal(err)
		}
		return out
	}
	status := func() map[string]any {
		t.Helper()
		var data map[string]any
		if err := json.Unmarshal([]byte(admin("status")), &data); err != nil || len(data) != 5 ||
			data["mode"] != "devin-files" || data["origin"] != origin {
			t.Fatal("unexpected status response")
		}
		return data
	}
	if wrong := status(); wrong["client_id"] != "" || wrong["accepting"] != false || wrong["enrollment"] != "closed" || !bytes.Equal(raw, h.raw()) {
		t.Fatal("new Devin fixture did not have a read-only closed status")
	}
	if _, err := AdminPersistentForMode("https://different.invalid:8443", dir, "devin-files", []string{"open"}); err == nil {
		t.Fatal("Devin GUI accepted a different origin")
	}
	var clientData map[string]string
	if err := json.Unmarshal([]byte(admin("provision-devin-files")), &clientData); err != nil {
		t.Fatal(err)
	}
	clientID := clientData["client_id"]
	if clientID == "" || status()["client_id"] != clientID {
		t.Fatal("local client could not be read back")
	}
	admin("open")
	if current := status(); current["accepting"] != true || current["enrollment"] != "accepting" {
		t.Fatal("Devin enrollment not opened")
	}
	h.request("POST", "/oauth/register", "{}", "application/json", "", 404)
	verifier := strings.Repeat("a", 43)
	sum := hash(verifier)
	q := url.Values{
		"client_id": {clientID}, "redirect_uri": {devinCallback}, "response_type": {"code"},
		"scope": {scope}, "state": {"fixture-only-state"}, "resource": {origin + "/mcp"},
		"code_challenge": {base64.RawURLEncoding.EncodeToString(sum[:])}, "code_challenge_method": {"S256"},
	}
	as := h.request("GET", "/oauth/authorize?"+q.Encode(), "", "", "", 303)
	waitPath := as.Header().Get("Location")
	var requests []map[string]string
	if err := json.Unmarshal([]byte(admin("list")), &requests); err != nil || len(requests) != 1 ||
		requests[0]["redirect_uri"] != devinCallback || requests[0]["scope"] != scope ||
		requests[0]["client_id"] != clientID || requests[0]["request_id"] == "" {
		t.Fatal("GUI did not receive a selectable, bound request")
	}
	h.request("GET", waitPath, "", "", "", 200)
	admin("approve", requests[0]["request_id"])
	admin("close")
	cb := h.request("GET", waitPath, "", "", "", 302)
	u, err := url.Parse(cb.Header().Get("Location"))
	if err != nil || u.Scheme+"://"+u.Host+u.Path != devinCallback || u.Query().Get("state") != "fixture-only-state" {
		t.Fatal("incorrect synthetic callback")
	}
	tokens := obj(t, h.exchange(url.Values{
		"grant_type": {"authorization_code"}, "client_id": {clientID}, "redirect_uri": {devinCallback},
		"code": {u.Query().Get("code")}, "code_verifier": {verifier}, "resource": {origin + "/mcp"},
	}, 200))
	h.call(tokens["access_token"].(string), 200)
	var grants []map[string]string
	if err := json.Unmarshal([]byte(admin("list")), &grants); err != nil || len(grants) != 1 || grants[0]["grant_id"] == "" {
		t.Fatal("no grant to revoke")
	}
	admin("revoke", grants[0]["grant_id"])
	h.call(tokens["access_token"].(string), 401)
	if status()["accepting"] != false || !bytes.Equal(before, google.raw()) {
		t.Fatal("closing/revocation changed the wrong store")
	}
}
