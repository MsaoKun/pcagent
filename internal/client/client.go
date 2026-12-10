// Package client implements the pcctl side: config loading, key/token loading
// with strict permission checks, request signing, and no-redirect HTTP.
package client

import (
	"bytes"
	"crypto/ed25519"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"time"

	"pcagent/internal/auth"
	"pcagent/internal/proto"
)

// DefaultKeyFile / DefaultTokenFile follow the spec's tmp-based workflow.
const DefaultKeyFile = "/tmp/pcctl/client.key"
const DefaultTokenFile = "/tmp/pcctl/token"

// ErrNoKey is returned when the key file is missing; the message tells the
// user to copy it from Drive (pcctl must never look elsewhere or persist it).
var ErrNoKey = errors.New("key file not found: copy it from Google Drive to /tmp/pcctl/client.key (chmod 600)")

// Config is ~/.config/pcctl/config.json.
type Config struct {
	URL   string `json:"url"`
	KeyID string `json:"key_id"`
	ServerID string `json:"server_id"`
}

// LoadConfig reads the config file. URL is required; key_id is optional —
// when it is absent, the key ID is derived from the key file itself
// (CredentialID of the public key), so a key rotation needs no config edit.
// When key_id is present it must match the key file (checked per request).
func LoadConfig(path string) (*Config, error) {
	b, err := os.ReadFile(path)
	if err != nil {
		return nil, fmt.Errorf("config file %s: %w", path, err)
	}
	var c Config
	if err := json.Unmarshal(b, &c); err != nil {
		return nil, fmt.Errorf("bad config %s: %w", path, err)
	}
	if strings.TrimSpace(c.URL) == "" {
		return nil, errors.New("config: url is required")
	}
	if !proto.ValidServerID(c.ServerID) {
		return nil, errors.New("config: server_id must be the full 32-character lowercase hex ID copied from the intended PC locally; no automatic remote enrollment")
	}
	return &c, nil
}

// DefaultConfigPath returns ~/.config/pcctl/config.json.
func DefaultConfigPath() (string, error) {
	home, err := os.UserHomeDir()
	if err != nil {
		return "", err
	}
	return filepath.Join(home, ".config", "pcctl", "config.json"), nil
}

// KeyToken holds the loaded credential material.
type KeyToken struct {
	Key   ed25519.PrivateKey
	Token string
}

// LoadKeyToken loads the private key and token with strict checks on
// Unix-like systems:
//   - paths come from PCCTL_KEY_FILE / PCCTL_TOKEN_FILE or the /tmp defaults
//   - the /tmp/pcctl directory must be 700
//   - key and token files must be 600
// On Windows the permission checks are skipped: Windows has no Unix mode
// bits (Go synthesises 0666 for ordinary files), so the 600 check could
// never pass there. The files still live in per-user locations.
func LoadKeyToken() (*KeyToken, error) {
	keyPath := envOr("PCCTL_KEY_FILE", DefaultKeyFile)
	tokPath := envOr("PCCTL_TOKEN_FILE", DefaultTokenFile)
	enforcePerms := runtime.GOOS != "windows"

	if enforcePerms {
		dir := filepath.Dir(keyPath)
		if fi, err := os.Stat(dir); err == nil && fi.IsDir() {
			if perm := fi.Mode().Perm(); perm != 0o700 {
				return nil, fmt.Errorf("%s has permissions %o; must be 700 (chmod 700 %s)", dir, perm, dir)
			}
		}
	}

	keyData, err := os.ReadFile(keyPath)
	if err != nil {
		if os.IsNotExist(err) {
			return nil, ErrNoKey
		}
		return nil, err
	}
	checkPerm := func(path string, fi os.FileInfo) error {
		if perm := fi.Mode().Perm(); perm != 0o600 {
			return fmt.Errorf("%s has permissions %o; must be 600 (chmod 600 %s)", path, perm, path)
		}
		return nil
	}
	if enforcePerms {
		if fi, err := os.Stat(keyPath); err == nil {
			if err := checkPerm(keyPath, fi); err != nil {
				return nil, err
			}
		}
	}
	tokData, err := os.ReadFile(tokPath)
	if err != nil {
		if os.IsNotExist(err) {
			return nil, fmt.Errorf("token file not found: copy it from Google Drive to %s (chmod 600)", tokPath)
		}
		return nil, err
	}
	if enforcePerms {
		if fi, err := os.Stat(tokPath); err == nil {
			if err := checkPerm(tokPath, fi); err != nil {
				return nil, err
			}
		}
	}

	key, err := auth.ParsePrivateKey(string(keyData))
	if err != nil {
		return nil, fmt.Errorf("key file %s: %w", keyPath, err)
	}
	token := strings.TrimSpace(string(tokData))
	if token == "" {
		return nil, fmt.Errorf("token file %s is empty", tokPath)
	}
	return &KeyToken{Key: key, Token: token}, nil
}

func envOr(k, def string) string {
	if v := os.Getenv(k); v != "" {
		return v
	}
	return def
}

// Client talks to the pcagent server. It never follows redirects and never
// sends credentials to any host other than the configured URL.
type Client struct {
	Cfg  *Config
	Auth *KeyToken
	http *http.Client
}

// NewClient builds a client from config path and key/token.
func NewClient(cfgPath string, auth *KeyToken) (*Client, error) {
	cfg, err := LoadConfig(cfgPath)
	if err != nil {
		return nil, err
	}
	// Redirects must not be followed (spec).
	noRedirect := &http.Client{
		CheckRedirect: func(req *http.Request, via []*http.Request) error {
			return http.ErrUseLastResponse
		},
		Timeout: 60 * time.Second,
	}
	return &Client{Cfg: cfg, Auth: auth, http: noRedirect}, nil
}

// noRedirectClient is the client used for retries too.
func (c *Client) do(req *http.Request) (*http.Response, error) {
	return c.http.Do(req)
}

// Post signs and sends a POST request; returns body bytes and status code.
// onRetry is unused here; callers implement retry by re-invoking with a fresh
// nonce (retryPolicy lives in cmd/pcctl).
func (c *Client) Post(path string, body []byte) (int, []byte, error) {
	return c.send(http.MethodPost, path, body, false)
}

func (c *Client) Get(path string) (int, []byte, error) {
	return c.send(http.MethodGet, path, nil, true)
}

func (c *Client) send(method, path string, body []byte, get bool) (int, []byte, error) {
	if !proto.ValidServerID(c.Cfg.ServerID){return 0,nil,errors.New("missing or invalid pinned server_id")}
	if body == nil {
		body = []byte("{}")
	}
	// For GET requests there is no body on the wire; the canonical string
	// must use the empty body, matching what the server sees.
	canonBody := body
	if get {
		canonBody = []byte{}
	}
	nonce, err := auth.NewNonce()
	if err != nil {
		return 0, nil, err
	}
	ts := auth.NowTimestamp()
	keyID := auth.CredentialID(c.Auth.Key.Public().(ed25519.PublicKey))
	// The key ID is derived from the key file. A key_id in the config is
	// only a consistency check: when present it must match, when absent
	// the derived ID is used (so a key rotation needs no config edit).
	if c.Cfg.KeyID != "" && c.Cfg.KeyID != keyID {
		return 0, nil, fmt.Errorf("key id mismatch: key file gives %s but config says %s (remove the key_id line from the config to use the key file's id)", keyID, c.Cfg.KeyID)
	}

	var req *http.Request
	var err2 error
	if get {
		req, err2 = http.NewRequest(method, c.Cfg.URL+path, nil)
	} else {
		req, err2 = http.NewRequest(method, c.Cfg.URL+path, bytes.NewReader(body))
	}
	if err2 != nil {
		return 0, nil, err2
	}

	canon := auth.Canonical(method, hostOf(c.Cfg.URL), path, canonBody, ts, nonce, c.Auth.Token, keyID, c.Cfg.ServerID)
	sig := auth.Sign(c.Auth.Key, canon)

	req.Header.Set("Authorization", "Bearer "+c.Auth.Token)
	req.Header.Set("X-Key-Id", keyID)
	req.Header.Set(proto.ServerIDHeader,c.Cfg.ServerID)
	req.Header.Set("X-Timestamp", ts)
	req.Header.Set("X-Nonce", nonce)
	req.Header.Set("X-Signature", sig)
	if !get {
		req.Header.Set("Content-Type", "application/json")
	}

	resp, err := c.do(req)
	if err != nil {
		return 0, nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode>=200 && resp.StatusCode<300 {
		ids:=resp.Header.Values(proto.ServerIDHeader)
		if len(ids)!=1 || ids[0]!=c.Cfg.ServerID{return 0,nil,errors.New("response server_id mismatch; verify the destination locally")}
	}
	data, err := io.ReadAll(io.LimitReader(resp.Body, 16<<20))
	if err != nil {
		return resp.StatusCode, nil, err
	}
	return resp.StatusCode, data, nil
}

func hostOf(rawURL string) string {
	// Extract host[:port] from the configured URL.
	s := strings.TrimPrefix(strings.TrimPrefix(rawURL, "https://"), "http://")
	if i := strings.IndexByte(s, '/'); i >= 0 {
		s = s[:i]
	}
	return s
}

// DecodeError extracts the server's error message if the body is an ErrorResponse.
func DecodeError(status int, body []byte) error {
	var e struct {
		Error string `json:"error"`
		Code  string `json:"code"`
	}
	if json.Unmarshal(body, &e) == nil && e.Error != "" {
		return fmt.Errorf("%s (%s, HTTP %d)", e.Error, e.Code, status)
	}
	return fmt.Errorf("HTTP %d: %s", status, strings.TrimSpace(string(body)))
}

var _ = strconv.Itoa
var _ = json.Marshal
