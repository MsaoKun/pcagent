// Package mcpprobe provides the OAuth/MCP transport shared by the isolated
// probe and the explicitly enabled pcagent server.
// OAuth flow adapted from kuraneko1/gemini-desktop-commander-mcp,
// proxy/server.py at c47a6a8496ab16252b587a8db16ce51964c2d896.
// Copyright (c) 2026 kuraneko1. MIT; see THIRD_PARTY_NOTICES.md.
package mcpprobe

import (
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"html"
	"io"
	"log"
	"mime"
	"net/http"
	"net/url"
	"regexp"
	"strings"
	"sync"
	"time"
)

const (
	scope = "mcp:read"
	writeScope = "mcp:write"
	allScopes = scope + " " + writeScope
	devinCallback = "https://api.devin.ai/mcp/oauth/callback"
	protocol = "2025-11-25"
	maxClients = 64
	maxPending = 32
	maxGrants = 32
	maxSpent = 1024
	accessTTL = time.Hour
	refreshTTL = 30*24*time.Hour
	grantTTL = 90*24*time.Hour
)

var verifierPattern = regexp.MustCompile(`^[A-Za-z0-9._~-]{43,128}$`)
var challengePattern = regexp.MustCompile(`^[A-Za-z0-9_-]{43}$`)

type client struct { Secret digest; Method, Name, Scope string; Redirects []string; Created time.Time; DevinFiles bool `json:"devin_files,omitempty"` }
type pending struct { ID, Client, Redirect, Challenge, Scope string; State string `json:"-"`; Expires time.Time; Decision string; Operations bool `json:"operations,omitempty"` }
type code struct { Client, Redirect, Challenge, Request, Scope string; Expires time.Time; Operations bool `json:"operations,omitempty"` }
type grant struct { Client, Scope, Resource string; Expires time.Time; Revoked bool; Operations bool `json:"operations,omitempty"` }
type token struct { Grant, Scope string; Expires time.Time }

// All mutable state is locked. Secrets used for lookup are hashes only.
// The standalone probe is ephemeral; Persistent supplies disk transactions.
type Probe struct {
	mu sync.Mutex
	base string
	resource string
	logger *log.Logger
	now func() time.Time
	openUntil time.Time
	closed bool
	clients map[string]client
	pending map[digest]pending
	codes map[digest]code
	grants map[string]grant
	access, refresh, spent map[digest]token
	slots chan struct{}
	tools []Tool // immutable, only configured on the integrated server
	devinProbe bool // immutable; the exact Devin callback may only enroll for check_connection
	devinFilesOnly bool // immutable; only clients provisioned by the local operator
	devinFilesStore bool // persisted mode validated against the serving configuration
}

func New(public string, out io.Writer) (*Probe,error) {
	u,err:=url.Parse(public)
	if err!=nil || u.Scheme!="https" || u.Hostname()=="" || u.User!=nil || u.RawQuery!="" || u.Fragment!="" || u.ForceQuery || (u.Path!="" && u.Path!="/") || u.RawPath!="" {
		return nil,fmt.Errorf("public-url must be an exact HTTPS origin")
	}
	base:="https://"+u.Host
	if out==nil { out=io.Discard }
	return &Probe{base:base,resource:base+"/mcp",logger:log.New(out,"",0),now:time.Now,
		clients:map[string]client{},pending:map[digest]pending{},codes:map[digest]code{},grants:map[string]grant{},
		access:map[digest]token{},refresh:map[digest]token{},spent:map[digest]token{},slots:make(chan struct{},16)},nil
}

func hash(s string) digest { return sha256.Sum256([]byte(s)) }
func random(prefix string) (string,error) { var b [32]byte; if _,err:=rand.Read(b[:]);err!=nil{return "",err};return prefix+base64.RawURLEncoding.EncodeToString(b[:]),nil }
func earlier(a,b time.Time) time.Time { if a.Before(b){return a};return b }
func (p *Probe) event(action,result,cid,request,gid string) {
	// Only server-generated identifiers and fixed event/result labels.
	// No request URL, state, authorization code, verifier or token values.
	b,_:=json.Marshal(map[string]string{"time":p.now().UTC().Format(time.RFC3339Nano),"event":action,"result":result,"client_id":cid,"request_id":request,"grant_id":gid})
	p.logger.Print(string(b))
}
func (p *Probe) prune() {
	n:=p.now()
	for k,v:=range p.pending {if !n.Before(v.Expires){delete(p.pending,k)}}
	for k,v:=range p.codes {if !n.Before(v.Expires){delete(p.codes,k)}}
	for k,v:=range p.grants {if !n.Before(v.Expires){delete(p.grants,k)}}
	for _,m:=range []map[digest]token{p.access,p.refresh,p.spent} {
		for k,v:=range m {g,ok:=p.grants[v.Grant];if !ok || g.Revoked || !n.Before(v.Expires){delete(m,k)}}
	}
	// Reclaim abandoned registrations without evicting any active grant.
	for id,c:=range p.clients {
		if c.DevinFiles || n.Before(c.Created.Add(24*time.Hour)){continue}
		used:=false
		for _,q:=range p.pending{if q.Client==id{used=true}}
		for _,q:=range p.codes{if q.Client==id{used=true}}
		for _,g:=range p.grants{if g.Client==id{used=true}}
		if !used{delete(p.clients,id)}
	}
}
func (p *Probe) Close(){p.mu.Lock();defer p.mu.Unlock();p.closed=true;p.openUntil=time.Time{}}
func (p *Probe) revoke(id string) bool {
	g,ok:=p.grants[id];if !ok{return false};g.Revoked=true;p.grants[id]=g
	p.event("revoke","ok",g.Client,"",id);p.prune();return true
}
func (p *Probe) Command(v []string) string {
	p.mu.Lock();defer p.mu.Unlock();p.prune()
	if p.closed{return "probe closed"}
	if len(v)==1 {
		switch v[0] {
		case "open":p.openUntil=p.now().Add(5*time.Minute);p.event("enrollment","open","","","");return "registration and new authorization open for 5 minutes"
		case "close":p.openUntil=time.Time{};p.event("enrollment","closed","","","");return "new enrollment closed"
		case "list":
			rows:=[]map[string]string{}
			for _,q:=range p.pending {c:=p.clients[q.Client];rows=append(rows,map[string]string{"request_id":q.ID,"client_id":q.Client,"client_name_unverified":c.Name,"redirect_uri":q.Redirect,"scope":q.Scope,"capability":c.capability(q.Operations),"decision":q.Decision,"expires":q.Expires.UTC().Format(time.RFC3339)})}
			for id,g:=range p.grants {rows=append(rows,map[string]string{"grant_id":id,"client_id":g.Client,"client_name_unverified":p.clients[g.Client].Name,"scope":g.Scope,"capability":p.clients[g.Client].capability(g.Operations),"revoked":fmt.Sprint(g.Revoked),"expires":g.Expires.UTC().Format(time.RFC3339)})}
			b,_:=json.Marshal(rows);return string(b)
		}
	}
	if len(v)==2 {
		switch v[0] {
		case "approve","deny":
			for k,q:=range p.pending {if q.ID==v[1] && q.Decision=="" {q.Decision=v[0];p.pending[k]=q;p.event("consent",v[0],q.Client,q.ID,"");return "decision recorded for "+q.ID}}
			return "no such undecided request"
		case "revoke":if p.revoke(v[1]){return "grant revoked"};return "unknown grant"
		}
	}
	return "commands: open, close, list, approve ID, deny ID, revoke ID, quit"
}
func writeJSON(w http.ResponseWriter,status int,v any) {
	w.Header().Set("Content-Type","application/json")
	w.WriteHeader(status);_ = json.NewEncoder(w).Encode(v)
}
func fail(w http.ResponseWriter,status int,kind string){writeJSON(w,status,map[string]string{"error":kind})}
func (p *Probe) unauthorized(w http.ResponseWriter) {
	w.Header().Set("WWW-Authenticate",`Bearer resource_metadata="`+p.base+`/.well-known/oauth-protected-resource/mcp", error="invalid_token"`)
	fail(w,401,"invalid_token")
}
func method(w http.ResponseWriter,allow string){w.Header().Set("Allow",allow);fail(w,405,"method_not_allowed")}
func (p *Probe) ServeHTTP(w http.ResponseWriter,r *http.Request) {
	w.Header().Set("Cache-Control","no-store")
	w.Header().Set("Pragma","no-cache")
	w.Header().Set("Referrer-Policy","no-referrer")
	w.Header().Set("X-Content-Type-Options","nosniff")
	w.Header().Set("X-Frame-Options","DENY")
	w.Header().Set("Content-Security-Policy","default-src 'none'; base-uri 'none'; frame-ancestors 'none'; form-action 'none'")
	// Set CORS headers before dispatch, including for OAuth and MCP errors.
	// Origin is not authentication: all actual requests still need their
	// normal enrollment, client, consent, PKCE or bearer checks.
	if !p.browserRequest(w,r){return}
	select {case p.slots<-struct{}{}:defer func(){<-p.slots}();default:fail(w,503,"busy");return}
	if len(r.URL.RawQuery)>8192{fail(w,400,"invalid_request");return}
	r.Body=http.MaxBytesReader(w,r.Body,p.bodyLimit(r.URL.Path))
	p.mu.Lock();defer p.mu.Unlock()
	if p.closed{fail(w,503,"closed");return}
	p.prune()
	switch r.URL.Path {
	// PR 1 compatibility experiment: match upstream Discovery metadata.
	// Keep the live-tested Discovery contract. Consent and each tool
	// enforce the actual scope and capability separately.
	case "/.well-known/oauth-protected-resource","/.well-known/oauth-protected-resource/mcp":
		if r.Method!="GET"{method(w,"GET");return}
		p.event("resource_metadata","ok","","","")
		writeJSON(w,200,map[string]any{"resource":p.resource,"authorization_servers":[]string{p.base},"scopes_supported":[]string{scope,writeScope},"bearer_methods_supported":[]string{"header"}})
	case "/.well-known/oauth-authorization-server":
		if r.Method!="GET"{method(w,"GET");return}
		p.event("authorization_metadata","ok","","","")
		metadata:=map[string]any{"issuer":p.base,"authorization_endpoint":p.base+"/oauth/authorize","token_endpoint":p.base+"/oauth/token","response_types_supported":[]string{"code"},"grant_types_supported":[]string{"authorization_code","refresh_token"},"code_challenge_methods_supported":[]string{"S256"},"token_endpoint_auth_methods_supported":[]string{"client_secret_basic","client_secret_post","none"},"scopes_supported":[]string{scope,writeScope}}
		if p.devinFilesOnly {
			metadata["token_endpoint_auth_methods_supported"]=[]string{"none"}
		}else{
			metadata["registration_endpoint"]=p.base+"/oauth/register"
		}
		writeJSON(w,200,metadata)
	case "/oauth/register":
		if p.devinFilesOnly {fail(w,404,"not_found");return}
		if r.Method!="POST"{method(w,"POST");return};p.register(w,r)
	case "/oauth/authorize":
		if r.Method!="GET"{method(w,"GET");return};p.authorize(w,r)
	case "/oauth/token","/oauth/revoke":
		if r.Method!="POST"{method(w,"POST");return};p.tokenEndpoint(w,r)
	case "/mcp":
		p.mcp(w,r)
	default:
		if strings.HasPrefix(r.URL.Path,"/oauth/wait/") && r.Method=="GET" {p.wait(w,strings.TrimPrefix(r.URL.Path,"/oauth/wait/"));return}
		fail(w,404,"not_found")
	}
}

// Adapted from upstream _valid_redirect/_redirect_trusted. The probe is
// intentionally limited to the documented Google callback host/path patterns.
func validGoogleRedirect(raw string) bool {
	if len(raw)>2048 || strings.ContainsAny(raw,"\\#\r\n\t "){return false}
	u,err:=url.Parse(raw)
	if err!=nil || u.Scheme!="https" || u.User!=nil || u.Port()!="" || u.Fragment!="" || u.RawPath!="" || u.RawQuery!="" || u.ForceQuery{return false}
	switch u.Host {case "oauth-redirect.googleusercontent.com","oauth-redirect-sandbox.googleusercontent.com","oauth-redirect-test.googleusercontent.com":default:return false}
	return (strings.HasPrefix(u.Path,"/r/") || strings.HasPrefix(u.Path,"/a/")) && len(u.Path)>3
}
// A callback binds the client integration, not the identity of its user.
func (c client) isDevinProbe() bool {
	return len(c.Redirects) == 1 && c.Redirects[0] == devinCallback
}

// The store can be read with the opt-in disabled. It still rejects mixed
// redirect sets, and unrecognized callbacks never pass as Google clients.
func (c client) validRedirectSet() bool {
	if c.isDevinProbe() {
		return true
	}
	for _, redirect := range c.Redirects {
		if !validGoogleRedirect(redirect) {
			return false
		}
	}
	return len(c.Redirects) != 0
}

func (p *Probe) clientEnabled(c client) bool {
	if p.devinFilesOnly {
		return c.DevinFiles && c.isDevinProbe()
	}
	return !c.DevinFiles && (!c.isDevinProbe() || p.devinProbe)
}
func (c client) capability(operations bool) string {
	if c.DevinFiles && operations {
		return "pcagent file operations only: list directories, read and write files; no delete, commands or jobs"
	}
	return capabilityLabel(operations)
}
func (c client) validOperations(operations bool) bool {
	if !c.isDevinProbe() {
		return !c.DevinFiles
	}
	return operations == c.DevinFiles
}
func (p *Probe) provisionDevinFiles() (string,error) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if !p.devinFilesStore{return "",fmt.Errorf("provision requires an isolated Devin files store")}
	p.prune()
	for _,c:=range p.clients{
		if c.DevinFiles{return "",fmt.Errorf("a Devin file client is already provisioned")}
	}
	if len(p.clients)>=maxClients{return "",fmt.Errorf("OAuth client store is full")}
	id,err:=random("cli_")
	if err!=nil{return "",err}
	p.clients[id]=client{Method:"none",Name:"Devin files (local enrollment)",Scope:allScopes,Redirects:[]string{devinCallback},Created:p.now(),DevinFiles:true}
	p.event("local_devin_files","provisioned",id,"","")
	b,err:=json.Marshal(map[string]string{"client_id":id,"redirect_uri":devinCallback,"scope":allScopes})
	return string(b),err
}

func mediaType(r *http.Request,expected string) bool {m,_,e:=mime.ParseMediaType(r.Header.Get("Content-Type"));return e==nil && m==expected}
func decode(r *http.Request,v any) bool {
	if !mediaType(r,"application/json"){return false}
	d:=json.NewDecoder(r.Body);if d.Decode(v)!=nil{return false};var extra any;return d.Decode(&extra)==io.EOF
}
func (p *Probe) register(w http.ResponseWriter,r *http.Request) {
	if !p.now().Before(p.openUntil) || len(p.clients)>=maxClients{p.event("register","closed_or_full","","","");fail(w,429,"registration_closed");return}
	var req struct{ Redirects []string `json:"redirect_uris"`; Name string `json:"client_name"`; Method string `json:"token_endpoint_auth_method"`; Grants []string `json:"grant_types"`; Responses []string `json:"response_types"`; Scope string `json:"scope"` }
	if !decode(r,&req) || len(req.Redirects)==0 || len(req.Redirects)>6 || len(req.Name)>120{p.event("register","invalid_client_metadata","","","");fail(w,400,"invalid_client_metadata");return}
	c:=client{Redirects:req.Redirects,Name:req.Name}
	if !c.validRedirectSet() || !p.clientEnabled(c) {
		p.event("register","redirect_rejected","","","");fail(w,400,"invalid_redirect_uri");return
	}
	for _,g:=range req.Grants{if g!="authorization_code" && g!="refresh_token"{fail(w,400,"invalid_client_metadata");return}}
	for _,v:=range req.Responses{if v!="code"{fail(w,400,"invalid_client_metadata");return}}
	if req.Method==""{req.Method="client_secret_basic"}
	if req.Method!="client_secret_basic" && req.Method!="client_secret_post" && req.Method!="none"{fail(w,400,"invalid_client_metadata");return}
	defaultScope:=allScopes
	if c.isDevinProbe(){defaultScope=scope}
	registeredScope,ok:=normalizeScope(req.Scope,defaultScope)
	if !ok || (c.isDevinProbe() && registeredScope!=scope){p.event("register","invalid_scope","","","");fail(w,400,"invalid_client_metadata");return}
	id,err:=random("cli_");if err!=nil{fail(w,500,"server_error");return}
	c.Method,c.Scope,c.Created=req.Method,registeredScope,p.now()
	res:=map[string]any{"client_id":id,"client_id_issued_at":p.now().Unix(),"redirect_uris":req.Redirects,"token_endpoint_auth_method":req.Method,"grant_types":[]string{"authorization_code","refresh_token"},"response_types":[]string{"code"},"scope":registeredScope}
	if req.Method!="none"{secret,err:=random("cs_");if err!=nil{fail(w,500,"server_error");return};c.Secret=hash(secret);res["client_secret"]=secret;res["client_secret_expires_at"]=0}
	p.clients[id]=c;p.event("register","ok",id,"","");writeJSON(w,201,res)
}
func one(v url.Values) bool { for _,a:=range v{if len(a)!=1{return false}};return true }
func contains(a []string,s string) bool {for _,v:=range a{if v==s{return true}};return false}
// OAuth scope is a case-sensitive, space-delimited set. Return a stable
// ordering; reject unknown names, duplicate names and malformed separators.
// Omission uses the explicitly chosen default of the caller.
func normalizeScope(raw, fallback string) (string,bool) {
	if raw==""{raw=fallback}
	read,write:=false,false
	for _,s:=range strings.Split(raw," "){
		switch s {
		case scope:if read{return "",false};read=true
		case writeScope:if write{return "",false};write=true
		default:return "",false
		}
	}
	if read && write{return allScopes,true}
	if read{return scope,true}
	if write{return writeScope,true}
	return "",false
}
func scopeSubset(requested,approved string) bool {
	if requested==""{return false}
	for _,s:=range strings.Split(requested," "){
		if !contains(strings.Split(approved," "),s){return false}
	}
	return true
}
func (p *Probe) authorize(w http.ResponseWriter,r *http.Request) {
	q,err:=url.ParseQuery(r.URL.RawQuery)
	if err!=nil || !one(q){fail(w,400,"invalid_request");return}
	cid:=q.Get("client_id");c,ok:=p.clients[cid]
	if !ok || !p.clientEnabled(c){p.event("authorize","unknown_client","","","");fail(w,400,"invalid_client");return}
	if !contains(c.Redirects,q.Get("redirect_uri")) || !c.validRedirectSet(){p.event("authorize","redirect_rejected",cid,"","");fail(w,400,"invalid_request");return}
	if q.Get("resource")!=p.resource {p.event("authorize","resource_mismatch",cid,"","");fail(w,400,"invalid_target");return}
	requested,ok:=normalizeScope(q.Get("scope"),scope)
	if !ok || !scopeSubset(requested,c.Scope){p.event("authorize","invalid_scope",cid,"","");fail(w,400,"invalid_scope");return}
	if q.Get("response_type")!="code" || q.Get("code_challenge_method")!="S256" || !challengePattern.MatchString(q.Get("code_challenge")) || q.Get("state")=="" || len(q.Get("state"))>2048 {
		p.event("authorize","invalid_parameters",cid,"","");fail(w,400,"invalid_request");return
	}
	if !p.now().Before(p.openUntil) || len(p.pending)>=maxPending{
		p.event("authorize","closed_or_full",cid,"","")
		if p.devinFilesOnly {
			// Keep the status/error code stable for clients. Human-readable text
			// is fixed: do not reflect request fields or disclose which guard fired.
			writeJSON(w,429,map[string]string{
				"error":"registration_closed",
				"error_description":"This Devin MCP endpoint is not accepting new authorization. The Google/Gemini setup window does not control it.",
			})
		}else{
			fail(w,429,"registration_closed")
		}
		return
	}
	ticket,err:=random("wait_");if err!=nil{fail(w,500,"server_error");return}
	id,err:=random("req_");if err!=nil{fail(w,500,"server_error");return}
	p.pending[hash(ticket)]=pending{ID:id,Client:cid,Redirect:q.Get("redirect_uri"),State:q.Get("state"),Challenge:q.Get("code_challenge"),Scope:requested,Expires:p.now().Add(5*time.Minute),Operations:len(p.tools)>0 && (!c.isDevinProbe() || c.DevinFiles)}
	p.event("authorize","pending",cid,id,"")
	http.Redirect(w,r,"/oauth/wait/"+ticket,http.StatusSeeOther)
}
func (p *Probe) wait(w http.ResponseWriter,ticket string) {
	key:=hash(ticket);q,ok:=p.pending[key]
	c,known:=p.clients[q.Client]
	if !ok || !known || !p.clientEnabled(c){fail(w,410,"request_expired");return}
	if q.Decision==""{
		w.Header().Set("Content-Type","text/html; charset=utf-8")
		fmt.Fprintf(w,`<!doctype html><html><head><meta charset="utf-8"><meta http-equiv="refresh" content="2"><title>pcagent approval</title></head><body><h1>Waiting for local approval</h1><p>Confirm this request ID in the pcagent local console:</p><p>%s</p><p>Requested scope: %s</p><p>%s</p><p>No credentials are entered on this page.</p></body></html>`,html.EscapeString(q.ID),html.EscapeString(q.Scope),html.EscapeString(c.capability(q.Operations)));return
	}
	dest,_:=url.Parse(q.Redirect)
	values:=dest.Query();values.Set("state",q.State)
	if q.Decision=="deny"{values.Set("error","access_denied")}else{
		if len(p.codes)>=maxPending{fail(w,503,"busy");return}
		raw,err:=random("code_");if err!=nil{fail(w,500,"server_error");return}
		p.codes[hash(raw)]=code{Client:q.Client,Redirect:q.Redirect,Challenge:q.Challenge,Request:q.ID,Scope:q.Scope,Expires:p.now().Add(2*time.Minute),Operations:q.Operations}
		values.Set("code",raw)
	}
	delete(p.pending,key);dest.RawQuery=values.Encode()
	p.event("callback_redirect",q.Decision,q.Client,q.ID,"")
	// No form submission, replay, or manually copied callback URL.
	w.Header().Set("Location",dest.String());w.WriteHeader(http.StatusFound)
}
func (p *Probe) clientAuth(r *http.Request,v url.Values)(string,bool) {
	id:=v.Get("client_id");secret:=v.Get("client_secret");method:="client_secret_post"
	if r.Header.Get("Authorization")!=""{
		var ok bool;id,secret,ok=r.BasicAuth();if !ok || v.Has("client_secret") || (v.Has("client_id") && v.Get("client_id")!=id){return "",false}
		// OAuth client authentication uses form-encoded Basic credentials.
		var e error;id,e=url.QueryUnescape(id);if e!=nil{return "",false};secret,e=url.QueryUnescape(secret);if e!=nil{return "",false}
		method="client_secret_basic"
	}
	c,ok:=p.clients[id];if !ok{return "",false}
	if c.Method=="none"{return id,secret=="" && r.Header.Get("Authorization")==""}
	h:=hash(secret);return id,method==c.Method && secret!="" && subtle.ConstantTimeCompare(h[:],c.Secret[:])==1
}
func (p *Probe) tokenEndpoint(w http.ResponseWriter,r *http.Request) {
	if r.URL.RawQuery!="" || !mediaType(r,"application/x-www-form-urlencoded"){fail(w,400,"invalid_request");return}
	b,e:=io.ReadAll(r.Body);if e!=nil{fail(w,400,"invalid_request");return}
	v,e:=url.ParseQuery(string(b));if e!=nil || !one(v){fail(w,400,"invalid_request");return}
	cid,ok:=p.clientAuth(r,v)
	if !ok{p.event("token","invalid_client",cid,"","");fail(w,401,"invalid_client");return}
	if r.URL.Path=="/oauth/revoke"{
		k:=hash(v.Get("token"));for _,m:=range []map[digest]token{p.access,p.refresh,p.spent}{if t,ok:=m[k];ok && p.grants[t.Grant].Client==cid{p.revoke(t.Grant);break}}
		w.WriteHeader(200);return
	}
	if !p.clientEnabled(p.clients[cid]){
		p.event("token","invalid_client",cid,"","");fail(w,401,"invalid_client");return
	}
	// Refresh is bound to exactly one resource by its grant. Omission is
	// permitted only for refresh; an explicitly supplied value must match.
	if (v.Get("grant_type")!="refresh_token" || v.Has("resource")) && v.Get("resource")!=p.resource{p.event("token","resource_mismatch",cid,"","");fail(w,400,"invalid_target");return}
	switch v.Get("grant_type"){
	case "authorization_code":
		k:=hash(v.Get("code"));c,ok:=p.codes[k]
		if !ok || c.Client!=cid || c.Redirect!=v.Get("redirect_uri"){p.event("token","invalid_code",cid,"","");fail(w,400,"invalid_grant");return}
		verify:=v.Get("code_verifier");h:=hash(verify)
		if !verifierPattern.MatchString(verify) || subtle.ConstantTimeCompare([]byte(base64.RawURLEncoding.EncodeToString(h[:])),[]byte(c.Challenge))!=1{p.event("token","pkce_rejected",cid,c.Request,"");fail(w,400,"invalid_grant");return}
		issuedScope,ok:=normalizeScope(v.Get("scope"),c.Scope)
		if !ok || !scopeSubset(issuedScope,c.Scope){p.event("token","invalid_scope",cid,c.Request,"");fail(w,400,"invalid_scope");return}
		if len(p.grants)>=maxGrants{fail(w,503,"busy");return}
		gid,e:=random("grant_");if e!=nil{fail(w,500,"server_error");return}
		g:=grant{Client:cid,Scope:issuedScope,Resource:p.resource,Expires:p.now().Add(grantTTL),Operations:c.Operations}
		at,rt,e:=p.newTokens(gid,g,issuedScope);if e!=nil{fail(w,500,"server_error");return}
		p.grants[gid]=g;delete(p.codes,k);p.event("token","code_exchanged",cid,c.Request,gid);p.tokenResponse(w,at,rt,g,issuedScope)
	case "refresh_token":
		k:=hash(v.Get("refresh_token"))
		if old,ok:=p.spent[k];ok && p.grants[old.Grant].Client==cid && p.grants[old.Grant].Resource==p.resource{p.event("refresh","reuse_detected",cid,"",old.Grant);p.revoke(old.Grant);fail(w,400,"invalid_grant");return}
		t,ok:=p.refresh[k];g,valid:=p.grants[t.Grant]
		if !ok || !valid || g.Revoked || g.Client!=cid || g.Resource!=p.resource{p.event("refresh","invalid_grant",cid,"","");fail(w,400,"invalid_grant");return}
		issuedScope,ok:=normalizeScope(v.Get("scope"),t.Scope)
		if !ok || !scopeSubset(issuedScope,t.Scope) || !scopeSubset(issuedScope,g.Scope){p.event("refresh","invalid_scope",cid,"",t.Grant);fail(w,400,"invalid_scope");return}
		if len(p.spent)>=maxSpent{p.event("refresh","rotation_limit",cid,"",t.Grant);p.revoke(t.Grant);fail(w,400,"invalid_grant");return}
		// Invalidate the preceding access token as well, keeping bounded state.
		at,rt,e:=p.newTokens(t.Grant,g,issuedScope);if e!=nil{fail(w,500,"server_error");return}
		for k2,a:=range p.access{if a.Grant==t.Grant && k2!=hash(at){delete(p.access,k2)}}
		delete(p.refresh,k);p.spent[k]=token{Grant:t.Grant,Expires:g.Expires}
		p.event("refresh","rotated",cid,"",t.Grant);p.tokenResponse(w,at,rt,g,issuedScope)
	default:fail(w,400,"unsupported_grant_type")
	}
}
func (p *Probe) newTokens(gid string,g grant,accessScope string)(string,string,error) {
	at,e:=random("at_");if e!=nil{return "","",e};rt,e:=random("rt_");if e!=nil{return "","",e}
	p.access[hash(at)]=token{Grant:gid,Scope:accessScope,Expires:earlier(g.Expires,p.now().Add(accessTTL))}
	p.refresh[hash(rt)]=token{Grant:gid,Scope:g.Scope,Expires:earlier(g.Expires,p.now().Add(refreshTTL))}
	return at,rt,nil
}
func (p *Probe) tokenResponse(w http.ResponseWriter,at,rt string,g grant,accessScope string) {
	seconds:=int(earlier(g.Expires,p.now().Add(accessTTL)).Sub(p.now()).Seconds())
	writeJSON(w,200,map[string]any{"access_token":at,"token_type":"Bearer","expires_in":seconds,"refresh_token":rt,"scope":accessScope})
}
