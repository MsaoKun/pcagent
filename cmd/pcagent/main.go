// pcagent: HTTP server for remote PC control (spec: pcagent-spec-v1.md).
//
// Usage:
//
//	pcagent serve [--data-dir DIR] [--listen HOST:PORT] [--install-dir DIR] [--timeout SECONDS] [--max-jobs N]
//	pcagent admin init
//	pcagent admin add-key --name NAME (--pub-key FILE | --pub-key-b64 KEY) --token TOKEN --expires RFC3339
//	pcagent admin list
//	pcagent admin revoke <credential_id>
//	pcagent admin enable <credential_id>
//	pcagent admin remove <credential_id>
package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"net"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"runtime"
	"strings"
	"syscall"
	"time"

	"pcagent/internal/auth"
	"pcagent/internal/mcpprobe"
	"pcagent/internal/proto"
	"pcagent/internal/server"
	"pcagent/internal/store"
)

// Defaults are relative to the executable, so the folder can live anywhere.
func exeDir() string {
	exe, err := os.Executable()
	if err != nil {
		return "."
	}
	return filepath.Dir(exe)
}

func defaultDataDir() string { return filepath.Join(exeDir(), "data") }
func defaultInstallDir() string { return exeDir() }

func defaultListen() string {
	if runtime.GOOS == "windows" {
		return "127.0.0.1:18787"
	}
	return "127.0.0.1:18787"
}

func main() {
	if len(os.Args) < 2 {
		usage()
		os.Exit(2)
	}
	var err error
	switch os.Args[1] {
	case "serve":
		err = runServe(os.Args[2:])
	case "admin":
		err = runAdmin(os.Args[2:])
	case "mcp-probe":
		err = runMCPProbe(os.Args[2:])
	case "-h", "--help", "help":
		usage()
	default:
		err = fmt.Errorf("unknown command: %s", os.Args[1])
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, "error:", err)
		os.Exit(1)
	}
}

func usage() {
	fmt.Fprint(os.Stderr, `pcagent - remote PC control server

Commands:
  serve      run the HTTP server (bind to loopback; expose via Tailscale Funnel)
  admin      local-only management (keys/tokens); not reachable via the API
  mcp-probe  isolated read-only OAuth/MCP interoperability test (opt-in)

Run 'pcagent serve -h' or 'pcagent admin -h' for options.
`)
}

func runServe(args []string) error {
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	return serveWithContext(ctx, args)
}

func devinExecutableName(base string)bool{return strings.EqualFold(base,"pcagent-devin-files.exe")}

func serveWithContext(ctx context.Context, args []string) error {
	fs := flag.NewFlagSet("serve", flag.ContinueOnError)
	dataDir := fs.String("data-dir", defaultDataDir(), "directory for credentials, jobs, audit log")
	listen := fs.String("listen", defaultListen(), "listen address")
	installDir := fs.String("install-dir", defaultInstallDir(), "protected directory (file ops under it are rejected)")
	timeout := fs.Int("timeout", 300, "default exec timeout (seconds)")
	maxJobs := fs.Int("max-jobs", 4, "max concurrent exec jobs")
	mcpURL := fs.String("mcp-public-url", "", "opt in to MCP remote operations at exact HTTPS origin; default disabled; local consent required")
	mcpDevinProbe := fs.Bool("mcp-devin-probe", false, "accept the exact Devin Cloud callback for check_connection only; requires --mcp-public-url and local consent")
	mcpDevinFiles := fs.Bool("mcp-devin-files", false, "dedicated pre-registered Devin file operations listener, no pcctl/command routes; requires separate storage")
	var mcpProtectedDirs []string
	fs.Func("mcp-protect-dir","existing protected directory to exclude in Devin file mode (repeatable)",func(v string)error{
		if !filepath.IsAbs(v){return fmt.Errorf("protected directory must be absolute")}
		mcpProtectedDirs=append(mcpProtectedDirs,v)
		return nil
	})
	if runtime.GOOS != "windows" {
		// Sensible defaults for local Linux testing.
		fs.Lookup("data-dir").DefValue = "./pcagent-data"
		fs.Lookup("install-dir").DefValue = ""
	}
	if err := fs.Parse(args); err != nil {
		return err
	}

	if *mcpDevinFiles {
		if err:=checkDevinFilesLaunch(*installDir,*dataDir,mcpProtectedDirs);err!=nil{return err}
	}
	if *mcpURL != "" {
		host, _, err := net.SplitHostPort(*listen)
		if err != nil || net.ParseIP(host) == nil || !net.ParseIP(host).IsLoopback() {
			return fmt.Errorf("MCP requires a loopback listener")
		}
	}
	srv, err := server.New(server.Config{
		DataDir:        *dataDir,
		InstallDir:     *installDir,
		DefaultTimeout: time.Duration(*timeout) * time.Second,
		MaxConcurrent:  *maxJobs,
		MCPPublicURL:   *mcpURL,
		MCPDevinProbe:  *mcpDevinProbe,
		MCPDevinFiles:  *mcpDevinFiles,
		MCPProtectedDirs: mcpProtectedDirs,
	})
	if err != nil {
		return err
	}

	httpSrv := &http.Server{
		Handler:           srv.Handler(),
		ReadHeaderTimeout: 10 * time.Second,
	}
	ln, err := net.Listen("tcp", *listen)
	if err != nil {
		srv.BeginShutdown()
		return fmt.Errorf("listen %s: %w", *listen, err)
	}
	fmt.Fprintf(os.Stderr, "[pcagent] listening on %s (data-dir=%s, install-dir=%q)\n", *listen, *dataDir, *installDir)
	done := make(chan error, 1)
	go func() { done <- httpSrv.Serve(ln) }()
	var serveErr error
	select {
	case <-ctx.Done():
	case serveErr = <-done:
	}
	srv.BeginShutdown()
	shutdownCtx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	httpErr := httpSrv.Shutdown(shutdownCtx)
	if httpErr != nil {
		_ = httpSrv.Close()
	}
	jobErr := srv.WaitJobs(shutdownCtx)
	if serveErr != nil && !errors.Is(serveErr, http.ErrServerClosed) {
		return serveErr
	}
	return errors.Join(httpErr, jobErr)
}

func runAdmin(args []string) error {
	if len(args) == 0 {
		return fmt.Errorf("usage: pcagent admin <init|add-key|link-key|list|revoke|enable|remove|mcp> ...")
	}
	// Pre-scan: allow global flags before the subcommand. Go's flag package
	// stops at the first non-flag argument, so a leading "--data-dir DIR"
	// would otherwise be mistaken for the subcommand.
	leading := []string{}
	i := 0
	for ; i < len(args); i++ {
		a := args[i]
		if !strings.HasPrefix(a, "-") {
			break
		}
		leading = append(leading, a)
		name := a
		if j := strings.IndexByte(a, '='); j >= 0 {
			name = a[:j]
		}
		if name == "--data-dir" && !strings.Contains(a, "=") && i+1 < len(args) {
			i++
			leading = append(leading, args[i])
		}
	}
	if i >= len(args) {
		return fmt.Errorf("usage: pcagent admin [--data-dir DIR] <init|add-key|link-key|list|revoke|enable|remove|mcp> ...")
	}
	sub := args[i]
	rest := append(append([]string{}, leading...), args[i+1:]...)

	newFS := func() *flag.FlagSet {
		fs := flag.NewFlagSet(sub, flag.ContinueOnError)
		fs.String("data-dir", defaultDataDirForOS(), "store directory")
		return fs
	}

	switch sub {
	case "mcp":
		fs := newFS()
		public := fs.String("public-url", "", "exact configured MCP HTTPS origin")
		mode := fs.String("require-mode", "", "require the configured OAuth store mode (devin-files)")
		if err := fs.Parse(rest); err != nil { return err }
		result, err := mcpprobe.AdminPersistentForMode(*public, fs.Lookup("data-dir").Value.String(), *mode, fs.Args())
		if err != nil { return err }
		fmt.Println(result)
		return nil

	case "init":
		fs := newFS()
		if err := fs.Parse(rest); err != nil {
			return err
		}
		st, err := store.Open(fs.Lookup("data-dir").Value.String())
		if err != nil {
			return err
		}
		fmt.Println("store ready at", st.Dir())
		return nil

	case "list":
		fs := newFS()
		if err := fs.Parse(rest); err != nil {
			return err
		}
		st, err := store.Open(fs.Lookup("data-dir").Value.String())
		if err != nil {
			return err
		}
		creds, err := st.ListCredentials()
		if err != nil {
			return err
		}
		if len(creds) == 0 {
			fmt.Println("no credentials registered")
			return nil
		}
		for _, c := range creds {
			state := "enabled"
			if !c.Enabled {
				state = "DISABLED"
			}
			if exp, err := time.Parse(time.RFC3339, c.ExpiresAt); err == nil && time.Now().After(exp) {
				state += " (EXPIRED)"
			}
			fmt.Printf("%s  %s  created=%s expires=%s key=%s...\n", c.CredentialID, state, c.CreatedAt, c.ExpiresAt, trunc(c.PublicKey, 16))
		}
		return nil

	case "revoke", "enable", "remove":
		fs := newFS()
		if err := fs.Parse(rest); err != nil {
			return err
		}
		if fs.NArg() != 1 {
			return fmt.Errorf("usage: pcagent admin %s [--data-dir DIR] <credential_id>", sub)
		}
		st, err := store.Open(fs.Lookup("data-dir").Value.String())
		if err != nil {
			return err
		}
		id := fs.Arg(0)
		switch sub {
		case "revoke":
			if err := st.SetCredentialEnabled(id, false); err != nil {
				return err
			}
			fmt.Println("credential revoked:", id)
		case "enable":
			if err := st.SetCredentialEnabled(id, true); err != nil {
				return err
			}
			fmt.Println("credential enabled:", id)
		case "remove":
			if err := st.DeleteCredential(id); err != nil {
				return err
			}
			fmt.Println("credential removed:", id)
		}
		return nil

	case "link-key":
		return runLinkKey(newFS(), rest)

	case "add-key":
		fs := newFS()
		pubFile := fs.String("pub-key", "", "file containing the public key (base64 or PEM)")
		pubB64 := fs.String("pub-key-b64", "", "public key as base64 string")
		tokenFile := fs.String("token-file", "", "file containing the plaintext token")
		token := fs.String("token", "", "plaintext token (prefer --token-file; avoids shell history)")
		expires := fs.String("expires", "", "expiry, RFC3339 (required; keys are never auto-renewed)")
		if err := fs.Parse(rest); err != nil {
			return err
		}
		if *pubFile == "" && *pubB64 == "" {
			return fmt.Errorf("one of --pub-key / --pub-key-b64 is required")
		}
		var pubStr string
		if *pubFile != "" {
			b, err := os.ReadFile(*pubFile)
			if err != nil {
				return err
			}
			pubStr = string(b)
		} else {
			pubStr = *pubB64
		}
		pub, err := auth.ParsePublicKey(pubStr)
		if err != nil {
			return err
		}
		tok := *token
		if *tokenFile != "" {
			b, err := os.ReadFile(*tokenFile)
			if err != nil {
				return err
			}
			tok = strings.TrimSpace(string(b))
		}
		if tok == "" {
			return fmt.Errorf("one of --token / --token-file is required")
		}
		if *expires == "" {
			return fmt.Errorf("--expires is required (RFC3339); keys are never auto-renewed")
		}
		if _, err := time.Parse(time.RFC3339, *expires); err != nil {
			return fmt.Errorf("bad --expires: %w", err)
		}
		st, err := store.Open(fs.Lookup("data-dir").Value.String())
		if err != nil {
			return err
		}
		cred := proto.Credential{
			CredentialID: auth.CredentialID(pub),
			PublicKey:    auth.PublicKeyString(pub),
			TokenHash:    auth.HashToken(tok),
			CreatedAt:    time.Now().Format(time.RFC3339),
			ExpiresAt:    *expires,
			Enabled:      true,
		}
		if err := st.PutCredential(cred); err != nil {
			return err
		}
		out, _ := json.MarshalIndent(cred, "", "  ")
		fmt.Println(string(out))
		fmt.Fprintln(os.Stderr, "token registered (hash only stored); keep the plaintext in Drive")
		return nil

	default:
		return fmt.Errorf("unknown admin command: %s", sub)
	}
}

func defaultDataDirForOS() string {
	if runtime.GOOS == "windows" {
		return defaultDataDir()
	}
	return "./pcagent-data"
}

func trunc(s string, n int) string {
	if len(s) <= n {
		return s
	}
	return s[:n]
}
