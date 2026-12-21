// Package server implements the pcagent HTTP server: authenticated API,
// async job execution, install-directory protection, and audit logging.
package server

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"

	"pcagent/internal/auth"
	"pcagent/internal/mcpprobe"
	"pcagent/internal/proto"
	"pcagent/internal/store"
)

// MaxBodyBytes caps request bodies (1 MiB).
const MaxBodyBytes = 1 << 20

// MaxOutputBytes caps captured stdout/stderr per job (1 MiB each).
const MaxOutputBytes = 1 << 20

// ctxKeyRemoteAddr carries the request's client IP and raw RemoteAddr through
// the request context so audit entries (including async job audits) can record
// where a request came from.
type ctxKey int

const ctxKeyRemoteAddr ctxKey = iota

// DefaultJobTimeout is the default exec timeout (spec: 300s).
const DefaultJobTimeout = 300 * time.Second

// Config holds server options.
type Config struct {
	DataDir        string        // store directory (credentials, nonces, jobs, audit log)
	InstallDir     string        // protected directory; empty disables protection
	DefaultTimeout time.Duration // default exec timeout
	MaxConcurrent  int           // max concurrent exec jobs
	MCPPublicURL string // empty disables all MCP/OAuth routes
	MCPDevinProbe bool  // opt in to the exact Devin callback, for check_connection only
	MCPDevinFiles bool  // dedicated listener with only the locally provisioned Devin file client
	MCPProtectedDirs []string // existing installation/data boundaries to preserve on the dedicated listener
}

// Server is the pcagent server.
type Server struct {
	cfg      Config
	store    *store.Store
	serverID string
	mcp *mcpprobe.Persistent
	devinFiles *devinFileGuard
	start    time.Time
	sem      chan struct{}
	cancels  sync.Map // jobID -> context.CancelFunc (running exec jobs)
	active   int64
	activeMu sync.Mutex
	lifecycleMu sync.Mutex
	stopping bool
	jobContext context.Context
	cancelJobs context.CancelFunc
	jobWG sync.WaitGroup
}

// New validates config and prepares the server.
func New(cfg Config) (*Server, error) {
	if cfg.DataDir == "" {
		return nil, errors.New("DataDir is required")
	}
	if (cfg.MCPDevinProbe || cfg.MCPDevinFiles) && cfg.MCPPublicURL == "" {
		return nil, errors.New("the Devin MCP options require an MCP public URL")
	}
	if cfg.MCPDevinProbe && cfg.MCPDevinFiles {
		return nil, errors.New("Devin probe and dedicated files-only mode are mutually exclusive")
	}
	var files *devinFileGuard
	if cfg.MCPDevinFiles {
		var err error
		files,err=newDevinFileGuard(cfg)
		if err!=nil{return nil,err}
	}
	if cfg.DefaultTimeout <= 0 {
		cfg.DefaultTimeout = DefaultJobTimeout
	}
	if cfg.MaxConcurrent <= 0 {
		cfg.MaxConcurrent = 4
	}
	st, err := store.Open(cfg.DataDir)
	if err != nil {
		return nil, err
	}
	serverID,err:=st.ServerID()
	if err!=nil{return nil,fmt.Errorf("server identity: %w",err)}
	jobContext, cancelJobs := context.WithCancel(context.Background())
	s := &Server{serverID:serverID,jobContext:jobContext,cancelJobs:cancelJobs,cfg:cfg,store:st,devinFiles:files,start:time.Now(),sem:make(chan struct{},cfg.MaxConcurrent)}
	if cfg.MCPPublicURL != "" {
		s.mcp, err = mcpprobe.NewPersistentWithTools(cfg.MCPPublicURL, st.Dir(), operationTools(cfg.MCPDevinFiles), s.invokeMCP, cfg.MCPDevinProbe, cfg.MCPDevinFiles)
		if err != nil { cancelJobs();return nil, fmt.Errorf("MCP store: %w", err) }
	}
	n, err := st.MarkRunningJobsUnknown()
	if err != nil {
		s.BeginShutdown()
		return nil, err
	}
	if n > 0 {
		fmt.Fprintf(os.Stderr, "[pcagent] %d unfinished job(s) marked unknown after restart; they are never auto-reexecuted\n", n)
	}
	return s, nil
}

// BeginShutdown prevents new jobs and cancels queued and running jobs.
func (s *Server) BeginShutdown() {
	s.lifecycleMu.Lock()
	s.stopping = true
	s.cancelJobs()
	s.lifecycleMu.Unlock()
	// The OAuth transport can wait on a state transaction. Never close it
	// while holding the job lifecycle lock.
	if s.mcp != nil { s.mcp.Close() }
}

// WaitJobs is called only after BeginShutdown, so no further Add can race Wait.
func (s *Server) WaitJobs(ctx context.Context) error {
	done := make(chan struct{})
	go func() { s.jobWG.Wait(); close(done) }()
	select {
	case <-done:
		return nil
	case <-ctx.Done():
		return ctx.Err()
	}
}

// Store exposes the underlying store (for admin commands).
func (s *Server) Store() *store.Store { return s.store }

// Handler returns the HTTP handler. Management operations are deliberately
// absent: admin is a local-only subcommand (`pcagent admin ...`).
func (s *Server) Handler() http.Handler {
	mux := http.NewServeMux()
	if !s.cfg.MCPDevinFiles {
	mux.HandleFunc("/v1/status", s.wrap(s.handleStatus))
	mux.HandleFunc("/v1/files/list", s.wrap(s.handleFilesList))
	mux.HandleFunc("/v1/files/read", s.wrap(s.handleFilesRead))
	mux.HandleFunc("/v1/files/write", s.wrap(s.handleFilesWrite))
	mux.HandleFunc("/v1/files/delete", s.wrap(s.handleFilesDelete))
	mux.HandleFunc("/v1/exec", s.wrap(s.handleExec))
	mux.HandleFunc("/v1/jobs", s.wrap(s.handleJobsList))
	mux.HandleFunc("/v1/jobs/", s.wrap(s.handleJobsSub))
	}
	if s.mcp != nil {
		for _, path := range []string{"/mcp", "/.well-known/oauth-protected-resource", "/.well-known/oauth-protected-resource/mcp", "/.well-known/oauth-authorization-server", "/oauth/register", "/oauth/authorize", "/oauth/token", "/oauth/revoke", "/oauth/wait/"} { mux.Handle(path, s.mcp) }
	}
	if s.mcp!=nil{return s.guardMCPHost(mux)}
	return mux
}

// ---- audit ----

type auditEntry struct {
	Time       string `json:"time"`
	KeyID      string `json:"key_id,omitempty"`
	Method     string `json:"method"`
	Path       string `json:"path"`
	JobID      string `json:"job_id,omitempty"`
	Result     string `json:"result"`
	ExitCode   int    `json:"exit_code,omitempty"`
	ClientIP   string `json:"client_ip,omitempty"`
	RemoteAddr string `json:"remote_addr,omitempty"`
	GrantID string `json:"grant_id,omitempty"`
	ClientID string `json:"client_id,omitempty"`
	Host string `json:"host,omitempty"`
	ServerID string `json:"server_id,omitempty"`
	TargetServerID string `json:"target_server_id,omitempty"`
}

// clientAddr holds the audit-relevant view of where a request came from.
type clientAddr struct {
	ClientIP   string // best guess at the real client IP
	RemoteAddr string // r.RemoteAddr verbatim (debugging)
	GrantID string // OAuth principal, never supplied by request parameters
	ClientID string
	Host string
}

// remoteAddrIsTrustedProxy reports whether requests arriving at this address
// are expected to come through a trusted local proxy, in which case
// X-Forwarded-For is what the proxy recorded.
//
//	True : loopback (127.0.0.0/8, ::1) and CGNAT (100.64.0.0/10, the Tailscale
//	       range used by tailscale funnel). A request seen at one of these is
//	       proxied locally, so the first X-Forwarded-For hop is the real client.
//	False: anything else. The peer is a real remote host, so it can forge
//	       X-Forwarded-For freely and we must not trust it.
func remoteAddrIsTrustedProxy(remoteAddr string) bool {
	host, _, err := net.SplitHostPort(remoteAddr)
	if err != nil {
		host = remoteAddr // no port present
	}
	ip := net.ParseIP(host)
	if ip == nil {
		return false
	}
	if ip.IsLoopback() {
		return true
	}
	cgnat := &net.IPNet{IP: net.ParseIP("100.64.0.0"), Mask: net.CIDRMask(10, 32)}
	return cgnat.Contains(ip)
}

// clientAddrFor derives the audit IP fields from a request. For proxy-arriving
// requests (loopback/CGNAT peer) the first valid X-Forwarded-For hop is used
// as ClientIP; for direct requests RemoteAddr always wins, so a forged
// X-Forwarded-For cannot spoof the recorded client IP.
func clientAddrFor(r *http.Request) clientAddr {
	remoteHost, _, err := net.SplitHostPort(r.RemoteAddr)
	if err != nil {
		remoteHost = r.RemoteAddr
	}
	ca := clientAddr{ClientIP: remoteHost, RemoteAddr: r.RemoteAddr, Host:r.Host}
	if !remoteAddrIsTrustedProxy(r.RemoteAddr) {
		return ca
	}
	xff := r.Header.Get("X-Forwarded-For")
	if xff == "" {
		return ca
	}
	hop := strings.TrimSpace(strings.Split(xff, ",")[0])
	if ip := net.ParseIP(hop); ip != nil {
		ca.ClientIP = ip.String()
	}
	return ca
}

func (s *Server) audit(e auditEntry) {
	e.Time = time.Now().Format(time.RFC3339)
	e.ServerID=s.serverID
	blob, _ := json.Marshal(e)
	f, err := os.OpenFile(filepath.Join(s.cfg.DataDir, "audit.jsonl"), os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o600)
	if err != nil {
		return
	}
	defer f.Close()
	f.Write(append(blob, '\n'))
}

// ---- auth pipeline ----
// Verification order (spec): size -> token hash -> key association ->
// enabled/expiry -> timestamp ±60s -> nonce replay -> signature/body hash.

func (s *Server) wrap(next http.HandlerFunc) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		s.lifecycleMu.Lock()
		stopping := s.stopping
		s.lifecycleMu.Unlock()
		if stopping {
			s.writeErr(w, r, http.StatusServiceUnavailable, "server stopping", "server_stopping")
			return
		}
		keyID := r.Header.Get("X-Key-Id")
		target:=r.Header.Get(proto.ServerIDHeader)
		auditTarget:=""
		if proto.ValidServerID(target){auditTarget=target}
		// Compute the client IP once per request and carry it in the context so
		// every audit call (reject, accepted, and async job audits) records it.
		ca := clientAddrFor(r)
		r = r.WithContext(context.WithValue(r.Context(), ctxKeyRemoteAddr, ca))
		reject := func(code int, msg, kind string, audited bool) {
			s.writeErr(w, r, code, msg, kind)
			if audited {
				s.audit(auditEntry{KeyID: keyID, Method: r.Method, Path: r.URL.Path, Result: "reject:" + kind, ClientIP: ca.ClientIP, RemoteAddr: ca.RemoteAddr,Host:ca.Host,TargetServerID:auditTarget})
			}
		}

		// 1. Request size / query params.
		if r.ContentLength > MaxBodyBytes {
			reject(http.StatusRequestEntityTooLarge, "body too large", "body_too_large", false)
			return
		}
		if len(r.URL.RawQuery) > 0 {
			reject(http.StatusBadRequest, "query parameters are not allowed", "query_forbidden", false)
			return
		}
		body, err := io.ReadAll(io.LimitReader(r.Body, MaxBodyBytes+1))
		if err != nil {
			reject(http.StatusBadRequest, "unreadable body", "bad_body", false)
			return
		}
		if int64(len(body)) > MaxBodyBytes {
			reject(http.StatusRequestEntityTooLarge, "body too large", "body_too_large", false)
			return
		}

		// Headers present?
		token := bearerToken(r)
		ts := r.Header.Get("X-Timestamp")
		nonce := r.Header.Get("X-Nonce")
		sig := r.Header.Get("X-Signature")
		if token == "" || keyID == "" || ts == "" || nonce == "" || sig == "" {
			reject(http.StatusUnauthorized, "missing auth headers", "missing_auth", false)
			return
		}

		// Reject legacy or ambiguous destination headers before consuming a
		// nonce or admitting an operation. Never learn a destination remotely.
		if len(r.Header.Values(proto.ServerIDHeader))!=1 || !proto.ValidServerID(target){
			reject(http.StatusUnauthorized,"missing or invalid destination server ID","invalid_server_id",true);return
		}
		if target!=s.serverID{
			reject(http.StatusUnauthorized,"destination server ID mismatch","server_id_mismatch",true);return
		}

		// 2. Token hash must match a registered credential (server stores hashes only).
		tokenHash := auth.HashToken(token)
		cred, err := s.store.FindCredential(tokenHash)
		if err != nil {
			reject(http.StatusUnauthorized, "invalid token", "bad_token", true)
			return
		}

		// Key ID must be the ID derived from the registered public key.
		pub, err := auth.ParsePublicKey(cred.PublicKey)
		if err != nil || auth.CredentialID(pub) != cred.CredentialID {
			s.writeErr(w, r, http.StatusInternalServerError, "stored key corrupt", "corrupt_key")
			return
		}
		if cred.CredentialID != keyID {
			reject(http.StatusUnauthorized, "key id does not match credential", "bad_key_id", true)
			return
		}

		// 3. Enabled flag and expiry, enforced server-side, no auto-renewal.
		if !cred.Enabled {
			reject(http.StatusUnauthorized, "credential disabled", "credential_disabled", true)
			return
		}
		if exp, err := time.Parse(time.RFC3339, cred.ExpiresAt); err == nil && time.Now().After(exp) {
			reject(http.StatusUnauthorized, "credential expired", "credential_expired", true)
			return
		}

		// 4. Timestamp window ±60s.
		tsInt, err := strconv.ParseInt(ts, 10, 64)
		if err != nil {
			reject(http.StatusUnauthorized, "bad timestamp", "bad_timestamp", false)
			return
		}
		if diff := time.Now().Unix() - tsInt; diff > auth.TimestampWindow || diff < -auth.TimestampWindow {
			reject(http.StatusUnauthorized, "timestamp outside window", "timestamp_window", true)
			return
		}

		// 5. Nonce replay check (atomic registration, 5-minute retention).
		ok, err := s.store.ConsumeNonce(nonce, auth.NonceTTL)
		if err != nil {
			s.writeErr(w, r, http.StatusInternalServerError, "nonce store error", "nonce_error")
			return
		}
		if !ok {
			reject(http.StatusUnauthorized, "nonce replay detected", "nonce_replay", true)
			return
		}

		// 6. Signature over canonical string (includes body SHA-256).
		canon := auth.Canonical(r.Method, r.Host, r.URL.Path, body, ts, nonce, token, cred.CredentialID,target)
		if !auth.Verify(pub, canon, sig) {
			reject(http.StatusUnauthorized, "bad signature", "bad_signature", true)
			return
		}

		s.audit(auditEntry{KeyID: keyID, Method: r.Method, Path: r.URL.Path, ClientIP: ca.ClientIP, RemoteAddr: ca.RemoteAddr,Host:ca.Host,TargetServerID:auditTarget})
		w.Header().Set(proto.ServerIDHeader,s.serverID)
		// Hand the (verified) body to the handler: the pipeline already read it.
		r.Body = io.NopCloser(bytes.NewReader(body))
		next(w, r)
	}
}

func bearerToken(r *http.Request) string {
	h := r.Header.Get("Authorization")
	if !strings.HasPrefix(h, "Bearer ") {
		return ""
	}
	return strings.TrimSpace(strings.TrimPrefix(h, "Bearer "))
}

func (s *Server) writeErr(w http.ResponseWriter, r *http.Request, code int, msg, kind string) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(code)
	json.NewEncoder(w).Encode(proto.ErrorResponse{Error: msg, Code: kind})
	_ = r
}

func writeJSON(w http.ResponseWriter, code int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(code)
	json.NewEncoder(w).Encode(v)
}

func (s *Server) methodNotAllowed(w http.ResponseWriter, r *http.Request) {
	s.writeErr(w, r, http.StatusMethodNotAllowed, "method not allowed", "method_not_allowed")
}

// handleStatus reports server state.
func (s *Server) handleStatus(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		s.methodNotAllowed(w, r)
		return
	}
	s.activeMu.Lock()
	active := int(s.active)
	s.activeMu.Unlock()
	writeJSON(w, http.StatusOK, proto.StatusResponse{
		Protocol:      proto.ProtocolVersion,
		ServerID: s.serverID,
		UptimeSeconds: int64(time.Since(s.start).Seconds()),
		ActiveJobs:    active,
		MaxJobs:       s.cfg.MaxConcurrent,
		Time:          time.Now().Format(time.RFC3339),
	})
}

// ---- file protection ----

// isProtected reports whether a path lies under the install directory.
// Fails closed: anything that cannot be resolved safely is treated as protected.
func (s *Server) isProtected(path string) bool {
	if s.cfg.InstallDir == "" {
		return false
	}
	abs, err := filepath.Abs(path)
	if err != nil {
		return true
	}
	inst, err := filepath.Abs(s.cfg.InstallDir)
	if err != nil {
		return true
	}
	rel, err := filepath.Rel(inst, abs)
	if err != nil {
		// Rel fails when the paths sit on different volumes (e.g. C:\ vs
		// the install dir on F:\) or one is UNC and the other is not. A
		// path on another volume can never lie under the install dir, so
		// it is not protected. Treating this as protected wrongly blocked
		// every file operation outside the install dir's own drive
		// (observed 2026-12-06: ls on C:\ and G:\ (Google Drive) both
		// returned 403 while F:\ worked).
		return false
	}
	return rel == "." || (rel != ".." && !strings.HasPrefix(rel, ".."+string(filepath.Separator)))
}

func cleanPath(p string) (string, error) {
	if p == "" {
		return "", errors.New("empty path")
	}
	c := filepath.Clean(p)
	if strings.ContainsRune(c, 0) {
		return "", errors.New("invalid path")
	}
	return c, nil
}

// guardPath validates a request path against protection rules.
func (s *Server) guardPath(w http.ResponseWriter, r *http.Request, p string) (string, bool) {
	c, err := cleanPath(p)
	if err != nil || s.isProtected(c) {
		s.writeErr(w, r, http.StatusForbidden, "path not allowed", "path_forbidden")
		return "", false
	}
	return c, true
}

func (s *Server) handleFilesList(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		s.methodNotAllowed(w, r)
		return
	}
	var req proto.FilesListRequest
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		s.writeErr(w, r, http.StatusBadRequest, "bad json", "bad_json")
		return
	}
	p, ok := s.guardPath(w, r, req.Path)
	if !ok {
		return
	}
	var entries []os.DirEntry
	var err error
	if s.devinFiles!=nil { entries,err=s.devinFiles.list(p) } else { entries,err=os.ReadDir(p) }
	if err != nil {
		s.writeErr(w, r, http.StatusBadRequest, err.Error(), "list_failed")
		return
	}
	resp := proto.FilesListResponse{Path: p, Entries: []proto.FilesListEntry{}}
	for _, e := range entries {
		info, err := e.Info()
		if err != nil {
			continue
		}
		resp.Entries = append(resp.Entries, proto.FilesListEntry{
			Name:    e.Name(),
			Path:    filepath.Join(p, e.Name()),
			IsDir:   e.IsDir(),
			Size:    info.Size(),
			ModTime: info.ModTime().Format(time.RFC3339),
		})
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleFilesRead(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		s.methodNotAllowed(w, r)
		return
	}
	var req proto.FilesReadRequest
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		s.writeErr(w, r, http.StatusBadRequest, "bad json", "bad_json")
		return
	}
	p, ok := s.guardPath(w, r, req.Path)
	if !ok {
		return
	}
	var b []byte
	var err error
	if s.devinFiles!=nil { b,err=s.devinFiles.read(p) } else { b,err=os.ReadFile(p) }
	if err != nil {
		s.writeErr(w, r, http.StatusBadRequest, err.Error(), "read_failed")
		return
	}
	writeJSON(w, http.StatusOK, proto.FilesReadResponse{Path: p, Content: string(b), Size: int64(len(b))})
}

func (s *Server) handleFilesWrite(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		s.methodNotAllowed(w, r)
		return
	}
	var req proto.FilesWriteRequest
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		s.writeErr(w, r, http.StatusBadRequest, "bad json", "bad_json")
		return
	}
	p, ok := s.guardPath(w, r, req.Path)
	if !ok {
		return
	}
	if s.devinFiles!=nil {
		if err:=s.devinFiles.write(p,[]byte(req.Content),req.Mkdir);err!=nil {
			s.writeErr(w,r,http.StatusBadRequest,err.Error(),"write_failed")
			return
		}
		writeJSON(w,http.StatusOK,proto.FilesWriteResponse{Path:p,Size:int64(len(req.Content))})
		return
	}
	if req.Mkdir {
		if err := os.MkdirAll(filepath.Dir(p), 0o755); err != nil {
			s.writeErr(w, r, http.StatusBadRequest, err.Error(), "mkdir_failed")
			return
		}
	}
	if err := os.WriteFile(p, []byte(req.Content), 0o644); err != nil {
		s.writeErr(w, r, http.StatusBadRequest, err.Error(), "write_failed")
		return
	}
	writeJSON(w, http.StatusOK, proto.FilesWriteResponse{Path: p, Size: int64(len(req.Content))})
}

func (s *Server) handleFilesDelete(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		s.methodNotAllowed(w, r)
		return
	}
	var req proto.FilesDeleteRequest
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		s.writeErr(w, r, http.StatusBadRequest, "bad json", "bad_json")
		return
	}
	p, ok := s.guardPath(w, r, req.Path)
	if !ok {
		return
	}
	if err := os.Remove(p); err != nil {
		s.writeErr(w, r, http.StatusBadRequest, err.Error(), "delete_failed")
		return
	}
	writeJSON(w, http.StatusOK, proto.FilesDeleteResponse{Path: p})
}

// ---- jobs ----

func fingerprint(req proto.ExecRequest) string {
	blob, _ := json.Marshal(req)
	h := sha256.Sum256(blob)
	return hex.EncodeToString(h[:])
}

func validJobID(id string) bool {
	if len(id) < 8 || len(id) > 64 {
		return false
	}
	for _, c := range id {
		if !strings.ContainsRune("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_", c) {
			return false
		}
	}
	return true
}

func (s *Server) handleExec(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		s.methodNotAllowed(w, r)
		return
	}
	var req proto.ExecRequest
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		s.writeErr(w, r, http.StatusBadRequest, "bad json", "bad_json")
		return
	}
	if !validJobID(req.JobID) {
		s.writeErr(w, r, http.StatusBadRequest, "invalid job_id", "bad_job_id")
		return
	}
	if len(req.Command) == 0 || strings.TrimSpace(req.Command[0]) == "" {
		s.writeErr(w, r, http.StatusBadRequest, "command is required", "bad_command")
		return
	}
	fp := fingerprint(req)

	// Dedup: same job ID + same content returns the existing job;
	// same job ID + different content is rejected (409).
	if existing, err := s.store.GetJob(req.JobID); err == nil {
		if existing.Fingerprint == fp {
			writeJSON(w, http.StatusOK, proto.JobResponse{Job: *existing})
			return
		}
		s.writeErr(w, r, http.StatusConflict, "job_id already used with different content", "job_id_conflict")
		return
	}

	timeout := s.cfg.DefaultTimeout
	if req.Timeout > 0 {
		timeout = time.Duration(req.Timeout) * time.Second
	}
	cwd := req.Cwd
	if cwd == "" {
		cwd, _ = os.Getwd()
	}
	if info, err := os.Stat(cwd); err != nil || !info.IsDir() {
		s.writeErr(w, r, http.StatusBadRequest, "cwd does not exist or is not a directory", "bad_cwd")
		return
	}

	now := time.Now().Format(time.RFC3339)
	job := proto.Job{
		JobID:       req.JobID,
		Kind:        "exec",
		Command:     req.Command,
		Cwd:         cwd,
		Status:      proto.JobStatusPending,
		CreatedAt:   now,
		Fingerprint: fp,
	}
	// Atomic reservation: same job ID + same content returns the existing job;
	// same job ID + different content is rejected (409). The reservation is a
	// single locked insert, so concurrent submissions cannot double-run.
	s.lifecycleMu.Lock()
	defer s.lifecycleMu.Unlock()
	if s.stopping {
		s.writeErr(w, r, http.StatusServiceUnavailable, "server stopping", "server_stopping")
		return
	}
	fresh, err := s.store.ReserveJob(job)
	if err != nil {
		s.writeErr(w, r, http.StatusInternalServerError, "store error", "store_error")
		return
	}
	if !fresh {
		existing, err := s.store.GetJob(req.JobID)
		if err != nil {
			s.writeErr(w, r, http.StatusInternalServerError, "store error", "store_error")
			return
		}
		if existing.Fingerprint == fp {
			writeJSON(w, http.StatusOK, proto.JobResponse{Job: *existing})
			return
		}
		s.writeErr(w, r, http.StatusConflict, "job_id already used with different content", "job_id_conflict")
		return
	}

	// Carry the client address into the job so async audit entries record it.
	jobCtx, cancel := context.WithCancel(s.jobContext)
	s.cancels.Store(job.JobID, cancel)
	s.jobWG.Add(1)
	go func() {
		defer s.jobWG.Done()
		defer cancel()
		defer s.cancels.Delete(job.JobID)
		s.runJob(jobCtx, job, timeout, clientAddrFromCtx(r.Context()))
	}()
	writeJSON(w, http.StatusAccepted, proto.JobResponse{Job: job})
}

// clientAddrFromCtx returns the client address stored in a request context,
// or a zero value if none is present.
func clientAddrFromCtx(ctx context.Context) clientAddr {
	if v, ok := ctx.Value(ctxKeyRemoteAddr).(clientAddr); ok {
		return v
	}
	return clientAddr{}
}

func (s *Server) runJob(jobCtx context.Context, job proto.Job, timeout time.Duration, ca clientAddr) {
	select {
	case s.sem <- struct{}{}:
	case <-jobCtx.Done():
		s.finishJob(job.JobID, proto.JobStatusCancelled, "", "", -1)
		if ca.GrantID!=""{s.auditJob(job,ca,"cancelled",-1)}
		return
	}
	defer func() { <-s.sem }()
	if jobCtx.Err() != nil {
		s.finishJob(job.JobID, proto.JobStatusCancelled, "", "", -1)
		if ca.GrantID!=""{s.auditJob(job,ca,"cancelled",-1)}
		return
	}

	s.activeMu.Lock()
	s.active++
	s.activeMu.Unlock()
	defer func() {
		s.activeMu.Lock()
		s.active--
		s.activeMu.Unlock()
	}()

	started := time.Now().Format(time.RFC3339)
	s.store.UpdateJobStatus(job.JobID, func(j *proto.Job) {
		j.Status = proto.JobStatusRunning
		j.StartedAt = started
	})

	ctx, cancel := context.WithTimeout(jobCtx, timeout)
	defer cancel()

	// The runner owns cancellation, including the process tree. Do not let
	// CommandContext race it by killing only the immediate child.
	cmd := exec.Command(job.Command[0], job.Command[1:]...)
	cmd.WaitDelay = 2 * time.Second
	cmd.Dir = job.Cwd
	configureProc(cmd)

	var outBuf, errBuf cappedBuffer
	cmd.Stdout = &outBuf
	cmd.Stderr = &errBuf

	if ctx.Err() != nil {
		s.finishJob(job.JobID, proto.JobStatusCancelled, "", "", -1)
		if ca.GrantID!=""{s.auditJob(job,ca,"cancelled",-1)}
		return
	}
	if err := cmd.Start(); err != nil {
		s.finishJob(job.JobID, proto.JobStatusFailed, outBuf.String(), err.Error(), -1)
		s.auditJob(job,ca,"start_failed",-1)
		return
	}
	if err := attachToJob(cmd); err != nil {
		killTree(cmd)
		_ = cmd.Process.Kill()
		_ = cmd.Wait()
		s.finishJob(job.JobID, proto.JobStatusFailed, outBuf.String(), "process containment failed: "+err.Error(), -1)
		s.auditJob(job,ca,"containment_failed",-1)
		return
	}
	defer detachJob(cmd)

	done := make(chan error, 1)
	go func() { done <- cmd.Wait() }()

	select {
	case <-ctx.Done():
		// Timeout or explicit cancel. Kill the whole process tree (Windows:
		// Job Objects; Unix: process group SIGKILL), then reap.
		killTree(cmd)
		<-done // reap
		status := proto.JobStatusTimeout
		result := "timeout"
		if errors.Is(ctx.Err(), context.Canceled) {
			status = proto.JobStatusCancelled
			result = "cancelled"
		}
		s.finishJob(job.JobID, status, outBuf.String(), errBuf.String(), -1)
		s.auditJob(job,ca,result,-1)
	case err := <-done:
		if ctx.Err() != nil {
			killTree(cmd)
			status := proto.JobStatusTimeout
			if errors.Is(ctx.Err(), context.Canceled) {
				status = proto.JobStatusCancelled
			}
			s.finishJob(job.JobID, status, outBuf.String(), errBuf.String(), -1)
			if ca.GrantID!=""{s.auditJob(job,ca,status,-1)}
			return
		}
		exit := 0
		if err != nil {
			var ee *exec.ExitError
			if errors.As(err, &ee) {
				exit = ee.ExitCode()
			} else {
				exit = -1
			}
		}
		status := proto.JobStatusSucceeded
		if exit != 0 {
			status = proto.JobStatusFailed
		}
		s.finishJob(job.JobID, status, outBuf.String(), errBuf.String(), exit)
		s.auditJob(job,ca,status,exit)
	}
}

func (s *Server) auditJob(job proto.Job,ca clientAddr,result string,exit int){
	path:=strings.Join(job.Command," ")
	if result=="containment_failed"{path=""}
	if ca.GrantID!=""{path="pc_exec"} // don't put MCP command arguments in audit
	s.audit(auditEntry{JobID:job.JobID,Method:"EXEC",Path:path,Result:result,ExitCode:exit,ClientIP:ca.ClientIP,RemoteAddr:ca.RemoteAddr,GrantID:ca.GrantID,ClientID:ca.ClientID,Host:ca.Host})
}

func (s *Server) finishJob(id, status, stdout, stderr string, exit int) {
	now := time.Now().Format(time.RFC3339)
	s.store.UpdateJobStatus(id, func(j *proto.Job) {
		j.Status = status
		j.Stdout = stdout
		j.Stderr = stderr
		j.ExitCode = exit
		j.EndedAt = now
	})
}

type cappedBuffer struct {
	mu   sync.Mutex
	n    int
	drop bool
	data []byte
}

func (b *cappedBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.drop {
		return len(p), nil
	}
	if b.n+len(p) > MaxOutputBytes {
		p = p[:max(0, MaxOutputBytes-b.n)]
		b.drop = true
	}
	b.n += len(p)
	b.data = append(b.data, p...)
	return len(p), nil
}

func (b *cappedBuffer) String() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	out := string(b.data)
	if b.drop {
		out += "\n[output truncated at " + strconv.Itoa(MaxOutputBytes) + " bytes]"
	}
	return out
}

func (s *Server) handleJobsList(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		s.methodNotAllowed(w, r)
		return
	}
	jobs, err := s.store.ListJobs()
	if err != nil {
		s.writeErr(w, r, http.StatusInternalServerError, "store error", "store_error")
		return
	}
	writeJSON(w, http.StatusOK, proto.JobListResponse{Jobs: jobs})
}

// handleJobsSub routes /v1/jobs/<id> and /v1/jobs/<id>/cancel.
func (s *Server) handleJobsSub(w http.ResponseWriter, r *http.Request) {
	rest := strings.TrimPrefix(r.URL.Path, "/v1/jobs/")
	if rest == "" {
		s.handleJobsList(w, r)
		return
	}
	parts := strings.Split(rest, "/")
	id := parts[0]
	if !validJobID(id) {
		s.writeErr(w, r, http.StatusNotFound, "not found", "not_found")
		return
	}
	if len(parts) == 1 {
		if r.Method != http.MethodGet {
			s.methodNotAllowed(w, r)
			return
		}
		job, err := s.store.GetJob(id)
		if err != nil {
			s.writeErr(w, r, http.StatusNotFound, "job not found", "job_not_found")
			return
		}
		writeJSON(w, http.StatusOK, proto.JobResponse{Job: *job})
		return
	}
	if len(parts) == 2 && parts[1] == "cancel" {
		if r.Method != http.MethodPost {
			s.methodNotAllowed(w, r)
			return
		}
		job, err := s.store.GetJob(id)
		if err != nil {
			s.writeErr(w, r, http.StatusNotFound, "job not found", "job_not_found")
			return
		}
		if job.Status == proto.JobStatusPending || job.Status == proto.JobStatusRunning {
			if v, ok := s.cancels.Load(id); ok {
				if cancel, ok := v.(context.CancelFunc); ok && cancel != nil {
					cancel()
				}
			}
			// Re-read so the caller sees the fresh state; the runner will
			// persist cancelled/timeout shortly.
			job, _ = s.store.GetJob(id)
		}
		writeJSON(w, http.StatusOK, proto.JobResponse{Job: *job})
		return
	}
	s.writeErr(w, r, http.StatusNotFound, "not found", "not_found")
}
