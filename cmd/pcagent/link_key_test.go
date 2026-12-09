package main

import (
	"flag"
	"os"
	"path/filepath"
	"testing"
	"time"

	"pcagent/internal/auth"
	"pcagent/internal/store"
)

func TestLinkKeyPreservesRegistration(t *testing.T) {
	root := t.TempDir()
	dir := filepath.Join(root, "data")
	key := filepath.Join(root, "client.key")
	token := filepath.Join(root, "token")
	priv, pub, err := auth.NewKeyPair()
	if err != nil { t.Fatal(err) }
	tok, err := auth.NewToken()
	if err != nil { t.Fatal(err) }
	if err := os.WriteFile(key, []byte(auth.FormatPrivateKey(priv)), 0600); err != nil { t.Fatal(err) }
	if err := os.WriteFile(token, []byte(tok), 0600); err != nil { t.Fatal(err) }
	run := func(extra ...string) error {
		fs := flag.NewFlagSet("link-key", flag.ContinueOnError)
		fs.String("data-dir", dir, "")
		return runLinkKey(fs, append([]string{"--key-file", key, "--token-file", token}, extra...))
	}
	if err := run("--check"); err != nil { t.Fatal(err) }
	if _, err := os.Stat(dir); !os.IsNotExist(err) { t.Fatal("check created store") }
	exp := time.Now().Add(48*time.Hour).UTC().Format(time.RFC3339)
	if err := run("--expires", exp, "--allow-legacy"); err != nil { t.Fatal(err) }
	st, err := store.Open(dir)
	if err != nil { t.Fatal(err) }
	id := auth.CredentialID(pub)
	before, err := st.FindCredential(id)
	if err != nil { t.Fatal(err) }
	if err := run("--expires", time.Now().Add(365*24*time.Hour).UTC().Format(time.RFC3339)); err != nil { t.Fatal(err) }
	after, err := st.FindCredential(id)
	if err != nil || *before != *after || after.ExpiresAt != exp { t.Fatal("existing credential changed") }
	if err := os.WriteFile(token, []byte("different-token"), 0600); err != nil { t.Fatal(err) }
	if err := run("--expires", exp); err == nil { t.Fatal("conflicting token accepted") }
	if err := os.WriteFile(token, []byte(tok), 0600); err != nil { t.Fatal(err) }
	if err := st.SetCredentialEnabled(id, false); err != nil { t.Fatal(err) }
	if err := run("--expires", exp); err == nil { t.Fatal("revoked credential reenabled") }
	after, err = st.FindCredential(id)
	if err != nil || after.Enabled { t.Fatal("revocation not preserved") }
}

func TestLinkKeyAtomicSwitch(t *testing.T) {
	root := t.TempDir()
	dir := filepath.Join(root, "data")
	key := filepath.Join(root, "client.key")
	token := filepath.Join(root, "token")
	privA, pubA, err := auth.NewKeyPair()
	if err != nil { t.Fatal(err) }
	privB, pubB, err := auth.NewKeyPair()
	if err != nil { t.Fatal(err) }
	exp := time.Now().UTC().Add(48*time.Hour).Truncate(time.Second)
	a, err := auth.NewBundleToken(privA, exp)
	if err != nil { t.Fatal(err) }
	b, err := auth.NewBundleToken(privB, exp)
	if err != nil { t.Fatal(err) }
	write := func(priv []byte, tok string) {
		t.Helper()
		if err := os.WriteFile(key, priv, 0600); err != nil { t.Fatal(err) }
		if err := os.WriteFile(token, []byte(tok), 0600); err != nil { t.Fatal(err) }
	}
	run := func(extra ...string) error {
		fs := flag.NewFlagSet("link-key", flag.ContinueOnError)
		fs.String("data-dir", dir, "")
		return runLinkKey(fs, append([]string{"--key-file", key, "--token-file", token}, extra...))
	}
	idA, idB := auth.CredentialID(pubA), auth.CredentialID(pubB)
	write([]byte(auth.FormatPrivateKey(privA)), a)
	if err := run(); err != nil { t.Fatal(err) }
	st, err := store.Open(dir)
	if err != nil { t.Fatal(err) }
	write([]byte(auth.FormatPrivateKey(privB)), a)
	if err := run("--replace-id", idA); err == nil { t.Fatal("mixed bundle accepted") }
	old, err := st.FindCredential(idA)
	if err != nil || !old.Enabled { t.Fatal("old disabled during sync") }
	write([]byte(auth.FormatPrivateKey(privB)), b)
	if err := run("--replace-id", idA, "--expected-id", idB); err != nil { t.Fatal(err) }
	old, err = st.FindCredential(idA)
	if err != nil || old.Enabled { t.Fatal("old not revoked") }
	next, err := st.FindCredential(idB)
	if err != nil || !next.Enabled || next.ExpiresAt != exp.Format(time.RFC3339) { t.Fatal("new not registered with original expiry") }
	write([]byte(auth.FormatPrivateKey(privA)), a)
	if err := run("--replace-id", idB); err == nil { t.Fatal("revoked bundle resurrected") }
	next, err = st.FindCredential(idB)
	if err != nil || !next.Enabled { t.Fatal("new disabled on rejected switch") }
}
