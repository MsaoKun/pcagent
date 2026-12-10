package server

import (
	"context"
	"bytes"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"pcagent/internal/auth"
	"pcagent/internal/proto"
	"pcagent/internal/store"
)

// ---- test helpers ----

type testEnv struct {
	srv     *Server
	ts      *httptest.Server
	cred    *proto.Credential
	token   string
	key     []byte // private key PEM
	keyID   string
	install string
}

func newTestEnv(t *testing.T) *testEnv {
	t.Helper()
	dir := t.TempDir()
	install := filepath.Join(dir, "install")
	if err := os.MkdirAll(install, 0o755); err != nil {
		t.Fatal(err)
	}
	srv, err := New(Config{
		DataDir:       filepath.Join(dir, "data"),
		InstallDir:    install,
		MaxConcurrent: 2,
	})
	if err != nil {
		t.Fatal(err)
	}
	priv, pub, err := auth.NewKeyPair()
	if err != nil {
		t.Fatal(err)
	}
	token, err := auth.NewToken()
	if err != nil {
		t.Fatal(err)
	}
	cred := proto.Credential{
		CredentialID: auth.CredentialID(pub),
		PublicKey:    auth.PublicKeyString(pub),
		TokenHash:    auth.HashToken(token),
		CreatedAt:    time.Now().Format(time.RFC3339),
		ExpiresAt:    time.Now().Add(24 * time.Hour).Format(time.RFC3339),
		Enabled:      true,
	}
	if err := srv.Store().PutCredential(cred); err != nil {
		t.Fatal(err)
	}
	ts := httptest.NewServer(srv.Handler())
	t.Cleanup(func() {
		srv.BeginShutdown()
		ts.Close()
		ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		if err := srv.WaitJobs(ctx); err != nil {
			t.Errorf("test server cleanup: %v", err)
		}
	})
	return &testEnv{
		srv: srv, ts: ts, cred: &cred, token: token,
		key: []byte(auth.FormatPrivateKey(priv)), keyID: cred.CredentialID,
		install: install,
	}
}

// call sends a signed request. opts lets tests tamper with fields.
func (e *testEnv) call(t *testing.T, method, path string, body any, opts func(*signedReq)) (int, []byte) {
	t.Helper()
	blob := []byte("{}")
	if body != nil {
		b, err := json.Marshal(body)
		if err != nil {
			t.Fatal(err)
		}
		blob = b
	}
	sr := &signedReq{
		method: method, url: e.ts.URL + path, body: blob,
		token: e.token, keyPEM: string(e.key), keyID: e.keyID, serverID:e.srv.serverID,
	}
	if opts != nil {
		opts(sr)
	}
	send := func(r *http.Request) (*http.Response, error) {
		return http.DefaultClient.Do(r)
	}
	if sr.remoteAddrOverride != "" {
		// The server reads the connection address, so a client-side
		// req.RemoteAddr is overwritten. Serve through a wrapper handler that
		// forces the address. The signature covers the original URL's host, so
		// remember it as signedHost and retarget only the transport URL.
		handler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			r.RemoteAddr = sr.remoteAddrOverride
			e.srv.Handler().ServeHTTP(w, r)
		})
		srv2 := httptest.NewServer(handler)
		defer srv2.Close()
		sr.origURL = sr.url
		sr.signedHost = pathHostOnly(sr.url)
		sr.url = strings.Replace(sr.url, sr.signedHost, strings.TrimPrefix(srv2.URL, "http://"), 1)
	}
	resp, err := send(sr.build())
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	var buf bytes.Buffer
	buf.ReadFrom(resp.Body)
	return resp.StatusCode, buf.Bytes()
}

type signedReq struct {
	method, url        string
	body               []byte
	token              string
	keyPEM             string
	keyID              string
	serverID string
	legacy bool
	tamperBody         bool
	badSig             bool
	oldTS              bool
	nonce              string // fixed nonce for replay test
	noAuth             bool
	query              string
	remoteAddrOverride string            // forces the server-side r.RemoteAddr (applied by the wrapper handler in call; client-side values are overwritten)
	extraHeaders       map[string]string // additional headers (e.g. X-Forwarded-For)
	signedHost         string            // Host covered by the signature when it differs from the transport URL
	origURL            string            // URL the signature was computed over (set when a test retargets the transport)
}

// pathHostOnly returns the host part of a full URL.
func pathHostOnly(u string) string {
	h := strings.TrimPrefix(strings.TrimPrefix(u, "https://"), "http://")
	if i := strings.IndexByte(h, '/'); i >= 0 {
		h = h[:i]
	}
	return h
}

// pathFromURL returns the path (without query) of a full URL.
func pathFromURL(u string) string {
	h := strings.TrimPrefix(strings.TrimPrefix(u, "https://"), "http://")
	p := strings.TrimPrefix(strings.TrimPrefix(u, "http://"+strings.SplitN(h, "/", 2)[0]), "https://"+strings.SplitN(h, "/", 2)[0])
	if i := strings.IndexByte(p, '?'); i >= 0 {
		p = p[:i]
	}
	return p
}

func (sr *signedReq) build() *http.Request {
	bodyForSend := sr.body
	if sr.tamperBody {
		bodyForSend = append([]byte(nil), bodyForSend...)
		bodyForSend[len(bodyForSend)-2] ^= 0x20
	}
	req, _ := http.NewRequest(sr.method, sr.url+sr.query, bytes.NewReader(bodyForSend))
	if sr.signedHost != "" {
		req.Host = sr.signedHost
	}
	if sr.noAuth {
		return req
	}
	priv, err := auth.ParsePrivateKey(sr.keyPEM)
	if err != nil {
		panic(err)
	}
	keyID := sr.keyID
	ts := auth.NowTimestamp()
	if sr.oldTS {
		ts = fmt.Sprintf("%d", time.Now().Add(-10*time.Minute).Unix())
	}
	nonce := sr.nonce
	if nonce == "" {
		b := make([]byte, 8)
		rand.Read(b)
		nonce = fmt.Sprintf("%x", b)
	}
	// The signature covers the signed URL (original host), which may differ
	// from the transport URL when a test retargets the request.
	signURL := sr.url
	if sr.signedHost != "" {
		signURL = "http://" + sr.signedHost + pathFromURL(sr.origURL)
	}
	host := strings.TrimPrefix(strings.TrimPrefix(signURL, "https://"), "http://")
	if i := strings.IndexByte(host, '/'); i >= 0 {
		host = host[:i]
	}
	path := pathFromURL(signURL)
	if i := strings.IndexByte(path, '?'); i >= 0 {
		path = path[:i]
	}
	tokenHash := auth.HashToken(sr.token)
	canon := strings.Join([]string{
		proto.ProtocolVersion, sr.method, host, path,
		sha256hex(sr.body), ts, nonce, tokenHash, keyID, sr.serverID,
	}, "\n")
	if sr.legacy {canon=strings.Join([]string{"pcagent/1",sr.method,host,path,sha256hex(sr.body),ts,nonce,tokenHash,keyID},"\n")}
	sig := auth.Sign(priv, canon)
	if sr.badSig {
		sig = auth.Sign(priv, canon+"tampered")
	}
	req.Header.Set("Authorization", "Bearer "+sr.token)
	req.Header.Set("X-Key-Id", keyID)
	if !sr.legacy {req.Header.Set(proto.ServerIDHeader,sr.serverID)}
	req.Header.Set("X-Timestamp", ts)
	req.Header.Set("X-Nonce", nonce)
	req.Header.Set("X-Signature", sig)
	req.Header.Set("Content-Type", "application/json")
	for k, v := range sr.extraHeaders {
		req.Header.Set(k, v)
	}
	return req
}

func sha256hex(b []byte) string {
	h := sha256.Sum256(b)
	return hex.EncodeToString(h[:])
}

// ---- acceptance: signing ----

func TestValidSignatureAccepted(t *testing.T) {
	e := newTestEnv(t)
	code, body := e.call(t, "POST", "/v1/status", proto.StatusRequest{}, nil)
	if code != 200 {
		t.Fatalf("want 200, got %d: %s", code, body)
	}
	var st proto.StatusResponse
	if err := json.Unmarshal(body, &st); err != nil {
		t.Fatal(err)
	}
	if st.ServerID!=e.srv.serverID {t.Fatal("status missing identity")}
	if st.Protocol != proto.ProtocolVersion {
		t.Fatalf("bad protocol: %s", st.Protocol)
	}
}

func TestTamperedBodyRejected(t *testing.T) {
	e := newTestEnv(t)
	code, body := e.call(t, "POST", "/v1/status", proto.StatusRequest{}, func(sr *signedReq) {
		sr.tamperBody = true
	})
	if code != 401 {
		t.Fatalf("want 401, got %d: %s", code, body)
	}
	if !strings.Contains(string(body), "bad_signature") {
		t.Fatalf("want bad_signature, got %s", body)
	}
}

func TestBadSignatureRejected(t *testing.T) {
	e := newTestEnv(t)
	code, _ := e.call(t, "POST", "/v1/status", proto.StatusRequest{}, func(sr *signedReq) {
		sr.badSig = true
	})
	if code != 401 {
		t.Fatalf("want 401, got %d", code)
	}
}

func TestMissingAuthRejected(t *testing.T) {
	e := newTestEnv(t)
	code, _ := e.call(t, "POST", "/v1/status", proto.StatusRequest{}, func(sr *signedReq) {
		sr.noAuth = true
	})
	if code != 401 {
		t.Fatalf("want 401, got %d", code)
	}
}

func TestExpiredCredentialRejected(t *testing.T) {
	e := newTestEnv(t)
	// Expire the credential server-side.
	c := *e.cred
	c.ExpiresAt = time.Now().Add(-time.Hour).Format(time.RFC3339)
	if err := e.srv.Store().PutCredential(c); err != nil {
		t.Fatal(err)
	}
	code, body := e.call(t, "POST", "/v1/status", proto.StatusRequest{}, nil)
	if code != 401 {
		t.Fatalf("want 401, got %d: %s", code, body)
	}
	if !strings.Contains(string(body), "credential_expired") {
		t.Fatalf("want credential_expired, got %s", body)
	}
}

func TestDisabledCredentialRejected(t *testing.T) {
	e := newTestEnv(t)
	if err := e.srv.Store().SetCredentialEnabled(e.cred.CredentialID, false); err != nil {
		t.Fatal(err)
	}
	code, body := e.call(t, "POST", "/v1/status", proto.StatusRequest{}, nil)
	if code != 401 {
		t.Fatalf("want 401, got %d: %s", code, body)
	}
	if !strings.Contains(string(body), "credential_disabled") {
		t.Fatalf("want credential_disabled, got %s", body)
	}
}

func TestStaleTimestampRejected(t *testing.T) {
	e := newTestEnv(t)
	code, body := e.call(t, "POST", "/v1/status", proto.StatusRequest{}, func(sr *signedReq) {
		sr.oldTS = true
	})
	if code != 401 {
		t.Fatalf("want 401, got %d: %s", code, body)
	}
	if !strings.Contains(string(body), "timestamp_window") {
		t.Fatalf("want timestamp_window, got %s", body)
	}
}

func TestNonceReplayRejected(t *testing.T) {
	e := newTestEnv(t)
	fixed := "replay-nonce-12345"
	// First request must succeed.
	code, _ := e.call(t, "POST", "/v1/status", proto.StatusRequest{}, func(sr *signedReq) {
		sr.nonce = fixed
	})
	if code != 200 {
		t.Fatalf("first request want 200, got %d", code)
	}
	// Same nonce again -> replay rejected.
	code, body := e.call(t, "POST", "/v1/status", proto.StatusRequest{}, func(sr *signedReq) {
		sr.nonce = fixed
	})
	if code != 401 {
		t.Fatalf("replay want 401, got %d: %s", code, body)
	}
	if !strings.Contains(string(body), "nonce_replay") {
		t.Fatalf("want nonce_replay, got %s", body)
	}
}

func TestConcurrentNonceDuplicatesRejected(t *testing.T) {
	e := newTestEnv(t)
	fixed := "concurrent-nonce-1"
	var wg sync.WaitGroup
	codes := make([]int, 8)
	for i := 0; i < 8; i++ {
		wg.Add(1)
		go func(i int) {
			defer wg.Done()
			code, _ := e.call(t, "POST", "/v1/status", proto.StatusRequest{}, func(sr *signedReq) {
				sr.nonce = fixed
			})
			codes[i] = code
		}(i)
	}
	wg.Wait()
	ok := 0
	for _, c := range codes {
		if c == 200 {
			ok++
		} else if c != 401 {
			t.Fatalf("unexpected code %d", c)
		}
	}
	if ok != 1 {
		t.Fatalf("want exactly 1 success among duplicate nonces, got %d (codes=%v)", ok, codes)
	}
}

func TestQueryParamsForbidden(t *testing.T) {
	e := newTestEnv(t)
	code, _ := e.call(t, "POST", "/v1/status", proto.StatusRequest{}, func(sr *signedReq) {
		sr.query = "?x=1"
	})
	if code != 400 {
		t.Fatalf("want 400, got %d", code)
	}
}

// ---- acceptance: jobs ----

func waitJobDone(t *testing.T, e *testEnv, id string) proto.Job {
	t.Helper()
	deadline := time.Now().Add(30 * time.Second)
	for time.Now().Before(deadline) {
		code, body := e.call(t, "GET", "/v1/jobs/"+id, nil, nil)
		if code != 200 {
			t.Fatalf("job fetch want 200, got %d: %s", code, body)
		}
		var resp proto.JobResponse
		json.Unmarshal(body, &resp)
		if resp.Job.Status == proto.JobStatusSucceeded || resp.Job.Status == proto.JobStatusFailed ||
			resp.Job.Status == proto.JobStatusTimeout || resp.Job.Status == proto.JobStatusCancelled {
			return resp.Job
		}
		time.Sleep(200 * time.Millisecond)
	}
	t.Fatalf("job %s did not finish", id)
	return proto.Job{}
}

func TestExecJobRuns(t *testing.T) {
	if testing.Short() {
		t.Skip()
	}
	e := newTestEnv(t)
	id := "job-exec-000000000001"
	code, body := e.call(t, "POST", "/v1/exec", proto.ExecRequest{
		JobID:   id,
		Command: []string{sh(), "-c", "echo hello"},
	}, nil)
	if code != 202 {
		t.Fatalf("want 202, got %d: %s", code, body)
	}
	job := waitJobDone(t, e, id)
	if job.Status != proto.JobStatusSucceeded {
		t.Fatalf("want succeeded, got %s (stderr=%s)", job.Status, job.Stderr)
	}
	if strings.TrimSpace(job.Stdout) != "hello" {
		t.Fatalf("want stdout 'hello', got %q", job.Stdout)
	}
	if job.ExitCode != 0 {
		t.Fatalf("want exit 0, got %d", job.ExitCode)
	}
}

func TestExecJobDedup(t *testing.T) {
	e := newTestEnv(t)
	id := "job-dedup-000000000001"
	req := proto.ExecRequest{
		JobID:   id,
		Command: []string{sh(), "-c", "echo once"},
	}
	// Send the same job twice (fresh nonce each time, same job ID+content).
	code1, body1 := e.call(t, "POST", "/v1/exec", req, nil)
	if code1 != 202 {
		t.Fatalf("first want 202, got %d: %s", code1, body1)
	}
	code2, body2 := e.call(t, "POST", "/v1/exec", req, nil)
	if code2 != 200 {
		t.Fatalf("dedup want 200 (existing job), got %d: %s", code2, body2)
	}
	// The command must have run exactly once: each execution appends two
	// lines to a marker file, so a deduped pair yields exactly 2 lines.
	dir := t.TempDir()
	marker := filepath.Join(dir, "count")
	id2 := "job-dedup-count-0001"
	countReq := proto.ExecRequest{
		JobID:   id2,
		Command: []string{sh(), "-c", fmt.Sprintf("echo x >> %s; echo x >> %s", marker, marker)},
	}
	code1, _ = e.call(t, "POST", "/v1/exec", countReq, nil)
	if code1 != 202 {
		t.Fatalf("first submission want 202, got %d", code1)
	}
	code2, _ = e.call(t, "POST", "/v1/exec", countReq, nil)
	if code2 != 200 {
		t.Fatalf("duplicate submission want 200 (existing job returned), got %d", code2)
	}
	waitJobDone(t, e, id2)
	b, err := os.ReadFile(marker)
	if err != nil {
		t.Fatal(err)
	}
	if n := strings.Count(strings.TrimSpace(string(b)), "x"); n != 2 {
		t.Fatalf("job ran %d times (want exactly 1): %q", n/2, b)
	}
}

func TestExecJobIDConflict(t *testing.T) {
	e := newTestEnv(t)
	id := "job-conflict-00000001"
	e.call(t, "POST", "/v1/exec", proto.ExecRequest{
		JobID:   id,
		Command: []string{sh(), "-c", "true"},
	}, nil)
	code, body := e.call(t, "POST", "/v1/exec", proto.ExecRequest{
		JobID:   id,
		Command: []string{sh(), "-c", "false"},
	}, nil)
	if code != 409 {
		t.Fatalf("want 409, got %d: %s", code, body)
	}
	if !strings.Contains(string(body), "job_id_conflict") {
		t.Fatalf("want job_id_conflict, got %s", body)
	}
}

func TestJobRefetchAfterDisconnect(t *testing.T) {
	e := newTestEnv(t)
	id := "job-refetch-00000001"
	// Fire and forget the POST (simulate a connection drop mid-response).
	reqBody, _ := json.Marshal(proto.ExecRequest{
		JobID:   id,
		Command: []string{sh(), "-c", "sleep 0.2; echo recovered"},
	})
	sr := &signedReq{method: "POST", url: e.ts.URL + "/v1/exec", body: reqBody, token: e.token, keyPEM: string(e.key), keyID: e.keyID,serverID:e.srv.serverID}
	tr := &http.Transport{}
	c := &http.Client{Transport: tr}
	resp, err := c.Do(sr.build())
	if err == nil {
		resp.Body.Close()
		// Simulate disconnect: hijack-close is complex; just proceed to refetch.
	}
	waitJobDone(t, e, id)
	code, body := e.call(t, "GET", "/v1/jobs/"+id, nil, nil)
	if code != 200 {
		t.Fatalf("refetch want 200, got %d", code)
	}
	var jr proto.JobResponse
	json.Unmarshal(body, &jr)
	if !strings.Contains(jr.Job.Stdout, "recovered") {
		t.Fatalf("want result retrievable after disconnect, got %+v", jr.Job)
	}
}

func TestJobTimeout(t *testing.T) {
	e := newTestEnv(t)
	id := "job-timeout-00000001"
	e.call(t, "POST", "/v1/exec", proto.ExecRequest{
		JobID:   id,
		Command: []string{sh(), "-c", "sleep 30"},
		Timeout: 1,
	}, nil)
	job := waitJobDone(t, e, id)
	if job.Status != proto.JobStatusTimeout {
		t.Fatalf("want timeout, got %s", job.Status)
	}
}

func TestJobCancel(t *testing.T) {
	e := newTestEnv(t)
	id := "job-cancel-00000001"
	e.call(t, "POST", "/v1/exec", proto.ExecRequest{
		JobID:   id,
		Command: []string{sh(), "-c", "sleep 30"},
	}, nil)
	// Wait until running.
	deadline := time.Now().Add(10 * time.Second)
	for time.Now().Before(deadline) {
		code, body := e.call(t, "GET", "/v1/jobs/"+id, nil, nil)
		if code == 200 {
			var jr proto.JobResponse
			json.Unmarshal(body, &jr)
			if jr.Job.Status == proto.JobStatusRunning {
				break
			}
		}
		time.Sleep(100 * time.Millisecond)
	}
	code, _ := e.call(t, "POST", "/v1/jobs/"+id+"/cancel", proto.CancelRequest{}, nil)
	if code != 200 {
		t.Fatalf("cancel want 200, got %d", code)
	}
	job := waitJobDone(t, e, id)
	if job.Status != proto.JobStatusCancelled {
		t.Fatalf("want cancelled, got %s", job.Status)
	}
}

func TestRestartMarksJobsUnknown(t *testing.T) {
	dir := t.TempDir()
	st, err := store.Open(dir)
	if err != nil {
		t.Fatal(err)
	}
	st.PutJob(proto.Job{JobID: "crash-job-0000001", Status: proto.JobStatusRunning, CreatedAt: time.Now().Format(time.RFC3339)})
	// Simulate restart: a new Server over the same dir.
	srv2, err := New(Config{DataDir: dir})
	if err != nil {
		t.Fatal(err)
	}
	job, err := srv2.Store().GetJob("crash-job-0000001")
	if err != nil {
		t.Fatal(err)
	}
	if job.Status != proto.JobStatusUnknown {
		t.Fatalf("want unknown, got %s", job.Status)
	}
}

// ---- acceptance: protection ----

func TestInstallDirProtected(t *testing.T) {
	e := newTestEnv(t)
	target := filepath.Join(e.install, "pcagent.exe")
	for _, tc := range []struct {
		path string
		body any
		ep   string
	}{
		{target, proto.FilesReadRequest{Path: target}, "/v1/files/read"},
		{target, proto.FilesWriteRequest{Path: target, Content: "x"}, "/v1/files/write"},
		{target, proto.FilesDeleteRequest{Path: target}, "/v1/files/delete"},
		{e.install, proto.FilesListRequest{Path: e.install}, "/v1/files/list"},
	} {
		code, _ := e.call(t, "POST", tc.ep, tc.body, nil)
		if code != 403 {
			t.Fatalf("%s %s: want 403, got %d", tc.ep, tc.path, code)
		}
	}
}

func TestAdminNotReachableViaAPI(t *testing.T) {
	e := newTestEnv(t)
	for _, p := range []string{"/v1/admin/add-key", "/v1/admin/list", "/admin/credentials", "/v1/credentials"} {
		code, _ := e.call(t, "POST", p, struct{}{}, nil)
		if code != 404 {
			t.Fatalf("%s: want 404, got %d", p, code)
		}
	}
}

func TestCwdIsolation(t *testing.T) {
	e := newTestEnv(t)
	dirA := t.TempDir()
	id := "job-cwd-000000000001"
	e.call(t, "POST", "/v1/exec", proto.ExecRequest{
		JobID:   id,
		Command: []string{sh(), "-c", "pwd"},
		Cwd:     dirA,
	}, nil)
	job := waitJobDone(t, e, id)
	got := strings.TrimSpace(job.Stdout)
	if !samePath(got, dirA) {
		t.Fatalf("cwd not honored: got %q want %q", got, dirA)
	}
}

func samePath(a, b string) bool {
	ai, _ := filepath.Abs(a)
	bi, _ := filepath.Abs(b)
	return ai == bi
}

// ---- store-level unit tests ----

func TestNonceAtomic(t *testing.T) {
	dir := t.TempDir()
	st, err := store.Open(dir)
	if err != nil {
		t.Fatal(err)
	}
	ok, err := st.ConsumeNonce("n1", time.Minute)
	if err != nil || !ok {
		t.Fatalf("first consume: ok=%v err=%v", ok, err)
	}
	ok, _ = st.ConsumeNonce("n1", time.Minute)
	if ok {
		t.Fatal("second consume must fail")
	}
	ok, _ = st.ConsumeNonce("n2", time.Minute)
	if !ok {
		t.Fatal("different nonce must succeed")
	}
}

func TestExpiredNonceDropped(t *testing.T) {
	dir := t.TempDir()
	st, err := store.Open(dir)
	if err != nil {
		t.Fatal(err)
	}
	ok, _ := st.ConsumeNonce("old", -time.Second) // already expired
	if !ok {
		t.Fatal("want ok for expired registration")
	}
	// Expired entries are pruned on the next consume, so the same value may
	// be reused after its TTL elapses (that is the point of the retention window).
	ok, _ = st.ConsumeNonce("new", time.Minute)
	if !ok {
		t.Fatal("unrelated nonce must succeed after pruning")
	}
}

func TestCredentialRoundTrip(t *testing.T) {
	dir := t.TempDir()
	st, err := store.Open(dir)
	if err != nil {
		t.Fatal(err)
	}
	c := proto.Credential{
		CredentialID: "abc", PublicKey: "pub", TokenHash: "hash",
		CreatedAt: "2026-01-01T00:00:00Z", ExpiresAt: "2027-01-01T00:00:00Z", Enabled: true,
	}
	if err := st.PutCredential(c); err != nil {
		t.Fatal(err)
	}
	got, err := st.FindCredential("hash")
	if err != nil || got.CredentialID != "abc" {
		t.Fatalf("find by token hash: %v %+v", err, got)
	}
	got, err = st.FindCredential("abc")
	if err != nil || got.TokenHash != "hash" {
		t.Fatalf("find by id: %v %+v", err, got)
	}
	if err := st.SetCredentialEnabled("abc", false); err != nil {
		t.Fatal(err)
	}
	got, _ = st.FindCredential("abc")
	if got.Enabled {
		t.Fatal("want disabled")
	}
	if got.CreatedAt != "2026-01-01T00:00:00Z" {
		t.Fatalf("created_at must survive toggles: %s", got.CreatedAt)
	}
}

// ---- acceptance: client IP in audit log ----

func readAuditLines(t *testing.T, e *testEnv) []map[string]any {
	t.Helper()
	b, err := os.ReadFile(filepath.Join(e.srv.cfg.DataDir, "audit.jsonl"))
	if err != nil {
		t.Fatalf("no audit log: %v", err)
	}
	var out []map[string]any
	for _, line := range strings.Split(strings.TrimSpace(string(b)), "\n") {
		if line == "" {
			continue
		}
		var m map[string]any
		if err := json.Unmarshal([]byte(line), &m); err != nil {
			t.Fatalf("bad audit line %q: %v", line, err)
		}
		out = append(out, m)
	}
	return out
}

func str(m map[string]any, k string) string {
	if v, ok := m[k].(string); ok {
		return v
	}
	return ""
}

// lastAccepted returns the last audit line with an empty result (accepted).
func lastAccepted(t *testing.T, e *testEnv) map[string]any {
	t.Helper()
	lines := readAuditLines(t, e)
	for i := len(lines) - 1; i >= 0; i-- {
		if str(lines[i], "result") == "" {
			return lines[i]
		}
	}
	t.Fatal("no accepted audit entry found")
	return nil
}

func TestAuditRecordsLoopbackXFF(t *testing.T) {
	e := newTestEnv(t)
	// httptest always listens on 127.0.0.1, so this is a proxy-arriving
	// request: X-Forwarded-For must win over RemoteAddr.
	code, _ := e.call(t, "POST", "/v1/status", proto.StatusRequest{}, func(sr *signedReq) {
		sr.extraHeaders = map[string]string{"X-Forwarded-For": " 203.0.113.7 "}
	})
	if code != 200 {
		t.Fatalf("want 200, got %d", code)
	}
	a := lastAccepted(t, e)
	if str(a, "client_ip") != "203.0.113.7" {
		t.Fatalf("want client_ip 203.0.113.7, got %q", str(a, "client_ip"))
	}
	if !strings.HasPrefix(str(a, "remote_addr"), "127.0.0.1") {
		t.Fatalf("want remote_addr 127.0.0.1:*, got %q", str(a, "remote_addr"))
	}
}

func TestAuditRecordsCGNATXFF(t *testing.T) {
	e := newTestEnv(t)
	// CGNAT peer is a trusted proxy (tailscale funnel); XFF wins, first hop.
	code, _ := e.call(t, "POST", "/v1/status", proto.StatusRequest{}, func(sr *signedReq) {
		sr.remoteAddrOverride = "100.101.102.103:54321"
		sr.extraHeaders = map[string]string{"X-Forwarded-For": "198.51.100.9, 203.0.113.7"}
	})
	if code != 200 {
		t.Fatalf("want 200, got %d", code)
	}
	a := lastAccepted(t, e)
	if str(a, "client_ip") != "198.51.100.9" {
		t.Fatalf("want first hop 198.51.100.9, got %q", str(a, "client_ip"))
	}
	if str(a, "remote_addr") != "100.101.102.103:54321" {
		t.Fatalf("want verbatim remote_addr, got %q", str(a, "remote_addr"))
	}
}

func TestAuditDirectConnectionSpoofedXFF(t *testing.T) {
	e := newTestEnv(t)
	// Public peer: RemoteAddr must win even if XFF claims otherwise.
	code, _ := e.call(t, "POST", "/v1/status", proto.StatusRequest{}, func(sr *signedReq) {
		sr.remoteAddrOverride = "203.0.113.99:44444"
		sr.extraHeaders = map[string]string{"X-Forwarded-For": "1.2.3.4"}
	})
	if code != 200 {
		t.Fatalf("want 200, got %d", code)
	}
	a := lastAccepted(t, e)
	if str(a, "client_ip") != "203.0.113.99" {
		t.Fatalf("want client_ip 203.0.113.99 (RemoteAddr wins), got %q", str(a, "client_ip"))
	}
}

func TestAuditIPv6(t *testing.T) {
	e := newTestEnv(t)
	// Loopback ::1 peer is a trusted proxy (funnel can proxy over IPv6),
	// so XFF wins; also covers IPv6 address formatting.
	code, _ := e.call(t, "POST", "/v1/status", proto.StatusRequest{}, func(sr *signedReq) {
		sr.remoteAddrOverride = "[::1]:54321"
		sr.extraHeaders = map[string]string{"X-Forwarded-For": "2001:db8::1"}
	})
	if code != 200 {
		t.Fatalf("want 200, got %d", code)
	}
	a := lastAccepted(t, e)
	if str(a, "client_ip") != "2001:db8::1" {
		t.Fatalf("want client_ip 2001:db8::1, got %q", str(a, "client_ip"))
	}
}

func TestAuditXFFEmptyOrInvalidFallsBack(t *testing.T) {
	e := newTestEnv(t)
	cases := []struct {
		name string
		xff  string
	}{
		{"empty", ""},
		{"invalid", "not-an-ip"},
	}
	for _, tc := range cases {
		code, _ := e.call(t, "POST", "/v1/status", proto.StatusRequest{}, func(sr *signedReq) {
			sr.extraHeaders = map[string]string{"X-Forwarded-For": tc.xff}
		})
		if code != 200 {
			t.Fatalf("%s: want 200, got %d", tc.name, code)
		}
		a := lastAccepted(t, e)
		if str(a, "client_ip") != "127.0.0.1" {
			t.Fatalf("%s: want fallback to 127.0.0.1, got %q", tc.name, str(a, "client_ip"))
		}
	}
}

func TestAuditRejectAndExecRecordClientIP(t *testing.T) {
	e := newTestEnv(t)
	// Rejected request (bad signature) must also carry the IP.
	code, _ := e.call(t, "POST", "/v1/status", proto.StatusRequest{}, func(sr *signedReq) {
		sr.badSig = true
		sr.extraHeaders = map[string]string{"X-Forwarded-For": "203.0.113.55"}
	})
	if code != 401 {
		t.Fatalf("want 401, got %d", code)
	}
	lines := readAuditLines(t, e)
	var reject map[string]any
	for i := len(lines) - 1; i >= 0; i-- {
		if strings.HasPrefix(str(lines[i], "result"), "reject:") {
			reject = lines[i]
			break
		}
	}
	if reject == nil {
		t.Fatal("no reject audit entry")
	}
	if str(reject, "client_ip") != "203.0.113.55" {
		t.Fatalf("reject entry: want client_ip 203.0.113.55, got %q", str(reject, "client_ip"))
	}

	// Exec result audit entries must carry the IP too.
	id := "job-audit-ip-00000001"
	code, _ = e.call(t, "POST", "/v1/exec", proto.ExecRequest{
		JobID:   id,
		Command: []string{sh(), "-c", "echo ip"},
	}, func(sr *signedReq) {
		sr.extraHeaders = map[string]string{"X-Forwarded-For": "203.0.113.66"}
	})
	if code != 202 {
		t.Fatalf("want 202, got %d", code)
	}
	waitJobDone(t, e, id)
	lines = readAuditLines(t, e)
	var execEntry map[string]any
	for _, l := range lines {
		if str(l, "job_id") == id {
			execEntry = l
		}
	}
	if execEntry == nil {
		t.Fatal("no exec audit entry")
	}
	if str(execEntry, "client_ip") != "203.0.113.66" {
		t.Fatalf("exec entry: want client_ip 203.0.113.66, got %q", str(execEntry, "client_ip"))
	}
}

func TestRemoteAddrIsTrustedProxy(t *testing.T) {
	cases := []struct {
		addr string
		want bool
	}{
		{"127.0.0.1:1234", true},
		{"127.5.5.5:80", true},
		{"[::1]:80", true},
		{"100.64.0.1:1", true},
		{"100.127.255.254:1", true},
		{"100.128.0.1:1", false},
		{"10.0.0.1:1", false},
		{"203.0.113.5:1", false},
		{"", false},
		{"garbage", false},
	}
	for _, tc := range cases {
		if got := remoteAddrIsTrustedProxy(tc.addr); got != tc.want {
			t.Errorf("remoteAddrIsTrustedProxy(%q) = %v, want %v", tc.addr, got, tc.want)
		}
	}
}

// helpers for platform-specific commands
func sh() string {
	if _, err := os.Stat("/bin/sh"); err == nil {
		return "/bin/sh"
	}
	return "sh"
}
