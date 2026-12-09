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

// link-key is a local administrative operation. It derives only the public
// key from the supplied private key; neither secret nor token hash is printed.
func runLinkKey(fs *flag.FlagSet, args []string) error {
	keyFile := fs.String("key-file", "", "existing Ed25519 private key file")
	tokenFile := fs.String("token-file", "", "existing token file")
	expires := fs.String("expires", "", "RFC3339 expiry for NEW registration only")
	check := fs.Bool("check", false, "inspect without creating or modifying a store")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if fs.NArg() != 0 || *keyFile == "" || *tokenFile == "" {
		return fmt.Errorf("link-key requires --key-file and --token-file")
	}
	key, err := os.ReadFile(*keyFile)
	if err != nil {
		return fmt.Errorf("cannot read private key file")
	}
	priv, err := auth.ParsePrivateKey(string(key))
	if err != nil {
		return fmt.Errorf("invalid Ed25519 private key")
	}
	raw, err := os.ReadFile(*tokenFile)
	if err != nil {
		return fmt.Errorf("cannot read token file")
	}
	token := strings.TrimSpace(string(raw))
	if token == "" || len(token) > 4096 {
		return fmt.Errorf("invalid token file")
	}
	for _, c := range token {
		if c < 33 || c > 126 {
			return fmt.Errorf("invalid token file")
		}
	}
	pub := priv.Public().(ed25519.PublicKey)
	id, pubText, hash := auth.CredentialID(pub), auth.PublicKeyString(pub), auth.HashToken(token)
	dir := fs.Lookup("data-dir").Value.String()
	// Reading a missing store must not create it.
	var creds []proto.Credential
	var st *store.Store
	if _, err := os.Stat(dir); err == nil {
		st, err = store.Open(dir)
		if err != nil {
			return fmt.Errorf("cannot open credential store")
		}
		creds, err = st.ListCredentials()
		if err != nil {
			return fmt.Errorf("cannot read credential store")
		}
	} else if !os.IsNotExist(err) {
		return fmt.Errorf("cannot inspect credential store")
	}
	var existing *proto.Credential
	for i := range creds {
		c := &creds[i]
		if c.CredentialID == id {
			if existing != nil || c.PublicKey != pubText || c.TokenHash != hash {
				return fmt.Errorf("credential ID conflict; existing registration unchanged")
			}
			existing = c
		} else if c.TokenHash == hash {
			return fmt.Errorf("token already belongs to a different credential")
		}
	}
	type result struct {
		State string `json:"state"`
		ID string `json:"credential_id"`
		Expires string `json:"expires_at,omitempty"`
	}
	emit := func(state, expiry string) error {
		return json.NewEncoder(os.Stdout).Encode(result{State: state, ID: id, Expires: expiry})
	}
	if existing != nil {
		exp, err := time.Parse(time.RFC3339, existing.ExpiresAt)
		if err != nil || !existing.Enabled || !time.Now().Before(exp) {
			return fmt.Errorf("existing credential disabled, expired or invalid; explicit administration required")
		}
		return emit("registered", existing.ExpiresAt)
	}
	if *check {
		return emit("new", "")
	}
	exp, err := time.Parse(time.RFC3339, *expires)
	if err != nil || !time.Now().Before(exp) {
		return fmt.Errorf("a future RFC3339 expiry is required for new registration")
	}
	if st == nil {
		st, err = store.Open(dir)
		if err != nil {
			return fmt.Errorf("cannot create credential store")
		}
	}
	// Insert only, never replace/re-enable an existing ID.
	cred := proto.Credential{CredentialID: id, PublicKey: pubText, TokenHash: hash,
		CreatedAt: time.Now().Format(time.RFC3339), ExpiresAt: exp.Format(time.RFC3339), Enabled: true}
	if err := st.InsertCredential(cred); err != nil {
		return fmt.Errorf("cannot insert credential; inspect registration before retrying")
	}
	return emit("added", cred.ExpiresAt)
}

