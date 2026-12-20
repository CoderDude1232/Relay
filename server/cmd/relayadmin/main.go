// relayadmin is Relay's admin panel (docs/ADMIN_PANEL.md). It listens on
// loopback only and is reached through a Cloudflare Tunnel behind Cloudflare
// Access.
//
//	relayadmin serve        run the panel
//	relayadmin enroll       print a one-time link to add an admin passkey
//	relayadmin verify-audit check the audit log's hash chain
package main

import (
	"context"
	"crypto/rand"
	"encoding/base64"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"log/slog"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/signal"
	"strings"
	"syscall"
	"time"

	"github.com/relayapp/relay-server/internal/admin"
)

func main() {
	slog.SetDefault(slog.New(slog.NewTextHandler(os.Stderr, &slog.HandlerOptions{Level: slog.LevelInfo})))
	cmd, args := "serve", os.Args[1:]
	if len(args) > 0 && !strings.HasPrefix(args[0], "-") {
		cmd, args = args[0], args[1:]
	}
	var err error
	switch cmd {
	case "serve":
		err = serve(args)
	case "enroll":
		err = enroll(args)
	case "verify-audit":
		err = verifyAudit(args)
	default:
		err = fmt.Errorf("unknown command %q (serve, enroll, verify-audit)", cmd)
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, "relayadmin:", err)
		os.Exit(1)
	}
}

func dsnFlag(fs *flag.FlagSet) *string {
	return fs.String("dsn", os.Getenv("RELAYADMIN_DSN"),
		"PostgreSQL DSN for the relayadmin role (default $RELAYADMIN_DSN)")
}

func openDB(dsn string) (*admin.DB, error) {
	if dsn == "" {
		return nil, errors.New("no database: pass -dsn or set RELAYADMIN_DSN")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	return admin.OpenDB(ctx, dsn)
}

func serve(args []string) error {
	fs := flag.NewFlagSet("serve", flag.ExitOnError)
	addr := fs.String("addr", "127.0.0.1:8090", "listen address (loopback only; cloudflared connects here)")
	dsn := dsnFlag(fs)
	origin := fs.String("origin", "https://admin.relaymsg.app", "the panel's public origin; its host is the passkey RP id")
	team := fs.String("access-team", "", "Cloudflare Access team name (the <team> in <team>.cloudflareaccess.com)")
	aud := fs.String("access-aud", "", "the Access application's audience (AUD) tag")
	emails := fs.String("access-emails", "", "comma-separated emails allowed in")
	socket := fs.String("relayd-socket", "/run/relay/admin.sock", "relayd's -admin-socket")
	devEmail := fs.String("dev-no-access", "", "DEVELOPMENT ONLY: skip Cloudflare Access and treat every request as this email; needs a loopback -addr and an http://localhost -origin")
	_ = fs.Parse(args)

	host, _, err := net.SplitHostPort(*addr)
	if err != nil {
		return fmt.Errorf("-addr: %w", err)
	}
	if ip := net.ParseIP(host); host != "localhost" && (ip == nil || !ip.IsLoopback()) {
		return errors.New("-addr must be a loopback address: the panel is only reached through the tunnel")
	}

	var identity admin.Identity
	if *devEmail != "" {
		u, err := url.Parse(*origin)
		if err != nil || u.Scheme != "http" || u.Hostname() != "localhost" {
			return errors.New("-dev-no-access needs -origin http://localhost:<port>")
		}
		slog.Warn("Cloudflare Access is OFF (development only)", "email", *devEmail)
		identity = admin.DevIdentity{EmailAddress: strings.ToLower(*devEmail)}
	} else {
		if !strings.HasPrefix(*origin, "https://") {
			return errors.New("-origin must be https")
		}
		v, err := admin.NewAccessVerifier(*team, *aud, strings.Split(*emails, ","))
		if err != nil {
			return err
		}
		identity = v
	}

	db, err := openDB(*dsn)
	if err != nil {
		return err
	}
	defer db.Close()

	relayd := admin.NewSocketStatus(*socket)
	panel, err := admin.New(admin.Config{
		Origin: *origin, Identity: identity, Store: db, Status: relayd, Accounts: relayd, Mail: relayd, Reporter: relayd,
	})
	if err != nil {
		return err
	}
	if err := db.Audit(context.Background(), "system", admin.ActionPanelStarted, "", ""); err != nil {
		return fmt.Errorf("audit log isn't writable, so the panel won't start: %w", err)
	}

	srv := &http.Server{
		Addr:              *addr,
		Handler:           panel.Handler(),
		ReadHeaderTimeout: 10 * time.Second,
		ReadTimeout:       30 * time.Second,
		WriteTimeout:      30 * time.Second,
		IdleTimeout:       120 * time.Second,
		MaxHeaderBytes:    32 << 10,
		ErrorLog:          log.New(io.Discard, "", 0),
	}
	errc := make(chan error, 1)
	go func() {
		slog.Info("relayadmin listening", "addr", *addr, "origin", *origin)
		errc <- srv.ListenAndServe()
	}()
	stop := make(chan os.Signal, 1)
	signal.Notify(stop, os.Interrupt, syscall.SIGTERM)
	select {
	case err := <-errc:
		return err
	case <-stop:
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	return srv.Shutdown(ctx)
}

func enroll(args []string) error {
	fs := flag.NewFlagSet("enroll", flag.ExitOnError)
	dsn := dsnFlag(fs)
	email := fs.String("email", "", "the admin's Cloudflare Access email")
	name := fs.String("name", "", "a name for the passkey, e.g. \"YubiKey 5C (spare)\"")
	origin := fs.String("origin", "https://admin.relaymsg.app", "the panel's public origin")
	_ = fs.Parse(args)
	if *email == "" || *name == "" {
		return errors.New("enroll needs -email and -name")
	}
	db, err := openDB(*dsn)
	if err != nil {
		return err
	}
	defer db.Close()

	raw := make([]byte, 32)
	if _, err := rand.Read(raw); err != nil {
		return err
	}
	token := base64.RawURLEncoding.EncodeToString(raw)
	ctx := context.Background()
	who := strings.ToLower(*email)
	if err := db.CreateEnrollToken(ctx, []byte(token), who, *name, time.Now().Add(10*time.Minute)); err != nil {
		return err
	}
	if err := db.Audit(ctx, "ssh", admin.ActionEnrollLink, who, "passkey "+*name); err != nil {
		return err
	}
	fmt.Printf("Open this within 10 minutes, signed in to Cloudflare Access as %s:\n\n  %s/enroll#t=%s\n\n", who, *origin, token)
	return nil
}

func verifyAudit(args []string) error {
	fs := flag.NewFlagSet("verify-audit", flag.ExitOnError)
	dsn := dsnFlag(fs)
	_ = fs.Parse(args)
	db, err := openDB(*dsn)
	if err != nil {
		return err
	}
	defer db.Close()
	entries, err := db.AllAudit(context.Background())
	if err != nil {
		return err
	}
	if bad := admin.VerifyChain(entries); bad != 0 {
		return fmt.Errorf("audit chain broken at entry %d (of %d)", bad, len(entries))
	}
	if len(entries) == 0 {
		fmt.Println("audit log is empty")
		return nil
	}
	last := entries[len(entries)-1]
	fmt.Printf("audit chain intact: %d entries, newest %s, head %x\n",
		len(entries), time.UnixMilli(last.At).UTC().Format(time.RFC3339), last.Hash)
	return nil
}
