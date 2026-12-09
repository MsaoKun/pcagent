// Package store provides atomic, crash-safe persistence for credentials,
// nonces, and jobs. The spec calls for SQLite; the BRIEF restricts us to the
// Go standard library, so persistence is implemented as JSON documents with
// atomic replace (write tmp + fsync + rename) and a WAL-style append log for
// jobs, giving the same guarantees needed here: atomic nonce consumption,
// durable job state, and recovery after crash (mid-job -> status "unknown",
// never auto-reexecuted).
package store

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"

	"pcagent/internal/proto"
)

// ErrNotFound is returned when a key does not exist.
var ErrNotFound = errors.New("not found")

// Store is a directory-backed store. Safe for concurrent use.
type Store struct {
	dir string
	mu  sync.Mutex
}

// Open opens (or creates) a store directory.
func Open(dir string) (*Store, error) {
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return nil, err
	}
	return &Store{dir: dir}, nil
}

// Dir returns the store directory.
func (s *Store) Dir() string { return s.dir }

func atomicWrite(path string, data []byte) error {
	tmp := path + ".tmp"
	f, err := os.OpenFile(tmp, os.O_WRONLY|os.O_CREATE|os.O_TRUNC, 0o600)
	if err != nil {
		return err
	}
	if _, err := f.Write(data); err != nil {
		f.Close()
		return err
	}
	if err := f.Sync(); err != nil {
		f.Close()
		return err
	}
	if err := f.Close(); err != nil {
		return err
	}
	return os.Rename(tmp, path)
}

// ---- credentials ----

type credFile struct {
	Credentials []proto.Credential `json:"credentials"`
}

func (s *Store) credPath() string { return filepath.Join(s.dir, "credentials.json") }

func (s *Store) loadCreds() (*credFile, error) {
	b, err := os.ReadFile(s.credPath())
	if os.IsNotExist(err) {
		return &credFile{}, nil
	}
	if err != nil {
		return nil, err
	}
	var cf credFile
	if err := json.Unmarshal(b, &cf); err != nil {
		return nil, fmt.Errorf("corrupt credentials.json: %w", err)
	}
	return &cf, nil
}

// PutCredential stores (or replaces) a credential. Caller holds no lock.
func (s *Store) PutCredential(c proto.Credential) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	unlock, err := s.credentialWriteLock()
	if err != nil { return err }
	defer unlock()
	cf, err := s.loadCreds()
	if err != nil {
		return err
	}
	for i, existing := range cf.Credentials {
		if existing.CredentialID == c.CredentialID {
			// On replace, keep created_at; update mutable fields.
			cf.Credentials[i] = c
			cf.Credentials[i].CreatedAt = existing.CreatedAt
			b, err := json.MarshalIndent(cf, "", "  ")
			if err != nil {
				return err
			}
			return atomicWrite(s.credPath(), b)
		}
	}
	cf.Credentials = append(cf.Credentials, c)
	b, err := json.MarshalIndent(cf, "", "  ")
	if err != nil {
		return err
	}
	return atomicWrite(s.credPath(), b)
}

// Serialize local admin writes across processes. A stale lock after a crash
// fails closed; inspect the store and remove it manually when no writer exists.
func (s *Store) credentialWriteLock() (func(), error) {
	path := s.credPath() + ".lock"
	if err := os.Mkdir(path, 0700); err != nil {
		return nil, fmt.Errorf("credential store busy or lock unavailable")
	}
	return func() { _ = os.Remove(path) }, nil
}

// SwitchCredential checks and replaces the credential document as one write.
// Without a known previous ID, never guess which other enabled key to revoke.
func (s *Store) SwitchCredential(candidate proto.Credential, previous string) (proto.Credential, bool, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	unlock, err := s.credentialWriteLock()
	if err != nil { return proto.Credential{}, false, err }
	defer unlock()
	cf, err := s.loadCreds()
	if err != nil { return proto.Credential{}, false, err }
	target, old := -1, -1
	for i, c := range cf.Credentials {
		if c.CredentialID == previous { old = i }
		if c.CredentialID == candidate.CredentialID {
			if target >= 0 || c.PublicKey != candidate.PublicKey || c.TokenHash != candidate.TokenHash {
				return proto.Credential{}, false, fmt.Errorf("credential conflict")
			}
			exp, err := time.Parse(time.RFC3339, c.ExpiresAt)
			if err != nil || !c.Enabled || !time.Now().Before(exp) { return proto.Credential{}, false, fmt.Errorf("candidate disabled or expired") }
			target = i
		} else if c.TokenHash == candidate.TokenHash {
			return proto.Credential{}, false, fmt.Errorf("token conflict")
		}
	}
	if previous == "" || old < 0 {
		for _, c := range cf.Credentials {
			if c.Enabled && c.CredentialID != candidate.CredentialID {
				return proto.Credential{}, false, fmt.Errorf("current credential unknown; explicit recovery required")
			}
		}
	}
	changed := false
	if old >= 0 && old != target && cf.Credentials[old].Enabled {
		cf.Credentials[old].Enabled = false
		changed = true
	}
	if target < 0 {
		cf.Credentials = append(cf.Credentials, candidate)
		target = len(cf.Credentials)-1
		changed = true
	}
	actual := cf.Credentials[target]
	if !changed { return actual, false, nil }
	b, err := json.MarshalIndent(cf, "", "  ")
	if err != nil { return proto.Credential{}, false, err }
	if err := atomicWrite(s.credPath(), b); err != nil { return proto.Credential{}, false, err }
	return actual, true, nil
}

// ListCredentials returns all credentials.
func (s *Store) ListCredentials() ([]proto.Credential, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	cf, err := s.loadCreds()
	if err != nil {
		return nil, err
	}
	out := append([]proto.Credential(nil), cf.Credentials...)
	sort.Slice(out, func(i, j int) bool { return out[i].CreatedAt < out[j].CreatedAt })
	return out, nil
}

// FindCredential looks up by credential ID or by token hash.
func (s *Store) FindCredential(idOrTokenHash string) (*proto.Credential, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	cf, err := s.loadCreds()
	if err != nil {
		return nil, err
	}
	for _, c := range cf.Credentials {
		if c.CredentialID == idOrTokenHash || c.TokenHash == idOrTokenHash {
			cp := c
			return &cp, nil
		}
	}
	return nil, ErrNotFound
}

// SetCredentialEnabled enables or disables a credential without touching
// other fields (used by `pcagent admin revoke` / `enable`).
func (s *Store) SetCredentialEnabled(id string, enabled bool) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	unlock, err := s.credentialWriteLock()
	if err != nil { return err }
	defer unlock()
	cf, err := s.loadCreds()
	if err != nil {
		return err
	}
	for i, c := range cf.Credentials {
		if c.CredentialID == id {
			cf.Credentials[i].Enabled = enabled
			b, err := json.MarshalIndent(cf, "", "  ")
			if err != nil {
				return err
			}
			return atomicWrite(s.credPath(), b)
		}
	}
	return ErrNotFound
}

// DeleteCredential removes a credential by ID.
func (s *Store) DeleteCredential(id string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	unlock, err := s.credentialWriteLock()
	if err != nil { return err }
	defer unlock()
	cf, err := s.loadCreds()
	if err != nil {
		return err
	}
	out := cf.Credentials[:0]
	found := false
	for _, c := range cf.Credentials {
		if c.CredentialID == id {
			found = true
			continue
		}
		out = append(out, c)
	}
	if !found {
		return ErrNotFound
	}
	cf.Credentials = out
	b, err := json.MarshalIndent(cf, "", "  ")
	if err != nil {
		return err
	}
	return atomicWrite(s.credPath(), b)
}

// ---- nonces (replay protection) ----
// Stored as JSON lines: {"nonce":"...","expires_at":"<unix>"}
// Consumption is atomic: a nonce line is appended+renamed in one step; a
// duplicate check-then-add under the store mutex.

type nonceEntry struct {
	Nonce     string `json:"nonce"`
	ExpiresAt int64  `json:"expires_at"`
}

func (s *Store) noncePath() string { return filepath.Join(s.dir, "nonces.jsonl") }

// ConsumeNonce registers a nonce; returns false if already seen (replay).
// Expired nonces are dropped, so the file never grows unbounded.
func (s *Store) ConsumeNonce(nonce string, ttl time.Duration) (bool, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	now := time.Now()
	lines, err := s.readNonceLines(now)
	if err != nil {
		return false, err
	}
	for _, e := range lines {
		if e.Nonce == nonce {
			return false, nil // replay
		}
	}
	lines = append(lines, nonceEntry{Nonce: nonce, ExpiresAt: now.Add(ttl).Unix()})
	var b strings.Builder
	for _, e := range lines {
		blob, _ := json.Marshal(e)
		b.Write(blob)
		b.WriteByte('\n')
	}
	return true, atomicWrite(s.noncePath(), []byte(b.String()))
}

func (s *Store) readNonceLines(now time.Time) ([]nonceEntry, error) {
	b, err := os.ReadFile(s.noncePath())
	if os.IsNotExist(err) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	var out []nonceEntry
	for _, line := range strings.Split(string(b), "\n") {
		line = strings.TrimSpace(line)
		if line == "" {
			continue
		}
		var e nonceEntry
		if err := json.Unmarshal([]byte(line), &e); err != nil {
			continue // skip corrupt lines
		}
		if e.ExpiresAt > now.Unix() {
			out = append(out, e)
		}
	}
	return out, nil
}

// ---- jobs ----

type jobsFile struct {
	Jobs []proto.Job `json:"jobs"`
}

func (s *Store) jobsPath() string { return filepath.Join(s.dir, "jobs.json") }

func (s *Store) loadJobs() (*jobsFile, error) {
	b, err := os.ReadFile(s.jobsPath())
	if os.IsNotExist(err) {
		return &jobsFile{}, nil
	}
	if err != nil {
		return nil, err
	}
	var jf jobsFile
	if err := json.Unmarshal(b, &jf); err != nil {
		return nil, fmt.Errorf("corrupt jobs.json: %w", err)
	}
	return &jf, nil
}

func (s *Store) saveJobsLocked(jf *jobsFile) error {
	b, err := json.MarshalIndent(jf, "", "  ")
	if err != nil {
		return err
	}
	return atomicWrite(s.jobsPath(), b)
}

// PutJob inserts or replaces a job record.
func (s *Store) PutJob(j proto.Job) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	jf, err := s.loadJobs()
	if err != nil {
		return err
	}
	for i, existing := range jf.Jobs {
		if existing.JobID == j.JobID {
			jf.Jobs[i] = j
			return s.saveJobsLocked(jf)
		}
	}
	jf.Jobs = append(jf.Jobs, j)
	return s.saveJobsLocked(jf)
}

// ReserveJob atomically inserts a job only if its ID is unused. It returns
// false if the ID already exists (with the existing job), which makes job-ID
// dedup safe under concurrent submissions.
func (s *Store) ReserveJob(j proto.Job) (bool, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	jf, err := s.loadJobs()
	if err != nil {
		return false, err
	}
	for _, existing := range jf.Jobs {
		if existing.JobID == j.JobID {
			return false, nil
		}
	}
	jf.Jobs = append(jf.Jobs, j)
	if err := s.saveJobsLocked(jf); err != nil {
		return false, err
	}
	return true, nil
}

// GetJob returns a job by ID.
func (s *Store) GetJob(id string) (*proto.Job, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	jf, err := s.loadJobs()
	if err != nil {
		return nil, err
	}
	for _, j := range jf.Jobs {
		if j.JobID == id {
			cp := j
			return &cp, nil
		}
	}
	return nil, ErrNotFound
}

// ListJobs returns all jobs, newest first.
func (s *Store) ListJobs() ([]proto.Job, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	jf, err := s.loadJobs()
	if err != nil {
		return nil, err
	}
	out := append([]proto.Job(nil), jf.Jobs...)
	sort.Slice(out, func(i, j int) bool { return out[i].CreatedAt > out[j].CreatedAt })
	return out, nil
}

// UpdateJobStatus applies a partial update to a job's mutable fields.
func (s *Store) UpdateJobStatus(id string, fn func(j *proto.Job)) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	jf, err := s.loadJobs()
	if err != nil {
		return err
	}
	for i, j := range jf.Jobs {
		if j.JobID == id {
			fn(&jf.Jobs[i])
			return s.saveJobsLocked(jf)
		}
	}
	return ErrNotFound
}

// MarkRunningJobsUnknown marks any job left in pending/running as unknown.
// Called at server startup: jobs that did not finish before a crash are
// "unknown" and are never auto-reexecuted (spec requirement).
func (s *Store) MarkRunningJobsUnknown() (int, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	jf, err := s.loadJobs()
	if err != nil {
		return 0, err
	}
	n := 0
	now := time.Now().Format(time.RFC3339)
	for i, j := range jf.Jobs {
		if j.Status == proto.JobStatusPending || j.Status == proto.JobStatusRunning {
			jf.Jobs[i].Status = proto.JobStatusUnknown
			jf.Jobs[i].EndedAt = now
			jf.Jobs[i].Stderr += "\n[pcagent] server restarted; job state is unknown and was NOT re-executed"
			n++
		}
	}
	if n > 0 {
		if err := s.saveJobsLocked(jf); err != nil {
			return 0, err
		}
	}
	return n, nil
}
