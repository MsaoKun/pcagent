// pcctl: CLI for operating a remote pcagent server (spec: pcagent-spec-v1.md).
//
// Commands:
//
//	pcctl status
//	pcctl ls <path>
//	pcctl read <path>
//	pcctl write <path> [--file F] [--stdin] [--mkdir]
//	pcctl exec --cwd <dir> [--timeout SECONDS] [--job-id ID] -- <command...>
//	pcctl jobs
//	pcctl job <id>
//	pcctl cancel <id>
package main

import (
	"crypto/ed25519"
	"crypto/rand"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"time"

	"pcagent/internal/auth"
	"pcagent/internal/client"
	"pcagent/internal/proto"
)

const retryDelay = 2 * time.Second

// newUUID returns a random UUID v4 string.
func newUUID() string {
	b := make([]byte, 16)
	if _, err := rand.Read(b); err != nil {
		return fmt.Sprintf("job-%d", time.Now().UnixNano())
	}
	b[6] = (b[6] & 0x0f) | 0x40
	b[8] = (b[8] & 0x3f) | 0x80
	return fmt.Sprintf("%x-%x-%x-%x-%x", b[0:4], b[4:6], b[6:8], b[8:10], b[10:16])
}

func main() {
	if err := run(os.Args[1:]); err != nil {
		fmt.Fprintln(os.Stderr, "pcctl:", err)
		os.Exit(1)
	}
}

func usage() {
	fmt.Fprint(os.Stderr, `pcctl - remote PC control client

Usage:
  pcctl status
  pcctl ls <path>
  pcctl read <path>
  pcctl write <path> [--file F] [--stdin] [--mkdir]
  pcctl exec [--cwd DIR] [--timeout SECONDS] [--job-id ID] -- <command...>
  pcctl jobs
  pcctl job <id>
  pcctl cancel <id>

Config: ~/.config/pcctl/config.json  {"url":"http://127.0.0.1:18787","server_id":"<full ID copied locally from the PC>"} (key_id optional)
Key:    $PCCTL_KEY_FILE or /tmp/pcctl/client.key   (must be 600)
Token:  $PCCTL_TOKEN_FILE or /tmp/pcctl/token      (must be 600)
`)
}

func run(args []string) error {
	if len(args) == 0 {
		usage()
		return fmt.Errorf("command required")
	}
	switch args[0] {
	case "-h", "--help", "help":
		usage()
		return nil
	case "gen-key":
		return cmdGenKey(args[1:])
	case "status", "ls", "read", "write", "exec", "jobs", "job", "cancel":
		return cmdWithRetry(args)
	default:
		usage()
		return fmt.Errorf("unknown command: %s", args[0])
	}
}

// cmdWithRetry runs a command; transient failures (connection errors) are
// retried once with a fresh nonce. Job IDs are preserved across retries.
func cmdWithRetry(args []string) error {
	err := runOnce(args)
	if err == nil {
		return nil
	}
	if !isTransient(err) {
		return err
	}
	fmt.Fprintln(os.Stderr, "pcctl: transient failure, retrying once...")
	time.Sleep(retryDelay)
	return runOnce(args)
}

func isTransient(err error) bool {
	s := err.Error()
	return strings.Contains(s, "connection refused") ||
		strings.Contains(s, "connection reset") ||
		strings.Contains(s, "EOF") ||
		strings.Contains(s, "broken pipe") ||
		strings.Contains(s, "no such host") ||
		strings.Contains(s, "timeout awaiting response") ||
		strings.Contains(s, "server error")
}

func runOnce(args []string) error {
	cfgPath, err := client.DefaultConfigPath()
	if err != nil {
		return err
	}
	if len(args) > 0 && (args[0] == "status" || args[0] == "jobs") {
		// These still need auth per the API spec; load everything.
	}
	auth, err := client.LoadKeyToken()
	if err != nil {
		return err
	}
	c, err := client.NewClient(cfgPath, auth)
	if err != nil {
		return err
	}

	switch args[0] {
	case "status":
		return cmdStatus(c)
	case "ls":
		return cmdLS(c, args[1:])
	case "read":
		return cmdRead(c, args[1:])
	case "write":
		return cmdWrite(c, args[1:])
	case "exec":
		return cmdExec(c, args[1:])
	case "jobs":
		return cmdJobs(c)
	case "job":
		return cmdJob(c, args[1:])
	case "cancel":
		return cmdCancel(c, args[1:])
	}
	return fmt.Errorf("unknown command")
}

func post(c *client.Client, path string, v any) (int, []byte, error) {
	body, err := json.Marshal(v)
	if err != nil {
		return 0, nil, err
	}
	return c.Post(path, body)
}

func prettyJSON(data []byte) {
	var v any
	if json.Unmarshal(data, &v) == nil {
		out, _ := json.MarshalIndent(v, "", "  ")
		fmt.Println(string(out))
		return
	}
	fmt.Println(string(data))
}

func cmdStatus(c *client.Client) error {
	code, body, err := post(c, "/v1/status", proto.StatusRequest{})
	if err != nil {
		return err
	}
	if code != 200 {
		return client.DecodeError(code, body)
	}
	var st proto.StatusResponse
	if err:=json.Unmarshal(body,&st);err!=nil{return err}
	if st.Protocol!=proto.ProtocolVersion || st.ServerID!=c.Cfg.ServerID{return fmt.Errorf("status identity/protocol mismatch")}
	fmt.Printf("server_id: %s\n",st.ServerID)
	fmt.Printf("protocol:  %s\n", st.Protocol)
	fmt.Printf("key_id:    %s\n", auth.CredentialID(c.Auth.Key.Public().(ed25519.PublicKey)))
	fmt.Printf("uptime:    %ds\n", st.UptimeSeconds)
	fmt.Printf("jobs:      %d active / %d max\n", st.ActiveJobs, st.MaxJobs)
	fmt.Printf("time:      %s\n", st.Time)
	return nil
}

func cmdLS(c *client.Client, args []string) error {
	if len(args) != 1 {
		return fmt.Errorf("usage: pcctl ls <path>")
	}
	code, body, err := post(c, "/v1/files/list", proto.FilesListRequest{Path: args[0]})
	if err != nil {
		return err
	}
	if code != 200 {
		return client.DecodeError(code, body)
	}
	var resp proto.FilesListResponse
	json.Unmarshal(body, &resp)
	for _, e := range resp.Entries {
		kind := "file"
		if e.IsDir {
			kind = "dir "
		}
		fmt.Printf("%s  %10d  %s  %s\n", kind, e.Size, e.ModTime, e.Name)
	}
	return nil
}

func cmdRead(c *client.Client, args []string) error {
	if len(args) != 1 {
		return fmt.Errorf("usage: pcctl read <path>")
	}
	code, body, err := post(c, "/v1/files/read", proto.FilesReadRequest{Path: args[0]})
	if err != nil {
		return err
	}
	if code != 200 {
		return client.DecodeError(code, body)
	}
	var resp proto.FilesReadResponse
	json.Unmarshal(body, &resp)
	fmt.Print(resp.Content)
	return nil
}

func cmdWrite(c *client.Client, args []string) error {
	// Accept flags before or after the path (Go's flag package stops at the
	// first non-flag argument, so reorder args first).
	fs := flag.NewFlagSet("write", flag.ContinueOnError)
	file := fs.String("file", "", "read content from this local file (or - for stdin)")
	mkdir := fs.Bool("mkdir", false, "create parent directories on the remote side")
	fs.Usage = func() { fmt.Fprintln(os.Stderr, "usage: pcctl write <path> [--file F|-] [--mkdir]") }
	var flags, positional []string
	for i := 0; i < len(args); i++ {
		a := args[i]
		if a == "--" {
			positional = append(positional, args[i+1:]...)
			break
		}
		if strings.HasPrefix(a, "-") {
			flags = append(flags, a)
			continue
		}
		positional = append(positional, a)
	}
	if err := fs.Parse(append(flags, positional...)); err != nil {
		return err
	}
	if fs.NArg() != 1 {
		return fmt.Errorf("usage: pcctl write <path> [--file F|-] [--mkdir]")
	}
	remotePath := fs.Arg(0)

	var content string
	switch {
	case *file == "-" || *file == "":
		b, err := io.ReadAll(os.Stdin)
		if err != nil {
			return err
		}
		content = string(b)
	case *file != "":
		b, err := os.ReadFile(*file)
		if err != nil {
			return err
		}
		content = string(b)
	}
	code, body, err := post(c, "/v1/files/write", proto.FilesWriteRequest{Path: remotePath, Content: content, Mkdir: *mkdir})
	if err != nil {
		return err
	}
	if code != 200 {
		return client.DecodeError(code, body)
	}
	var resp proto.FilesWriteResponse
	json.Unmarshal(body, &resp)
	fmt.Printf("wrote %d bytes to %s\n", resp.Size, resp.Path)
	return nil
}

func cmdExec(c *client.Client, args []string) error {
	fs := flag.NewFlagSet("exec", flag.ContinueOnError)
	cwd := fs.String("cwd", "", "working directory on the remote PC")
	timeout := fs.Int("timeout", 0, "timeout in seconds (0 = server default)")
	jobID := fs.String("job-id", "", "job ID (UUID); reuse on retry instead of generating a new one")
	fs.Usage = func() {
		fmt.Fprintln(os.Stderr, "usage: pcctl exec [--cwd DIR] [--timeout N] [--job-id ID] -- <command...>")
	}
	if err := fs.Parse(args); err != nil {
		return err
	}
	if fs.NArg() == 0 {
		return fmt.Errorf("command is required (use -- before the command)")
	}
	id := *jobID
	if id == "" {
		id = newUUID()
	}
	req := proto.ExecRequest{
		JobID:   id,
		Command: fs.Args(),
		Cwd:     *cwd,
		Timeout: *timeout,
	}
	code, body, err := post(c, "/v1/exec", req)
	if err != nil {
		fmt.Fprintf(os.Stderr, "job_id: %s\n", id)
		return err
	}
	if code != 200 && code != 202 {
		fmt.Fprintf(os.Stderr, "job_id: %s\n", id)
		return client.DecodeError(code, body)
	}
	var resp proto.JobResponse
	json.Unmarshal(body, &resp)
	fmt.Printf("job_id: %s\nstatus: %s\n", resp.Job.JobID, resp.Job.Status)
	// Wait for completion (bounded).
	return waitJob(c, resp.Job.JobID)
}

func waitJob(c *client.Client, id string) error {
	deadline := time.Now().Add(10 * time.Minute)
	for {
		code, body, err := c.Get("/v1/jobs/" + id)
		if err != nil {
			fmt.Fprintf(os.Stderr, "job_id: %s (re-fetch with: pcctl job %s)\n", id, id)
			return err
		}
		if code != 200 {
			return client.DecodeError(code, body)
		}
		var resp proto.JobResponse
		json.Unmarshal(body, &resp)
		j := resp.Job
		switch j.Status {
		case proto.JobStatusPending, proto.JobStatusRunning:
			if time.Now().After(deadline) {
				fmt.Fprintf(os.Stderr, "job_id: %s still %s; re-fetch with: pcctl job %s\n", id, j.Status, id)
				return nil
			}
			time.Sleep(2 * time.Second)
			continue
		}
		if j.Stdout != "" {
			fmt.Print(j.Stdout)
			if !strings.HasSuffix(j.Stdout, "\n") {
				fmt.Println()
			}
		}
		if j.Stderr != "" {
			fmt.Fprint(os.Stderr, j.Stderr)
			if !strings.HasSuffix(j.Stderr, "\n") {
				fmt.Fprintln(os.Stderr)
			}
		}
		fmt.Fprintf(os.Stderr, "status: %s  exit: %d\n", j.Status, j.ExitCode)
		if j.Status != proto.JobStatusSucceeded {
			return fmt.Errorf("job %s: %s", j.JobID, j.Status)
		}
		return nil
	}
}

func cmdJobs(c *client.Client) error {
	code, body, err := c.Get("/v1/jobs")
	if err != nil {
		return err
	}
	if code != 200 {
		return client.DecodeError(code, body)
	}
	var resp proto.JobListResponse
	json.Unmarshal(body, &resp)
	if len(resp.Jobs) == 0 {
		fmt.Println("no jobs")
		return nil
	}
	for _, j := range resp.Jobs {
		fmt.Printf("%s  %-9s  exit=%d  %s\n", j.JobID, j.Status, j.ExitCode, strings.Join(j.Command, " "))
	}
	return nil
}

func cmdJob(c *client.Client, args []string) error {
	if len(args) != 1 {
		return fmt.Errorf("usage: pcctl job <id>")
	}
	code, body, err := c.Get("/v1/jobs/" + args[0])
	if err != nil {
		return err
	}
	if code != 200 {
		return client.DecodeError(code, body)
	}
	prettyJSON(body)
	return nil
}

func cmdCancel(c *client.Client, args []string) error {
	if len(args) != 1 {
		return fmt.Errorf("usage: pcctl cancel <id>")
	}
	code, body, err := post(c, "/v1/jobs/"+args[0]+"/cancel", proto.CancelRequest{})
	if err != nil {
		return err
	}
	if code != 200 {
		return client.DecodeError(code, body)
	}
	prettyJSON(body)
	return nil
}

// genKey is a convenience for VM-side setup: generate a key pair + token and
// write them to a directory (default: print). The user copies the results to
// Drive; pcctl never persists key material elsewhere.
func cmdGenKey(args []string) error {
	fs := flag.NewFlagSet("gen-key", flag.ContinueOnError)
	outDir := fs.String("out", "", "directory to write client.key, client.pub and token into (default: print to stdout)")
	expires := fs.String("expires", "", "bundle expiry, RFC3339 (default one year)")
	fs.Usage = func() { fmt.Fprintln(os.Stderr, "usage: pcctl gen-key [--out DIR]") }
	if err := fs.Parse(args); err != nil {
		return err
	}
	priv, pub, err := auth.NewKeyPair()
	if err != nil {
		return err
	}
	expiry := time.Now().AddDate(1, 0, 0)
	if *expires != "" {
		expiry, err = time.Parse(time.RFC3339, *expires)
		if err != nil || !time.Now().Before(expiry) { return fmt.Errorf("invalid bundle expiry") }
	}
	token, err := auth.NewBundleToken(priv, expiry)
	if err != nil {
		return err
	}
	credID := auth.CredentialID(pub)
	keyPEM := auth.FormatPrivateKey(priv)
	pubB64 := auth.PublicKeyString(pub)

	if *outDir == "" {
		fmt.Printf("# private key (keep secret; store in Google Drive):\n%s\n", keyPEM)
		fmt.Printf("# public key (register with: pcagent admin add-key):\n%s\n", pubB64)
		fmt.Printf("# token (keep secret; store in Google Drive next to the key):\n%s\n", token)
		fmt.Printf("# credential_id after registration: %s\n", credID)
		fmt.Printf("# config.json: {\"url\":\"https://<funnel-url>\",\"server_id\":\"<full ID from intended PC>\"} (key_id optional)\n")
		return nil
	}
	if err := os.MkdirAll(*outDir, 0o700); err != nil {
		return err
	}
	writeFile := func(name, content string, perm os.FileMode) error {
		p := filepath.Join(*outDir, name)
		if err := os.WriteFile(p, []byte(content), perm); err != nil {
			return err
		}
		return os.Chmod(p, perm)
	}
	if err := writeFile("client.key", keyPEM, 0o600); err != nil {
		return err
	}
	if err := writeFile("client.pub", pubB64+"\n", 0o644); err != nil {
		return err
	}
	if err := writeFile("token", token+"\n", 0o600); err != nil {
		return err
	}
	fmt.Printf("wrote %s/client.key (600), %s/client.pub, %s/token (600)\n", *outDir, *outDir, *outDir)
	fmt.Printf("credential_id after registration: %s\n", credID)
	return nil
}
