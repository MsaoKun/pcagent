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
