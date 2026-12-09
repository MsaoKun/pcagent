package main

import (
	"crypto/ed25519"
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"strings"
	"time"

	"pcagent/internal/auth"
	"pcagent/internal/proto"
	"pcagent/internal/store"
)

// Local-only link; no private key, bearer token or token hash in output.
func runLinkKey(fs *flag.FlagSet, args []string) error {
	keyFile := fs.String("key-file", "", "existing Ed25519 private key file")
	tokenFile := fs.String("token-file", "", "existing token file")
	expires := fs.String("expires", "", "RFC3339 expiry for unregistered legacy pair")
	check := fs.Bool("check", false, "inspect without creating or modifying a store")
	allowLegacy := fs.Bool("allow-legacy", false, "explicitly trust an unregistered legacy pair")
	replaceID := fs.String("replace-id", "", "current credential ID to revoke atomically")
	expected := fs.String("expected-id", "", "expected candidate ID")
	if err := fs.Parse(args); err != nil { return err }
	if fs.NArg() != 0 || *keyFile == "" || *tokenFile == "" {
		return fmt.Errorf("link-key requires --key-file and --token-file")
	}
	key, err := os.ReadFile(*keyFile)
	if err != nil { return fmt.Errorf("cannot read private key file") }
	priv, err := auth.ParsePrivateKey(string(key))
	if err != nil { return fmt.Errorf("invalid Ed25519 private key") }
	raw, err := os.ReadFile(*tokenFile)
	if err != nil { return fmt.Errorf("cannot read token file") }
	token := strings.TrimSpace(string(raw))
	if token == "" || len(token) > 4096 { return fmt.Errorf("invalid token file") }
	for _, c := range token {
		if c < 33 || c > 126 { return fmt.Errorf("invalid token file") }
	}
	pub := priv.Public().(ed25519.PublicKey)
	id, pubText, hash := auth.CredentialID(pub), auth.PublicKeyString(pub), auth.HashToken(token)
	if *expected != "" && *expected != id { return fmt.Errorf("candidate changed") }
	bundleExpiry, bound, err := auth.BundleExpiry(pub, token)
	if err != nil { return err }
	dir := fs.Lookup("data-dir").Value.String()
	var creds []proto.Credential
	var st *store.Store
	if _, err := os.Stat(dir); err == nil {
		st, err = store.Open(dir)
		if err != nil { return fmt.Errorf("cannot open credential store") }
		creds, err = st.ListCredentials()
		if err != nil { return fmt.Errorf("cannot read credential store") }
	} else if !os.IsNotExist(err) { return fmt.Errorf("cannot inspect credential store") }
	var existing *proto.Credential
	for i := range creds {
		c := &creds[i]
		if c.CredentialID == id {
			if existing != nil || c.PublicKey != pubText || c.TokenHash != hash {
				return fmt.Errorf("credential ID conflict; existing registration unchanged")
			}
			existing = c
		} else if c.TokenHash == hash { return fmt.Errorf("token belongs to a different credential") }
	}
	type result struct {
		State string `json:"state"`
		ID string `json:"credential_id"`
		Expires string `json:"expires_at,omitempty"`
		Bound bool `json:"bound"`
	}
	emit := func(state, expiry string) error {
		return json.NewEncoder(os.Stdout).Encode(result{state, id, expiry, bound})
	}
	exp := bundleExpiry
	if existing != nil {
		exp, err = time.Parse(time.RFC3339, existing.ExpiresAt)
		if err != nil || !existing.Enabled || !time.Now().Before(exp) {
			return fmt.Errorf("existing credential disabled, expired or invalid; explicit administration required")
		}
		if *check { return emit("registered", existing.ExpiresAt) }
	} else {
		if bound && !time.Now().Before(exp) { return fmt.Errorf("bundle expired") }
		if *check {
			if bound { return emit("new", exp.Format(time.RFC3339)) }
			return emit("legacy", "")
		}
		if !bound {
			if !*allowLegacy { return fmt.Errorf("unregistered legacy pair requires explicit confirmation") }
			exp, err = time.Parse(time.RFC3339, *expires)
			if err != nil || !time.Now().Before(exp) { return fmt.Errorf("future RFC3339 expiry required") }
		}
	}
	if st == nil {
		st, err = store.Open(dir)
		if err != nil { return fmt.Errorf("cannot create credential store") }
	}
	cred := proto.Credential{CredentialID: id, PublicKey: pubText, TokenHash: hash,
		CreatedAt: time.Now().Format(time.RFC3339), ExpiresAt: exp.Format(time.RFC3339), Enabled: true}
	// One credential-file replacement: old disabled and new registered
	// together. No intermediate state with both enabled, no auto re-enable.
	actual, changed, err := st.SwitchCredential(cred, *replaceID)
	if err != nil { return err }
	state := "registered"
	if changed { state = "switched" }
	return emit(state, actual.ExpiresAt)
}
