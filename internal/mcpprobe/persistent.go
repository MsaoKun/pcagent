package mcpprobe

import (
	"bytes"
	"context"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

// digest serializes hashes, never the original secret, as canonical hex.
type digest [32]byte
func (d digest) MarshalText() ([]byte,error) { return []byte(hex.EncodeToString(d[:])),nil }
func (d *digest) UnmarshalText(b []byte) error {
	if len(b)!=64 || string(b)!=strings.ToLower(string(b)){return errors.New("invalid digest")}
	_,err:=hex.Decode(d[:],b);return err
}

const maxStoreBytes = 4<<20
type diskState struct {
	Version int `json:"version"`
	Resource string `json:"resource"`
	OpenUntil time.Time `json:"enrollment_until"`
	Clients map[string]client `json:"clients"`
	Pending map[digest]pending `json:"pending"`
	Codes map[digest]code `json:"codes"`
	Grants map[string]grant `json:"grants"`
	Access map[digest]token `json:"access"`
	Refresh map[digest]token `json:"refresh"`
	Spent map[digest]token `json:"spent_refresh"`
	DevinFilesOnly bool `json:"devin_files_only,omitempty"`
}

func (p *Probe) snapshot() diskState {
	return diskState{1,p.resource,p.openUntil,p.clients,p.pending,p.codes,p.grants,p.access,p.refresh,p.spent,p.devinFilesStore}
}
func (p *Probe) restore(s diskState) {
	p.openUntil=s.OpenUntil;p.clients=s.Clients;p.pending=s.Pending;p.codes=s.Codes;p.grants=s.Grants;p.access=s.Access;p.refresh=s.Refresh;p.spent=s.Spent;p.devinFilesStore=s.DevinFilesOnly
}
func (s diskState) validate(resource string) error {
	bad:=errors.New("invalid OAuth store schema or resource")
	if s.Version!=1 || s.Resource!=resource || s.Clients==nil || s.Pending==nil || s.Codes==nil || s.Grants==nil || s.Access==nil || s.Refresh==nil || s.Spent==nil{return bad}
	if len(s.Clients)>maxClients || len(s.Pending)>maxPending || len(s.Codes)>maxPending || len(s.Grants)>maxGrants || len(s.Access)>maxGrants || len(s.Refresh)>maxGrants || len(s.Spent)>maxSpent{return bad}
	validScope:=func(v string)bool{n,ok:=normalizeScope(v,"");return ok && n==v}
	devinFilesClients:=0
	for id,c:=range s.Clients {
		if !strings.HasPrefix(id,"cli_") || !validScope(c.Scope) || c.Created.IsZero() || len(c.Redirects)<1 || len(c.Redirects)>6 || len(c.Name)>120{return bad}
		if c.Method!="none" && c.Method!="client_secret_basic" && c.Method!="client_secret_post"{return bad}
		if (c.Method=="none")!=(c.Secret==digest{}){return bad}
		if !c.validRedirectSet(){return bad}
		if c.DevinFiles {
			devinFilesClients++
			if !s.DevinFilesOnly || devinFilesClients>1 || !c.isDevinProbe() || c.Scope!=allScopes || c.Method!="none"{return bad}
		}else if s.DevinFilesOnly || (c.isDevinProbe() && c.Scope!=scope){return bad}
	}
	validBinding:=func(id,redirect,scope string,operations bool)bool{c,ok:=s.Clients[id];return ok && contains(c.Redirects,redirect) && validScope(scope) && scopeSubset(scope,c.Scope) && c.validOperations(operations)}
	for k,q:=range s.Pending{
		if k==(digest{}) || !strings.HasPrefix(q.ID,"req_") || !validBinding(q.Client,q.Redirect,q.Scope,q.Operations) || !challengePattern.MatchString(q.Challenge) || q.Expires.IsZero() || (q.Decision!="" && q.Decision!="approve" && q.Decision!="deny"){return bad}
	}
	for k,c:=range s.Codes{
		if k==(digest{}) || !validBinding(c.Client,c.Redirect,c.Scope,c.Operations) || !challengePattern.MatchString(c.Challenge) || c.Expires.IsZero(){return bad}
	}
	for id,g:=range s.Grants{
		c,ok:=s.Clients[g.Client]
		if !strings.HasPrefix(id,"grant_") || !ok || g.Resource!=resource || !validScope(g.Scope) || !scopeSubset(g.Scope,c.Scope) || !c.validOperations(g.Operations) || g.Expires.IsZero(){return bad}
	}
	for _,m:=range []map[digest]token{s.Access,s.Refresh}{
		for k,t:=range m{
			g,ok:=s.Grants[t.Grant]
			if k==(digest{}) || !ok || g.Revoked || !validScope(t.Scope) || !scopeSubset(t.Scope,g.Scope) || t.Expires.IsZero() || t.Expires.After(g.Expires){return bad}
		}
	}
	for k,t:=range s.Spent{g,ok:=s.Grants[t.Grant];if k==(digest{}) || !ok || g.Revoked || !t.Expires.Equal(g.Expires){return bad}}
	return nil
}

// Persistent adapts the tested protocol implementation. Every state
// transaction rereads the same local store;
// admin and HTTP therefore observe revocation across process boundaries.
type Persistent struct {
	p *Probe
	path string
	mu sync.Mutex
	slots chan struct{}
	closed atomic.Bool
	serverUnlock func()
	invoke func(*http.Request, Invocation) Result
	// Optional write hook is private; tests inject a failed commit before an HTTP response.
	writeState func([]byte) error
	// Browser state is deliberately absent from oauth.json. Only the
	// running server can finish a pending consent; restart clears it.
	browserState map[digest]string
}

func persistent(public,dir string) (*Persistent,error) {
	p,err:=New(public,io.Discard);if err!=nil{return nil,err}
	abs,err:=filepath.Abs(dir);if err!=nil{return nil,err}
	// Reject a link/reparse point at the chosen data directory itself.
	// Canonicalize trusted parent directories and Windows long/short path
	// aliases; string inequality alone does not indicate a symbolic link.
	leaf,err:=os.Lstat(abs);if err!=nil{return nil,err}
	if !leaf.IsDir() || leaf.Mode()&os.ModeSymlink!=0{return nil,errors.New("OAuth data directory must be a real directory")}
	resolved,err:=filepath.EvalSymlinks(abs);if err!=nil{return nil,err}
	info,err:=os.Stat(resolved);if err!=nil{return nil,err}
	if !info.IsDir() || !os.SameFile(leaf,info) || (runtime.GOOS!="windows" && info.Mode().Perm()&0077!=0){return nil,errors.New("OAuth data directory must be private")}
	s:=&Persistent{p:p,path:filepath.Join(resolved,"oauth.json"),slots:make(chan struct{},16),browserState:map[digest]string{}}
	s.writeState=s.save
	return s,nil
}
func (s *Persistent) lock() (func(),error) {
	// Briefly wait for local GUI polling and browser requests to serialize.
	// Fail closed on persistent contention; never steal or remove a lock.
	deadline:=time.Now().Add(500*time.Millisecond)
	for {
		unlock,err:=lockFile(s.path+".lock")
		if err==nil{return unlock,nil}
		if !time.Now().Before(deadline){return nil,errors.New("OAuth store busy or lock unavailable")}
		time.Sleep(25*time.Millisecond)
	}
}
func (s *Persistent) load(allowCreate bool) (diskState,error) {
	var state diskState
	info,err:=os.Lstat(s.path)
	if os.IsNotExist(err) && allowCreate{return s.p.snapshot(),nil}
	if err!=nil{return state,err}
	if !info.Mode().IsRegular() || info.Size()>maxStoreBytes || (runtime.GOOS!="windows" && info.Mode().Perm()&0077!=0){return state,errors.New("unsafe OAuth state file")}
	b,err:=os.ReadFile(s.path);if err!=nil{return state,err}
	if len(b)>maxStoreBytes{return state,errors.New("OAuth store too large")}
	d:=json.NewDecoder(bytes.NewReader(b));d.DisallowUnknownFields()
	if err=d.Decode(&state);err!=nil{return state,errors.New("corrupt OAuth state")}
	var extra any;if d.Decode(&extra)!=io.EOF{return state,errors.New("corrupt OAuth state")}
	return state,state.validate(s.p.resource)
}
func (s *Persistent) save(b []byte) error {
	if len(b)>maxStoreBytes{return errors.New("OAuth store too large")}
	// Same-directory temp + flush + replacement, like the existing credential
	// store. Unique temp files avoid following a pre-existing .tmp symlink.
	f,err:=os.CreateTemp(filepath.Dir(s.path),"oauth-*.tmp");if err!=nil{return err}
	defer os.Remove(f.Name())
	if _,err=f.Write(b);err!=nil{_ = f.Close();return err}
	if err=f.Sync();err!=nil{_ = f.Close();return err}
	if err=f.Close();err!=nil{return err}
	return os.Rename(f.Name(),s.path)
}
func (s *Persistent) audit(b []byte) {
	for _,line:=range bytes.Split(b,[]byte{'\n'}){
		if len(line)==0{continue}
		var row map[string]string
		if json.Unmarshal(line,&row)!=nil{continue}
		row["method"]="OAUTH"
		if strings.HasPrefix(row["event"],"mcp"){row["method"]="MCP"}
		row["path"]=row["event"] // fixed event label, never a URL/query
		data,err:=json.Marshal(row);if err!=nil{continue}
		f,err:=os.OpenFile(filepath.Join(filepath.Dir(s.path),"audit.jsonl"),os.O_CREATE|os.O_APPEND|os.O_WRONLY,0600)
		if err==nil{_,err=f.Write(append(data,'\n'));_ = f.Close()}
		if err!=nil{log.Print("MCP audit append failed")}
	}
}

// Run a transaction while holding both the in-process and filesystem locks.
// Commit before releasing any HTTP response containing newly issued secrets.
func (s *Persistent) transact(allowCreate,server bool,fn func()) error {
	s.mu.Lock();defer s.mu.Unlock()
	if s.closed.Load(){return errors.New("MCP closed")}
	unlock,err:=s.lock();if err!=nil{return err};defer unlock()
	state,err:=s.load(allowCreate);if err!=nil{return err}
	if (allowCreate || server) && state.DevinFilesOnly!=s.p.devinFilesOnly {
		return errors.New("OAuth store mode does not match the listener")
	}
	before,err:=json.Marshal(state);if err!=nil{return err}
	s.p.restore(state)
	if server {
		for k,q:=range s.p.pending {
			if v,ok:=s.browserState[k];ok{q.State=v;s.p.pending[k]=q}else{delete(s.p.pending,k)}
		}
	}
	var events bytes.Buffer
	s.p.logger=log.New(&events,"",0)
	defer func(){s.p.logger=log.New(io.Discard,"",0)}()
	fn()
	next:=s.p.snapshot()
	if err=next.validate(s.p.resource);err!=nil{return err}
	after,err:=json.Marshal(next);if err!=nil{return err}
	if allowCreate || !bytes.Equal(before,after){if err=s.writeState(after);err!=nil{return err}}
	if server{
		s.browserState=map[digest]string{}
		for k,q:=range s.p.pending{s.browserState[k]=q.State}
	}
	s.audit(events.Bytes())
	return nil
}

// NewPersistent initializes or loads an origin-bound store and invalidates
// unfinished browser transactions, but retains grants and refresh history.
func NewPersistent(public,dir string)(*Persistent,error){
	return newPersistent(public,dir,false)
}
func newPersistent(public,dir string,devinFilesOnly bool)(*Persistent,error){
	s,err:=persistent(public,dir);if err!=nil{return nil,err}
	s.p.devinFilesOnly=devinFilesOnly
	s.p.devinFilesStore=devinFilesOnly
	// Only one live HTTP server may own in-memory browser state for a store.
	s.serverUnlock,err=lockFile(s.path+".server.lock")
	if err!=nil{return nil,errors.New("OAuth server already running or lock unavailable")}
	err=s.transact(true,false,func(){
		s.p.openUntil=time.Time{}
		s.p.pending=map[digest]pending{}
		s.p.codes=map[digest]code{}
		s.p.prune()
	})
	if err!=nil{s.Close();return nil,err};return s,nil
}
// NewPersistentWithTools enables an explicit, immutable tool catalog. Older
// probe-only grants still cannot access the catalog; new consent is required.
func NewPersistentWithTools(public,dir string,tools []Tool,invoke func(*http.Request,Invocation) Result,devinProbe,devinFilesOnly bool)(*Persistent,error){
	if len(tools)==0 || invoke==nil{return nil,errors.New("missing operation catalog")}
	seen:=map[string]bool{"check_connection":true}
	for _,tool:=range tools{
		normalized,ok:=normalizeScope(tool.RequiredScope,"")
		if tool.Name=="" || seen[tool.Name] || !ok || normalized!=tool.RequiredScope{return nil,errors.New("invalid operation catalog")}
		seen[tool.Name]=true
	}
	s,err:=newPersistent(public,dir,devinFilesOnly);if err!=nil{return nil,err}
	s.p.tools=append([]Tool(nil),tools...)
	s.p.devinProbe=devinProbe
	s.invoke=invoke
	return s,nil
}
func (s *Persistent) Close(){
	if s.closed.Swap(true){return}
	s.mu.Lock();defer s.mu.Unlock()
	if s.serverUnlock!=nil{s.serverUnlock();s.serverUnlock=nil}
}

// AdminPersistent is local-only; it does not create a missing store, start a
// server or publish an HTTP management route. IDs are non-secret identifiers.
func AdminPersistent(public, dir string, args []string) (string, error) {
	return AdminPersistentForMode(public, dir, "", args)
}

// AdminPersistentForMode binds an operation to the existing store's mode under
// the same lock as the operation. The GUI never manages an unverified store.
func AdminPersistentForMode(public, dir, mode string, args []string) (string, error) {
	if mode != "" && mode != "devin-files" {
		return "", errors.New("unknown required OAuth store mode")
	}
	if !((len(args) == 1 && contains([]string{"open", "close", "list", "provision-devin-files", "status"}, args[0])) || (len(args) == 2 && contains([]string{"approve", "deny", "revoke"}, args[0]))) || (args[0] == "status" && mode != "devin-files") {
		return "", errors.New("usage: admin mcp --public-url HTTPS_ORIGIN [--data-dir DIR] [--require-mode devin-files] open|close|list|status|provision-devin-files|approve ID|deny ID|revoke ID")
	}
	s, err := persistent(public, dir)
	if err != nil {
		return "", err
	}
	var result string
	var actionErr error
	err = s.transact(false, false, func() {
		if mode == "devin-files" && !s.p.devinFilesStore {
			actionErr = errors.New("OAuth store is not a dedicated Devin files store")
			return
		}
		switch args[0] {
		case "status":
			clientID := ""
			for id, c := range s.p.clients {
				if c.DevinFiles {
					clientID = id
				}
			}
			active := 0
			now := s.p.now()
			for _, q := range s.p.pending {
				if now.Before(q.Expires) {
					active++
				}
			}
			// No pending request, tokens, digests, paths or secret content.
			enrollment := "closed"
			if now.Before(s.p.openUntil) {
				enrollment = "accepting"
				if active >= maxPending {
					enrollment = "full"
				}
			}
			data, e := json.Marshal(map[string]any{
				"mode": mode, "origin": s.p.base, "client_id": clientID,
				"accepting": enrollment == "accepting", "enrollment": enrollment,
			})
			result, actionErr = string(data), e
		case "provision-devin-files":
			result, actionErr = s.p.provisionDevinFiles()
		default:
			result = s.p.Command(args)
		}
	})
	if err != nil {
		return "", err
	}
	if actionErr != nil {
		return "", actionErr
	}
	if result == "unknown grant" || result == "no such undecided request" {
		return "", errors.New(result)
	}
	return result, nil
}

type bufferedResponse struct { header http.Header; status int; body bytes.Buffer }
func (b *bufferedResponse) Header()http.Header{return b.header}
func (b *bufferedResponse) WriteHeader(n int){if b.status==0{b.status=n}}
func (b *bufferedResponse) Write(v []byte)(int,error){if b.status==0{b.status=200};return b.body.Write(v)}
func (s *Persistent) ServeHTTP(w http.ResponseWriter,r *http.Request){
	if s.closed.Load(){fail(w,503,"closed");return}
	select{case s.slots<-struct{}{}:defer func(){<-s.slots}();default:fail(w,503,"busy");return}
	// Never hold the store lock while an untrusted peer streams a request.
	rc:=http.NewResponseController(w)
	_ = rc.SetReadDeadline(time.Now().Add(10*time.Second))
	defer rc.SetReadDeadline(time.Time{})
	limit:=s.p.bodyLimit(r.URL.Path)
	if r.ContentLength>limit{fail(w,413,"body_too_large");return}
	body,err:=io.ReadAll(http.MaxBytesReader(w,r.Body,limit))
	if err!=nil{fail(w,400,"invalid_request");return}
	r.Body=io.NopCloser(bytes.NewReader(body))
	b:=&bufferedResponse{header:make(http.Header)}
	var deferred *deferredCall
	r=r.WithContext(context.WithValue(r.Context(),deferredKey{},&deferred))
	err=s.transact(false,true,func(){s.p.ServeHTTP(b,r)})
	if err!=nil{
		// Do not emit the buffered token, callback URL or success response
		// when a state write failed. No exception details to remote clients.
		w.Header().Set("Cache-Control","no-store")
		if origins:=r.Header.Values("Origin");len(origins)==1 && (origins[0]==geminiOrigin || origins[0]==s.p.base){w.Header().Set("Access-Control-Allow-Origin",origins[0]);w.Header().Add("Vary","Origin")}
		s.audit([]byte(fmt.Sprintf(`{"time":%q,"event":"store_error","result":"unavailable"}`,time.Now().UTC().Format(time.RFC3339Nano))))
		fail(w,503,"store_unavailable");return
	}
	for k,v:=range b.header{w.Header()[k]=v}
	if deferred!=nil{
		// Do not run filesystem operations or acquire server lifecycle locks
		// while the OAuth store lock is held. This matches REST's per-request
		// authentication: revocation rejects subsequent requests, not work
		// already admitted.
		if s.closed.Load() || s.invoke==nil{fail(w,503,"closed");return}
		result:=s.invoke(r,deferred.call)
		toolResult(w,deferred.id,result.Text,result.IsError)
		return
	}
	if b.status==0{b.status=200}
	w.WriteHeader(b.status);_,_=w.Write(b.body.Bytes())
}
