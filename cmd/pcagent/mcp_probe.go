package main

import (
	"bufio"
	"context"
	"errors"
	"flag"
	"fmt"
	"net"
	"net/http"
	"os"
	"os/signal"
	"strings"
	"syscall"
	"time"

	"pcagent/internal/mcpprobe"
)

// Deliberately isolated from serve and the production credential store.
// Consent commands are stdin-only; there is no HTTP management API.
func runMCPProbe(args []string) error {
	fs := flag.NewFlagSet("mcp-probe", flag.ContinueOnError)
	listen := fs.String("listen", "127.0.0.1:18887", "probe loopback listener")
	public := fs.String("public-url", "", "exact HTTPS origin, including port if applicable")
	if err := fs.Parse(args); err != nil { return err }
	if fs.NArg() != 0 { return fmt.Errorf("unexpected argument") }
	host, _, err := net.SplitHostPort(*listen)
	if err != nil || host != "127.0.0.1" { return fmt.Errorf("probe must bind to 127.0.0.1") }
	p, err := mcpprobe.New(*public, os.Stderr)
	if err != nil { return err }
	ln, err := net.Listen("tcp", *listen)
	if err != nil { return err }
	srv := &http.Server{Handler: p, ReadHeaderTimeout: 5*time.Second, ReadTimeout: 10*time.Second, WriteTimeout: 15*time.Second, IdleTimeout: 15*time.Second, MaxHeaderBytes: 32<<10}
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	done := make(chan error, 1)
	go func(){ done <- srv.Serve(ln) }()
	fmt.Fprintln(os.Stderr, "Read-only probe; no production credentials or PC operations. Commands: open, close, list, approve ID, deny ID, revoke ID, quit.")
	go func(){
		sc := bufio.NewScanner(os.Stdin)
		for sc.Scan() {
			v := strings.Fields(sc.Text())
			if len(v)==1 && v[0]=="quit" { break }
			fmt.Fprintln(os.Stderr, p.Command(v))
		}
		// EOF also stops the experimental service.
		stop()
	}()
	select {
	case <-ctx.Done():
	case err := <-done:
		if !errors.Is(err,http.ErrServerClosed) { return err }
	}
	p.Close()
	c, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	if err := srv.Shutdown(c); err != nil { _ = srv.Close(); return err }
	return nil
}
