// Package auth implements the pcagent/2 request signing scheme:
// Ed25519 signature over a canonical string, bearer token hashed with SHA-256,
// timestamp window, nonce replay protection, key expiry enforcement.
package auth

import (
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/hex"
	"encoding/pem"
	"errors"
	"fmt"
	"strconv"
	"strings"
	"time"

	"pcagent/internal/proto"
)

// TimestampWindow is the accepted clock skew in seconds (spec: ±60s).
const TimestampWindow = 60

// NonceTTL is how long nonces are kept for replay detection (spec: 5 minutes).
const NonceTTL = 5 * time.Minute

// Canonical builds the string that is signed.
// Lines: protocol / method / host / path / sha256(body) / timestamp / nonce / sha256(token) / key-id / destination-server-id
func Canonical(method, host, path string, body []byte, timestamp, nonce, token, keyID, serverID string) string {
	th := sha256.Sum256([]byte(token))
	bh := sha256.Sum256(body)
	return strings.Join([]string{
		proto.ProtocolVersion,
		method,
		host,
		path,
		hex.EncodeToString(bh[:]),
		timestamp,
		nonce,
		hex.EncodeToString(th[:]),
		keyID,
		serverID,
	}, "\n")
}

// Sign signs the canonical string with key and returns base64 signature.
func Sign(key ed25519.PrivateKey, canonical string) string {
	return base64.StdEncoding.EncodeToString(ed25519.Sign(key, []byte(canonical)))
}

// Verify checks a base64 signature against the canonical string.
func Verify(pub ed25519.PublicKey, canonical, sigB64 string) bool {
	sig, err := base64.StdEncoding.DecodeString(sigB64)
	if err != nil {
		return false
	}
	return ed25519.Verify(pub, []byte(canonical), sig)
}

// HashToken returns hex SHA-256 of the token.
func HashToken(token string) string {
	h := sha256.Sum256([]byte(token))
	return hex.EncodeToString(h[:])
}

// NewToken generates a cryptographically secure random token (32 bytes, base64url).
func NewToken() (string, error) {
	b := make([]byte, 32)
	if _, err := rand.Read(b); err != nil {
		return "", err
	}
	return base64.RawURLEncoding.EncodeToString(b), nil
}

// NewKeyPair generates an Ed25519 key pair.
func NewKeyPair() (ed25519.PrivateKey, ed25519.PublicKey, error) {
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		return nil, nil, err
	}
	return priv, pub, nil
}

// ParsePrivateKey reads an ed25519 private key. Accepts:
//   - PEM PKCS8 ("-----BEGIN PRIVATE KEY-----")
//   - base64 of the raw 32-byte seed
func ParsePrivateKey(data string) (ed25519.PrivateKey, error) {
	s := strings.TrimSpace(data)
	if s == "" {
		return nil, errors.New("empty private key")
	}
	if strings.Contains(s, "BEGIN") {
		blk, _ := pem.Decode([]byte(s))
		if blk == nil {
			return nil, errors.New("invalid PEM block")
		}
		k, err := x509.ParsePKCS8PrivateKey(blk.Bytes)
		if err != nil {
			return nil, fmt.Errorf("parse private key PEM: %w", err)
		}
		priv, ok := k.(ed25519.PrivateKey)
		if !ok {
			return nil, errors.New("key is not ed25519")
		}
		return priv, nil
	}
	clean := strings.Join(strings.Fields(s), "")
	if raw, err := base64.StdEncoding.DecodeString(clean); err == nil && len(raw) == ed25519.SeedSize {
		return ed25519.NewKeyFromSeed(raw), nil
	}
	return nil, errors.New("invalid private key: expected PEM (PKCS8) or base64 of 32-byte seed")
}

// FormatPrivateKey renders a private key as PEM PKCS8.
func FormatPrivateKey(key ed25519.PrivateKey) string {
	der, err := x509.MarshalPKCS8PrivateKey(key)
	if err != nil {
		return ""
	}
	return string(pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: der}))
}

// PublicKeyString formats an ed25519 public key as base64 of the raw 32 bytes.
func PublicKeyString(pub ed25519.PublicKey) string {
	return base64.StdEncoding.EncodeToString(pub)
}

// ParsePublicKey parses a base64 (raw 32 bytes) or PEM (PKIX) public key.
func ParsePublicKey(s string) (ed25519.PublicKey, error) {
	s = strings.TrimSpace(s)
	if strings.Contains(s, "BEGIN") {
		blk, _ := pem.Decode([]byte(s))
		if blk == nil {
			return nil, errors.New("invalid PEM block")
		}
		k, err := x509.ParsePKIXPublicKey(blk.Bytes)
		if err != nil {
			return nil, fmt.Errorf("parse public key PEM: %w", err)
		}
		pub, ok := k.(ed25519.PublicKey)
		if !ok {
			return nil, errors.New("key is not ed25519")
		}
		return pub, nil
	}
	clean := strings.Join(strings.Fields(s), "")
	raw, err := base64.StdEncoding.DecodeString(clean)
	if err != nil {
		return nil, fmt.Errorf("invalid public key: %w", err)
	}
	if len(raw) != ed25519.PublicKeySize {
		return nil, fmt.Errorf("invalid public key length: %d", len(raw))
	}
	return ed25519.PublicKey(raw), nil
}

// CredentialID derives a credential ID from the public key (sha256 hex, first 16 hex chars).
func CredentialID(pub ed25519.PublicKey) string {
	h := sha256.Sum256(pub)
	return hex.EncodeToString(h[:8])
}

// NowTimestamp returns the current Unix time in seconds as a string.
func NowTimestamp() string { return strconv.FormatInt(time.Now().Unix(), 10) }

// NewNonce returns a random hex nonce (16 bytes).
func NewNonce() (string, error) {
	b := make([]byte, 16)
	if _, err := rand.Read(b); err != nil {
		return "", err
	}
	return hex.EncodeToString(b), nil
}
