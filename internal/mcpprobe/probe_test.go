package mcpprobe

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"net/http/httptest"
	"net/url"
	"strings"
	"sync"
	"testing"
	"time"
)

const origin = "https://example.invalid:8443"
const redirect = "https://oauth-redirect.googleusercontent.com/r/test"

type harness struct {
	browserOrigin string
	requestedScope string
	t *testing.T
	p *Probe
	logs *bytes.Buffer
}
func newHarness(t *testing.T) harness {
	t.Helper()
	b:=new(bytes.Buffer)
	p,e:=New(origin,b)
	if e!=nil{t.Fatal(e)}
	n:=time.Date(2026,12,10,0,0,0,0,time.UTC)
	p.now=func()time.Time{return n}
	return harness{t:t,p:p,logs:b}
}
func (h harness) req(method,path,body,kind,bearer string,status int)*httptest.ResponseRecorder{
	h.t.Helper()
	r:=httptest.NewRequest(method,path,strings.NewReader(body))
	if kind!=""{r.Header.Set("Content-Type",kind)}
	if bearer!=""{r.Header.Set("Authorization","Bearer "+bearer)}
	if h.browserOrigin!=""{r.Header.Set("Origin",h.browserOrigin)}
	w:=httptest.NewRecorder();h.p.ServeHTTP(w,r)
	if h.browserOrigin!="" && corsEndpoint(path) && w.Header().Get("Access-Control-Allow-Origin")!=h.browserOrigin{h.t.Fatal("missing CORS response header")}
	if w.Code!=status{h.t.Fatalf("%s %s: got %d, want %d",method,strings.Split(path,"?")[0],w.Code,status)}
	return w
}
func obj(t *testing.T,w *httptest.ResponseRecorder)map[string]any{
	t.Helper();var m map[string]any;if e:=json.Unmarshal(w.Body.Bytes(),&m);e!=nil{t.Fatal(e)};return m
}
func (h harness) register(method string)map[string]any{
	h.t.Helper()
	body,_:=json.Marshal(map[string]any{"redirect_uris":[]string{redirect},"client_name":"test","token_endpoint_auth_method":method})
	return obj(h.t,h.req("POST","/oauth/register",string(body),"application/json","",201))
}
func (h harness) auth(cid,verifier string)(string,string){
	h.t.Helper()
	sum:=hash(verifier)
	requested:=h.requestedScope;if requested==""{requested=scope}
	v:=url.Values{"client_id":{cid},"redirect_uri":{redirect},"response_type":{"code"},"scope":{requested},"state":{"test-state-private"},"resource":{origin+"/mcp"},"code_challenge":{base64.RawURLEncoding.EncodeToString(sum[:])},"code_challenge_method":{"S256"}}
	w:=h.req("GET","/oauth/authorize?"+v.Encode(),"","","",303)
	loc:=w.Header().Get("Location")
	page:=h.req("GET",loc,"","","",200)
	if !strings.Contains(page.Body.String(),"Waiting for local approval") || !strings.Contains(page.Body.String(),"http-equiv=\"refresh\""){h.t.Fatal("missing wait page")}
	if strings.Contains(page.Body.String(),"test-state-private"){h.t.Fatal("state leaked to page")}
	var rows []map[string]string
	if e:=json.Unmarshal([]byte(h.p.Command([]string{"list"})),&rows);e!=nil{h.t.Fatal(e)}
	for _,row:=range rows{if row["client_id"]==cid && row["decision"]=="" && row["request_id"]!=""{return loc,row["request_id"]}}
	h.t.Fatal("missing pending request");return "",""
}
func (h harness) exchange(v url.Values,status int)*httptest.ResponseRecorder{
	return h.req("POST","/oauth/token",v.Encode(),"application/x-www-form-urlencoded","",status)
}
func (h harness) call(token,method,params string,status int)*httptest.ResponseRecorder{
	return h.req("POST","/mcp",`{"jsonrpc":"2.0","id":1,"method":"`+method+`","params":`+params+`}`,"application/json",token,status)
}

func TestOAuthFlowAndRevocation(t *testing.T){
	for _,tc:=range []struct{name,origin,requested string}{{"server_to_server","",scope},{"gemini_browser",geminiOrigin,scope},{"gemini_dual_scope",geminiOrigin,allScopes}}{
		t.Run(tc.name,func(t *testing.T){testOAuthFlowAndRevocation(t,tc.origin,tc.requested)})
	}
}
func testOAuthFlowAndRevocation(t *testing.T,browserOrigin,requested string){
	h:=newHarness(t);h.browserOrigin=browserOrigin;h.requestedScope=requested
	w:=h.call("","tools/list","{}",401)
	if !strings.Contains(w.Header().Get("WWW-Authenticate"),origin+"/.well-known/oauth-protected-resource/mcp"){t.Fatal("metadata challenge")}
	for _,path:=range []string{"/.well-known/oauth-protected-resource","/.well-known/oauth-protected-resource/mcp"}{
		m:=obj(t,h.req("GET",path,"","","",200));if m["resource"]!=origin+"/mcp"{t.Fatal("resource mismatch")}
	}
	m:=obj(t,h.req("GET","/.well-known/oauth-authorization-server","","","",200))
	if m["issuer"]!=origin || m["registration_endpoint"]!=origin+"/oauth/register"{t.Fatal("issuer/discovery mismatch")}
	h.req("POST","/oauth/register",`{"redirect_uris":["`+redirect+`"]}`,"application/json","",429)
	h.p.Command([]string{"open"})
	h.req("POST","/oauth/register",`{"redirect_uris":["https://oauth-redirect.googleusercontent.com.evil.invalid/r/test"]}`,"application/json","",400)
	c:=h.register("client_secret_post");cid:=c["client_id"].(string);secret:=c["client_secret"].(string)
	c2:=h.register("client_secret_post")
	verifier:=strings.Repeat("a",43)
	loc,rid:=h.auth(cid,verifier)
	h.req("GET",loc,"","","",200) // cannot approve from browser
	h.req("POST",loc,"approve","text/plain","",404)
	h.p.Command([]string{"approve",rid})
	cb:=h.req("GET",loc,"","","",302)
	u,e:=url.Parse(cb.Header().Get("Location"));if e!=nil{t.Fatal(e)}
	if u.Scheme+"://"+u.Host+u.Path!=redirect || u.Query().Get("state")!="test-state-private"{t.Fatal("callback mismatch")}
	raw:=u.Query().Get("code");if raw==""{t.Fatal("no code")}
	h.req("GET",loc,"","","",410)
	v:=url.Values{"grant_type":{"authorization_code"},"client_id":{cid},"client_secret":{secret},"code":{raw},"redirect_uri":{redirect},"resource":{origin+"/mcp"},"code_verifier":{verifier}}
	v.Set("client_id",c2["client_id"].(string));v.Set("client_secret",c2["client_secret"].(string))
	h.exchange(v,400)
	v.Set("client_id",cid);v.Set("client_secret",secret);v.Set("resource","https://other.invalid/mcp");h.exchange(v,400)
	v.Set("resource",origin+"/mcp");v.Set("code_verifier",strings.Repeat("b",43));h.exchange(v,400)
	v.Set("code_verifier",verifier)
	if requested==allScopes{v.Set("scope","mcp:write mcp:read")}else{v.Set("scope",allScopes);h.exchange(v,400);v.Del("scope")}
	tokens:=obj(t,h.exchange(v,200));at:=tokens["access_token"].(string);rt:=tokens["refresh_token"].(string)
	if tokens["scope"]!=requested{t.Fatal("issued scope differs from consent")}
	h.exchange(v,400)
	if obj(t,h.call(at,"initialize",`{"protocolVersion":"2025-11-25"}`,200))["result"].(map[string]any)["protocolVersion"]!=protocol{t.Fatal("protocol")}
	h.req("POST","/mcp",`{"jsonrpc":"2.0","method":"notifications/initialized"}`,"application/json",at,202)
	if !strings.Contains(h.call(at,"tools/list","{}",200).Body.String(),"check_connection"){t.Fatal("tool missing")}
	if !strings.Contains(h.call(at,"tools/call",`{"name":"check_connection","arguments":{}}`,200).Body.String(),"synthetic read-only result"){t.Fatal("tool failed")}
	if !strings.Contains(h.call(at,"tools/call",`{"name":"exec","arguments":{}}`,200).Body.String(),"-32602"){t.Fatal("unexpected tool accepted")}
	h.req("GET","/mcp","","",at,405)
	h.req("POST","/v1/status","{}","application/json",at,404)
	f:=url.Values{"grant_type":{"refresh_token"},"client_id":{cid},"client_secret":{secret},"refresh_token":{rt},"resource":{origin+"/mcp"}}
	if requested==scope{f.Set("scope",allScopes);h.exchange(f,400)}
	f.Set("scope",requested)
	t2:=obj(t,h.exchange(f,200));at2:=t2["access_token"].(string);rt2:=t2["refresh_token"].(string)
	if t2["scope"]!=requested{t.Fatal("refreshed scope differs from consent")}
	if rt==rt2{t.Fatal("refresh not rotated")}
	h.call(at,"ping","{}",401)
	h.call(at2,"ping","{}",200)
	h.exchange(f,400) // reuse invalidates the entire grant
	h.call(at2,"ping","{}",401)
	f.Set("refresh_token",rt2);h.exchange(f,400)
	logs:=h.logs.String()
	for _,s:=range []string{secret,raw,at,rt,at2,rt2,verifier,"test-state-private",loc}{if strings.Contains(logs,s){t.Fatal("secret in audit")}}
	for _,s:=range []string{cid,rid,"code_exchanged","mcp_initialize","mcp_tools_list","mcp_tools_call","reuse_detected"}{if !strings.Contains(logs,s){t.Fatalf("missing audit event %s",s)}}
}

func TestLocalApprovalExpiryAndPublicClient(t *testing.T){
	h:=newHarness(t);h.p.Command([]string{"open"})
	c:=h.register("none");cid:=c["client_id"].(string)
	if _,ok:=c["client_secret"];ok{t.Fatal("public client received secret")}
	loc,rid:=h.auth(cid,strings.Repeat("z",43))
	h.p.Command([]string{"deny",rid})
	w:=h.req("GET",loc,"","","",302)
	if !strings.Contains(w.Header().Get("Location"),"error=access_denied"){t.Fatal("deny callback")}
	loc,rid=h.auth(cid,strings.Repeat("z",43))
	h.p.now=func()time.Time{return time.Date(2026,12,10,0,6,0,0,time.UTC)}
	if strings.Contains(h.p.Command([]string{"approve",rid}),"recorded"){t.Fatal("expired request approved")}
	h.req("GET",loc,"","","",410)
	h.req("POST","/oauth/register",`{"redirect_uris":["`+redirect+`"]}`,"application/json","",429)
	h.p.Close();h.req("GET","/.well-known/oauth-authorization-server","","","",503)
}

func TestParallelRegistrationAndOrigin(t *testing.T){
	h:=newHarness(t);h.p.Command([]string{"open"})
	var wg sync.WaitGroup
	for i:=0;i<8;i++{wg.Add(1);go func(){defer wg.Done();r:=httptest.NewRequest("POST","/oauth/register",strings.NewReader(`{"redirect_uris":["`+redirect+`"]}`));r.Header.Set("Content-Type","application/json");w:=httptest.NewRecorder();h.p.ServeHTTP(w,r);if w.Code!=201{t.Errorf("parallel registration: %d",w.Code)}}()}
	wg.Wait()
	if len(h.p.clients)!=8{t.Fatal("client registrations lost")}
	r:=httptest.NewRequest("GET","/.well-known/oauth-authorization-server",nil);r.Header.Set("Origin","https://other.invalid");w:=httptest.NewRecorder();h.p.ServeHTTP(w,r);if w.Code!=200 || w.Header().Get("Access-Control-Allow-Origin")!=""{t.Fatal("public metadata must be reachable without granting arbitrary CORS")}
}

func corsEndpoint(path string) bool {
	name,_,_:=corsRoute(strings.Split(path,"?")[0])
	return name!=""
}

func TestBrowserPreflight(t *testing.T) {
	h:=newHarness(t)
	// Closed enrollment must still allow browser preflight. Actual DCR stays closed.
	for _,tc:=range []struct{path,method,headers string}{
		{"/.well-known/oauth-protected-resource","GET",""},
		{"/.well-known/oauth-protected-resource/mcp","GET","accept"},
		{"/.well-known/oauth-authorization-server","GET",""},
		{"/oauth/register","POST","content-type"},
		{"/oauth/authorize","GET",""},
		{"/oauth/token","POST","authorization, content-type"},
		{"/oauth/revoke","POST","content-type, authorization"},
		{"/mcp","POST","authorization, content-type, mcp-protocol-version"},
		{"/mcp","GET","authorization, last-event-id"},
	}{
		r:=httptest.NewRequest("OPTIONS",tc.path,nil)
		r.Header.Set("Origin",geminiOrigin)
		r.Header.Set("Access-Control-Request-Method",tc.method)
		if tc.headers!=""{r.Header.Set("Access-Control-Request-Headers",tc.headers)}
		w:=httptest.NewRecorder();h.p.ServeHTTP(w,r)
		if w.Code!=204 || w.Body.Len()!=0 || w.Header().Get("Access-Control-Allow-Origin")!=geminiOrigin{t.Fatalf("preflight failed: %s (%d)",tc.path,w.Code)}
		if !headerInList(tc.method,w.Header().Get("Access-Control-Allow-Methods")){t.Fatal("method missing")}
		if tc.headers!=""{for _,v:=range strings.Split(tc.headers,","){if !headerInList(strings.TrimSpace(v),w.Header().Get("Access-Control-Allow-Headers")){t.Fatal("header missing")}}}
		if w.Header().Get("Access-Control-Allow-Credentials")!=""{t.Fatal("credentialed CORS enabled")}
		vary:=strings.Join(w.Header().Values("Vary"),",")
		for _,name:=range []string{"Origin","Access-Control-Request-Method","Access-Control-Request-Headers"}{if !headerInList(name,vary){t.Fatal("Vary missing")}}
	}
	if len(h.p.clients)!=0 || len(h.p.pending)!=0 || len(h.p.codes)!=0 || len(h.p.grants)!=0{t.Fatal("preflight changed OAuth state")}
	h.browserOrigin=geminiOrigin
	body:=`{"redirect_uris":["`+redirect+`"]}`
	h.req("POST","/oauth/register",body,"application/json","",429)
	w:=h.call("","tools/list","{}",401)
	if !headerInList("WWW-Authenticate",w.Header().Get("Access-Control-Expose-Headers")){t.Fatal("OAuth challenge not exposed to browser")}
	h.p.Command([]string{"open"})
	h.req("POST","/oauth/register",body,"application/json","",201)
	for _,bad:=range []struct{origin,path,method,headers string;status int}{
		{"https://gemini.google.com.evil.invalid","/oauth/register","POST","content-type",403},
		{"null","/mcp","POST","authorization",403},
		{geminiOrigin,"/oauth/register","DELETE","content-type",400},
		{geminiOrigin,"/oauth/register","POST","x-unexpected",400},
		{geminiOrigin,"/admin/approve","POST","content-type",404},
	}{
		r:=httptest.NewRequest("OPTIONS",bad.path,nil)
		r.Header.Set("Origin",bad.origin);r.Header.Set("Access-Control-Request-Method",bad.method);r.Header.Set("Access-Control-Request-Headers",bad.headers)
		w:=httptest.NewRecorder();h.p.ServeHTTP(w,r)
		if w.Code!=bad.status{t.Fatalf("bad preflight %s: %d",bad.path,w.Code)}
		if bad.origin!=geminiOrigin && w.Header().Get("Access-Control-Allow-Origin")!=""{t.Fatal("arbitrary origin reflected")}
	}
	// OAuth handlers still accept non-browser/protocol traffic without granting
	// an arbitrary site permission to read its response.
	r:=httptest.NewRequest("POST","/oauth/register",strings.NewReader(body));r.Header.Set("Content-Type","application/json");r.Header.Set("Origin","https://other.invalid")
	w=httptest.NewRecorder();h.p.ServeHTTP(w,r)
	if w.Code!=201 || w.Header().Get("Access-Control-Allow-Origin")!=""{t.Fatal("public OAuth route incorrectly blocked or opened to CORS")}
	r=httptest.NewRequest("POST","/mcp",strings.NewReader("{}"));r.Header.Set("Origin","https://other.invalid")
	w=httptest.NewRecorder();h.p.ServeHTTP(w,r)
	if w.Code!=403 || w.Header().Get("Access-Control-Allow-Origin")!=""{t.Fatal("MCP invalid origin not rejected")}
	for _,event:=range []string{"cors_preflight_register","cors_preflight_mcp","origin_rejected","method_rejected","header_rejected","cors_mcp"}{if !strings.Contains(h.logs.String(),event){t.Fatalf("missing diagnostic %s",event)}}
	if strings.Contains(h.logs.String(),"https://gemini.google.com.evil.invalid"){t.Fatal("untrusted origin logged verbatim")}
}

// Match the upstream Discovery documents exactly (including array order).
// A new advertised field or narrower scope list can change client behavior
// before DCR is attempted. These are deliberately pinned for the A/B test.
func TestDiscoveryCompatibilityMetadata(t *testing.T) {
	h:=newHarness(t);h.browserOrigin=geminiOrigin
	prm:=map[string]any{
		"resource":origin+"/mcp",
		"authorization_servers":[]string{origin},
		"scopes_supported":[]string{"mcp:read","mcp:write"},
		"bearer_methods_supported":[]string{"header"},
	}
	as:=map[string]any{
		"issuer":origin,
		"authorization_endpoint":origin+"/oauth/authorize",
		"token_endpoint":origin+"/oauth/token",
		"registration_endpoint":origin+"/oauth/register",
		"response_types_supported":[]string{"code"},
		"grant_types_supported":[]string{"authorization_code","refresh_token"},
		"code_challenge_methods_supported":[]string{"S256"},
		"token_endpoint_auth_methods_supported":[]string{"client_secret_basic","client_secret_post","none"},
		"scopes_supported":[]string{"mcp:read","mcp:write"},
	}
	for _,tc:=range []struct{path string; expected map[string]any}{
		{"/.well-known/oauth-protected-resource",prm},
		{"/.well-known/oauth-protected-resource/mcp",prm},
		{"/.well-known/oauth-authorization-server",as},
	}{
		actual:=obj(t,h.req("GET",tc.path,"","","",200))
		a,e:=json.Marshal(actual);if e!=nil{t.Fatal(e)}
		b,e:=json.Marshal(tc.expected);if e!=nil{t.Fatal(e)}
		if !bytes.Equal(a,b){t.Fatalf("Discovery differs from upstream at %s: %s",tc.path,a)}
	}
}

func TestDCRSixGoogleRedirects(t *testing.T) {
	h:=newHarness(t);h.browserOrigin=geminiOrigin
	h.p.Command([]string{"open"})
	redirects:=[]string{}
	for _,host:=range []string{"oauth-redirect.googleusercontent.com","oauth-redirect-sandbox.googleusercontent.com","oauth-redirect-test.googleusercontent.com"}{
		for _,path:=range []string{"/r/test","/a/test"}{redirects=append(redirects,"https://"+host+path)}
	}
	body:=func(uris []string)string{
		b,e:=json.Marshal(map[string]any{"redirect_uris":uris,"token_endpoint_auth_method":"client_secret_post"})
		if e!=nil{t.Fatal(e)};return string(b)
	}
	registered:=obj(t,h.req("POST","/oauth/register",body(redirects),"application/json","",201))
	cid:=registered["client_id"].(string)
	got:=h.p.clients[cid].Redirects
	if strings.Join(got," ")!=strings.Join(redirects," "){t.Fatal("registered redirect URIs differ")}
	if registered["scope"]!=allScopes{t.Fatal("DCR scope advertisement differs from Discovery")}
	bad:=append([]string(nil),redirects...);bad[5]="https://other.invalid/a/test"
	h.req("POST","/oauth/register",body(bad),"application/json","",400)
	h.req("POST","/oauth/register",body(append(redirects,"https://oauth-redirect.googleusercontent.com/r/extra")),"application/json","",400)
	if len(h.p.clients)!=1{t.Fatal("rejected DCR modified client store")}
	if !strings.Contains(h.logs.String(),"invalid_client_metadata"){t.Fatal("missing invalid metadata diagnostic")}
}


func TestScopeNegotiation(t *testing.T) {
	for _,tc:=range []struct{raw,want string;ok bool}{
		{"",scope,true},{scope,scope,true},{writeScope,writeScope,true},{allScopes,allScopes,true},
		{"mcp:write mcp:read",allScopes,true},{"mcp:read mcp:read","",false},
		{"mcp:read unknown","",false},{"MCP:READ","",false},{"mcp:read  mcp:write","",false},
		{"mcp:read\tmcp:write","",false},{" mcp:read","",false},
	}{
		got,ok:=normalizeScope(tc.raw,scope);if got!=tc.want || ok!=tc.ok{t.Errorf("normalize %q = %q,%v",tc.raw,got,ok)}
	}
	h:=newHarness(t);h.p.Command([]string{"open"})
	c:=h.register("client_secret_post");cid:=c["client_id"].(string);secret:=c["client_secret"].(string)
	verifier:=strings.Repeat("a",43)
	sum:=hash(verifier)
	q:=url.Values{"client_id":{cid},"redirect_uri":{redirect},"response_type":{"code"},"state":{"synthetic-state"},"resource":{origin+"/mcp"},"code_challenge":{base64.RawURLEncoding.EncodeToString(sum[:])},"code_challenge_method":{"S256"}}
	for _,bad:=range []string{"mcp:read unknown","mcp:read mcp:read"}{
		q.Set("scope",bad);h.req("GET","/oauth/authorize?"+q.Encode(),"","","",400)
	}
	q.Del("scope")
	h.req("GET","/oauth/authorize?"+q.Encode(),"","","",303)
	// A registered read-only client cannot request more than its registration.
	restricted:=obj(t,h.req("POST","/oauth/register",`{"redirect_uris":["`+redirect+`"],"scope":"mcp:read"}`,"application/json","",201))
	q.Set("client_id",restricted["client_id"].(string));q.Set("scope",allScopes)
	h.req("GET","/oauth/authorize?"+q.Encode(),"","","",400)
	// Dual consent is bound to the code and grant. A refresh can narrow the
	// access token; its replacement refresh token retains the original grant.
	c=h.register("client_secret_post");cid=c["client_id"].(string);secret=c["client_secret"].(string)
	h.requestedScope=allScopes
	loc,rid:=h.auth(cid,verifier)
	if !strings.Contains(h.p.Command([]string{"list"}),allScopes){t.Fatal("consent scope not shown")}
	h.p.Command([]string{"approve",rid})
	cb:=h.req("GET",loc,"","","",302)
	u,e:=url.Parse(cb.Header().Get("Location"));if e!=nil{t.Fatal(e)}
	v:=url.Values{"grant_type":{"authorization_code"},"client_id":{cid},"client_secret":{secret},"code":{u.Query().Get("code")},"redirect_uri":{redirect},"resource":{origin+"/mcp"},"code_verifier":{verifier}}
	tokens:=obj(t,h.exchange(v,200));if tokens["scope"]!=allScopes{t.Fatal("omitted exchange scope did not preserve consent")}
	f:=url.Values{"grant_type":{"refresh_token"},"client_id":{cid},"client_secret":{secret},"refresh_token":{tokens["refresh_token"].(string)},"resource":{origin+"/mcp"},"scope":{writeScope}}
	narrow:=obj(t,h.exchange(f,200));if narrow["scope"]!=writeScope{t.Fatal("narrowed token has wrong scope")}
	h.call(narrow["access_token"].(string),"tools/list","{}",403)
	f.Set("refresh_token",narrow["refresh_token"].(string));f.Set("scope","unknown");h.exchange(f,400)
	f.Del("scope")
	restored:=obj(t,h.exchange(f,200));if restored["scope"]!=allScopes{t.Fatal("refresh did not preserve original grant scope")}
	h.call(restored["access_token"].(string),"tools/call",`{"name":"check_connection","arguments":{}}`,200)
}

func TestOAuthClosedAuthorizationIdentifiesDedicatedListener(t *testing.T) {
	for _, name := range []string{"Google", "Devin closed", "Devin at capacity"} {
		t.Run(name, func(t *testing.T) {
			h := newHarness(t)
			isDevin := name != "Google"
			callback := redirect
			var clientID string
			if isDevin {
				h.p.devinFilesOnly, h.p.devinFilesStore = true, true
				callback = devinCallback
				raw, err := h.p.provisionDevinFiles()
				if err != nil {
					t.Fatal(err)
				}
				var data map[string]string
				if err := json.Unmarshal([]byte(raw), &data); err != nil {
					t.Fatal(err)
				}
				clientID = data["client_id"]
				if clientID == "" {
					t.Fatal("test client not provisioned")
				}
				if name == "Devin at capacity" {
					h.p.Command([]string{"open"})
					for i := 0; i < maxPending; i++ {
						h.p.pending[hash(fmt.Sprint(i))] = pending{Expires: h.p.now().Add(time.Minute)}
					}
				}
				h.req("POST", "/oauth/register", "{}", "application/json", "", 404)
			} else {
				h.p.Command([]string{"open"})
				clientID = h.register("none")["client_id"].(string)
				h.p.Command([]string{"close"})
			}
			const fakeState = "example-state-must-not-be-returned"
			query := url.Values{
				"client_id": {clientID}, "redirect_uri": {callback}, "resource": {origin + "/mcp"},
				"scope": {scope}, "response_type": {"code"}, "state": {fakeState},
				"code_challenge_method": {"S256"}, "code_challenge": {strings.Repeat("a", 43)},
			}
			before := len(h.p.pending)
			res := h.req("GET", "/oauth/authorize?"+query.Encode(), "", "", "", 429)
			got := obj(t, res)
			if got["error"] != "registration_closed" || res.Header().Get("Location") != "" ||
				res.Header().Get("Cache-Control") != "no-store" || len(h.p.pending) != before {
				t.Fatal("authorization refusal contract changed")
			}
			if !isDevin {
				if len(got) != 1 {
					t.Fatal("Google refusal response changed")
				}
				return
			}
			if got["error_description"] != "This Devin MCP endpoint is not accepting new authorization. The Google/Gemini setup window does not control it." {
				t.Fatal("dedicated endpoint refusal lacks a clear explanation")
			}
			if body := res.Body.String(); len(got) != 2 || strings.Contains(body, fakeState) || strings.Contains(body, clientID) || strings.Contains(body, callback) {
				t.Fatal("response includes unexpected fields or request data")
			}
		})
	}
}
