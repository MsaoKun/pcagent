package auth

import (
	"crypto/ed25519"
	"encoding/base64"
	"errors"
	"strings"
	"time"
)

// A v1 bundle token is still an opaque bearer token on the wire. Its signed
// expiry and random component let a different PC detect a mixed Drive pair
// without contacting the issuing server or storing a third file.
const BundlePrefix = "pcagent1."

func NewBundleToken(priv ed25519.PrivateKey, expires time.Time) (string, error) {
	random, err := NewToken()
	if err != nil { return "", err }
	exp := base64.RawURLEncoding.EncodeToString([]byte(expires.UTC().Format(time.RFC3339)))
	body := BundlePrefix + exp + "." + random
	sig := ed25519.Sign(priv, []byte(body))
	return body + "." + base64.RawURLEncoding.EncodeToString(sig), nil
}

// Legacy tokens cannot prove pairing, but are still valid for authentication.
func BundleExpiry(pub ed25519.PublicKey, token string) (time.Time, bool, error) {
	if !strings.HasPrefix(token, BundlePrefix) { return time.Time{}, false, nil }
	parts := strings.Split(token, ".")
	bad := errors.New("invalid or mismatched key bundle")
	if len(parts) != 4 { return time.Time{}, true, bad }
	expBytes, err := base64.RawURLEncoding.DecodeString(parts[1])
	if err != nil { return time.Time{}, true, bad }
	exp, err := time.Parse(time.RFC3339, string(expBytes))
	if err != nil { return time.Time{}, true, bad }
	random, err := base64.RawURLEncoding.DecodeString(parts[2])
	if err != nil || len(random) != 32 { return time.Time{}, true, bad }
	sig, err := base64.RawURLEncoding.DecodeString(parts[3])
	if err != nil || !ed25519.Verify(pub, []byte(strings.Join(parts[:3], ".")), sig) {
		return time.Time{}, true, bad
	}
	return exp, true, nil
}
