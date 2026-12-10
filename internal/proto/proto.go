// Package proto holds the wire types shared by pcagent (server) and pcctl (client).
package proto

// ProtocolVersion is the first line of the canonical signing string.
const ProtocolVersion = "pcagent/2"

// ServerIDHeader carries the pinned destination in requests and the verified
// local identity in authenticated responses. It is not a secret.
const ServerIDHeader = "X-Server-Id"

// ValidServerID accepts only canonical 128-bit random IDs (lowercase hex).
func ValidServerID(id string) bool {
	if len(id)!=32{return false}
	for _,c:=range id{if !((c>='0' && c<='9') || (c>='a' && c<='f')){return false}}
	return true
}

// Credential is a registered authentication unit.
// The server stores only TokenHash, never the plaintext token.
type Credential struct {
	CredentialID string `json:"credential_id"`
	PublicKey    string `json:"public_key"` // base64 (ed25519 public key)
	TokenHash    string `json:"token_hash"` // hex SHA-256 of the plaintext token
	CreatedAt    string `json:"created_at"` // RFC3339
	ExpiresAt    string `json:"expires_at"` // RFC3339
	Enabled      bool   `json:"enabled"`
}

// ---- request bodies (all endpoints are POST with a JSON body; no query params) ----

type StatusRequest struct{}

type FilesListRequest struct {
	Path string `json:"path"`
}

type FilesReadRequest struct {
	Path string `json:"path"`
}

type FilesWriteRequest struct {
	Path    string `json:"path"`
	Content string `json:"content"` // text content; binary is out of scope for v1
	Mkdir   bool   `json:"mkdir"`   // create parent directories
}

type FilesDeleteRequest struct {
	Path string `json:"path"`
}

type ExecRequest struct {
	JobID   string   `json:"job_id"`
	Command []string `json:"command"`
	Cwd     string   `json:"cwd"`
	Timeout int      `json:"timeout"` // seconds; 0 => server default
}

type CancelRequest struct{}

// ---- responses ----

type StatusResponse struct {
	Protocol      string `json:"protocol"`
	ServerID string `json:"server_id"`
	UptimeSeconds int64  `json:"uptime_seconds"`
	ActiveJobs    int    `json:"active_jobs"`
	MaxJobs       int    `json:"max_jobs"`
	Time          string `json:"time"` // RFC3339
}

type FilesListEntry struct {
	Name    string `json:"name"`
	Path    string `json:"path"`
	IsDir   bool   `json:"is_dir"`
	Size    int64  `json:"size"`
	ModTime string `json:"mod_time"` // RFC3339
}

type FilesListResponse struct {
	Path    string           `json:"path"`
	Entries []FilesListEntry `json:"entries"`
}

type FilesReadResponse struct {
	Path    string `json:"path"`
	Content string `json:"content"`
	Size    int64  `json:"size"`
}

type FilesWriteResponse struct {
	Path string `json:"path"`
	Size int64  `json:"size"`
}

type FilesDeleteResponse struct {
	Path string `json:"path"`
}

// Job statuses.
const (
	JobStatusPending   = "pending"
	JobStatusRunning   = "running"
	JobStatusSucceeded = "succeeded"
	JobStatusFailed    = "failed"
	JobStatusCancelled = "cancelled"
	JobStatusTimeout   = "timeout"
	JobStatusUnknown   = "unknown" // server died mid-job; never auto-retried
)

// Job is a persisted job record.
type Job struct {
	JobID       string   `json:"job_id"`
	Kind        string   `json:"kind"` // "exec"
	Command     []string `json:"command"`
	Cwd         string   `json:"cwd"`
	Status      string   `json:"status"`
	Stdout      string   `json:"stdout"`
	Stderr      string   `json:"stderr"`
	ExitCode    int      `json:"exit_code"`
	StartedAt   string   `json:"started_at"`  // RFC3339, empty if not started
	EndedAt     string   `json:"ended_at"`    // RFC3339, empty if not finished
	CreatedAt   string   `json:"created_at"`  // RFC3339
	Fingerprint string   `json:"fingerprint"` // SHA-256 hex of canonical request content
}

type JobListResponse struct {
	Jobs []Job `json:"jobs"`
}

type JobResponse struct {
	Job Job `json:"job"`
}

// ErrorResponse is returned with a non-2xx status.
type ErrorResponse struct {
	Error string `json:"error"`
	Code  string `json:"code"`
}
