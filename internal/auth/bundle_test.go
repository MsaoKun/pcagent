package auth

import (
	"testing"
	"time"
)

func TestBundlePairing(t *testing.T) {
	priv, pub, err := NewKeyPair()
	if err != nil { t.Fatal(err) }
	_, other, err := NewKeyPair()
	if err != nil { t.Fatal(err) }
	exp := time.Now().UTC().Add(time.Hour).Truncate(time.Second)
	token, err := NewBundleToken(priv, exp)
	if err != nil { t.Fatal(err) }
	got, bound, err := BundleExpiry(pub, token)
	if err != nil || !bound || !got.Equal(exp) { t.Fatal("valid bundle rejected") }
	if _, _, err := BundleExpiry(other, token); err == nil { t.Fatal("mixed key/token accepted") }
	if _, _, err := BundleExpiry(pub, token+"x"); err == nil { t.Fatal("tampered token accepted") }
	if _, bound, err := BundleExpiry(pub, "legacy"); bound || err != nil { t.Fatal("legacy misclassified") }
}
