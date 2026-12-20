// relayd is the Relay messenger's server: a lean store-and-forward relay
// that never sees plaintext or private keys.
package main

import (
	"context"
	"encoding/base64"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"log/slog"
	"net"
	"net/http"
	"os"
	"os/signal"
	"os/user"
	"strconv"
	"strings"
	"syscall"
	"time"

	"github.com/quic-go/quic-go/http3"
	"github.com/relayapp/relay-server/gen/relaypb"
	"github.com/relayapp/relay-server/internal/api"
	"github.com/relayapp/relay-server/internal/apns"
	"github.com/relayapp/relay-server/internal/appattest"
	"github.com/relayapp/relay-server/internal/blob"
	"github.com/relayapp/relay-server/internal/devicecheck"
	"github.com/relayapp/relay-server/internal/fcm"
	"github.com/relayapp/relay-server/internal/history"
	"github.com/relayapp/relay-server/internal/hub"
	"github.com/relayapp/relay-server/internal/idtoken"
	"github.com/relayapp/relay-server/internal/inbox"
	"github.com/relayapp/relay-server/internal/kt"
	"github.com/relayapp/relay-server/internal/mail"
	"github.com/relayapp/relay-server/internal/oprf"
	"github.com/relayapp/relay-server/internal/privlog"
	"github.com/relayapp/relay-server/internal/sealedsender"
	"github.com/relayapp/relay-server/internal/sendtoken"
	"github.com/relayapp/relay-server/internal/siwa"
	"github.com/relayapp/relay-server/internal/store"
	"github.com/relayapp/relay-server/internal/supporter"
	"github.com/relayapp/relay-server/internal/tunnel"
)

// runBlobGC periodically reaps attachment blobs older than ttl.
func runBlobGC(blobs *blob.Store, ttl time.Duration) {
	ticker := time.NewTicker(time.Hour)
	defer ticker.Stop()
	for range ticker.C {
		if err := blobs.GC(ttl); err != nil {
			slog.Warn("blob gc failed", "err", privlog.Error(err))
		}
	}
}

// runRetentionSweeper deletes expired rows from every table with a retention
// window (queue, invites, provisioning sessions, link tokens, reports, nuke
// commands) and devices from links that never finished, at startup and then
// hourly, and prunes the hub's in-memory bookkeeping.
func runRetentionSweeper(st *store.Store, h *hub.Hub) {
	sweep := func() {
		if err := st.PurgeExpired(); err != nil {
			slog.Warn("retention sweep failed", "err", privlog.Error(err))
		}
		reaped, err := st.ReapUnfinishedDevices()
		if err != nil {
			slog.Warn("unfinished-device sweep failed", "err", privlog.Error(err))
		}
		for _, d := range reaped {
			h.DisconnectDevice(d.AccountID, d.DeviceID, "device removed")
			// Device ids start at 1, so 0 excludes no one.
			h.BroadcastDeviceListChanged(d.AccountID, 0, relaypb.DeviceListChanged_DEVICE_REMOVED, d.DeviceID)
		}
		h.Prune(store.QueueTTL)
	}
	sweep()
	ticker := time.NewTicker(time.Hour)
	defer ticker.Stop()
	for range ticker.C {
		sweep()
	}
}

// runSupabaseDeletionRetry retries queued Supabase auth-user deletions (left by
// account deletions that couldn't reach Supabase) at startup and then hourly.
func runSupabaseDeletionRetry(h *api.Server) {
	h.RetrySupabaseDeletions(context.Background())
	ticker := time.NewTicker(time.Hour)
	defer ticker.Stop()
	for range ticker.C {
		h.RetrySupabaseDeletions(context.Background())
	}
}

// openHistory sets up history backup storage. A misconfigured remote is fatal
// (it was asked for); an unusable local directory only disables the feature,
// so the relay itself keeps running.
func openHistory(nameKey []byte, dir string, minFree int64, remoteURL, secretFile string) *history.Storage {
	var remote *history.RemoteClient
	if remoteURL != "" {
		secret, err := history.LoadSecret(secretFile)
		if err != nil {
			slog.Error("-history-remote-url needs a readable -history-remote-secret-file", "err", privlog.Error(err))
			os.Exit(1)
		}
		remote = history.NewRemote(remoteURL, secret)
		go remote.Run(context.Background())
	}
	local, err := history.OpenDir(dir)
	if err != nil {
		slog.Error("history backup disabled: cannot open -history-dir", "err", privlog.Error(err))
		return nil
	}
	slog.Info("history backup enabled", "dir", dir, "minFree", minFree, "remote", remoteURL != "")
	return history.NewStorage(nameKey, local, minFree, remote)
}

// runHistorySweeper deletes history blobs no row refers to, hourly.
func runHistorySweeper(h *api.Server) {
	ticker := time.NewTicker(time.Hour)
	defer ticker.Stop()
	for range ticker.C {
		h.SweepHistory(context.Background())
	}
}

// envOr returns the environment variable's value, or def when it's unset or empty.
func envOr(key, def string) string {
	if v := os.Getenv(key); v != "" {
		return v
	}
	return def
}

// parseLogLevel maps the -log-level flag to a slog level.
func parseLogLevel(v string) (slog.Level, error) {
	var l slog.Level
	err := l.UnmarshalText([]byte(v))
	return l, err
}

// runRateLimiterGC periodically removes stale keys from the in-memory rate
// limiters so they don't grow unboundedly in long-running deployments.
func runRateLimiterGC(h *api.Server) {
	ticker := time.NewTicker(time.Hour)
	defer ticker.Stop()
	for range ticker.C {
		h.PruneStaleLimiterKeys()
	}
}

func main() {
	addr := flag.String("addr", ":8080", "listen address")
	// Secrets can come from the environment (e.g. a root-only systemd
	// EnvironmentFile) so they never appear in the unit file or in ps.
	// No built-in default: a guessable relay:relay DSN must never be what a
	// misconfigured deployment silently falls back to.
	dsn := flag.String("dsn", envOr("RELAY_DSN", ""), "PostgreSQL DSN (required; default $RELAY_DSN)")
	tlsCert := flag.String("tls-cert", "", "path to TLS certificate (enables HTTPS/WSS)")
	tlsKey := flag.String("tls-key", "", "path to TLS private key")
	blobDir := flag.String("blobs", "attachments", "directory for encrypted attachment blobs")
	maxAttachment := flag.Int64("max-attachment", 25<<20, "max attachment blob size in bytes")
	blobTTL := flag.Duration("attachment-ttl", 14*24*time.Hour, "how long to keep attachment blobs")
	attachDailyBytes := flag.Int64("attachment-daily-bytes", 2<<30, "per-account attachment upload budget in bytes per rolling day")
	attachDailyCount := flag.Int("attachment-daily-count", 1000, "per-account attachment allocations per rolling day")
	attachDiskCap := flag.Int64("attachment-disk-cap", api.DefaultAttachmentDiskCap, "global attachment disk watermark in bytes: new allocations/uploads get 507 once the blob directory holds this much (0 = unlimited)")
	logLevel := flag.String("log-level", "warn", "minimum log level: debug, info, warn or error (per-connection/per-message events are debug)")
	apnsKey := flag.String("apns-key", "", "path to APNs .p8 auth key (enables push)")
	apnsKeyID := flag.String("apns-key-id", "", "APNs key id")
	apnsTeamID := flag.String("apns-team-id", "", "Apple team id")
	apnsTopic := flag.String("apns-topic", "app.relaymsg", "APNs topic (app bundle id)")
	apnsProduction := flag.Bool("apns-production", false, "use the APNs production host (default: sandbox)")
	ktRotate := flag.Bool("kt-rotate-sign-key", false, "replace the key transparency signing key with a new one the old one endorses, then exit")
	ktKeyDir := flag.String("kt-key-dir", "", "directory holding the key transparency VRF and signing keys (created on first run; never replace them); empty = key transparency off")
	fallbackHostsFile := flag.String("fallback-hosts-file", "", "file of fallback hostnames (one per line, newest first) written by fallbackrotate; served at GET /v1/fallbacks")
	fallbackKeyFile := flag.String("fallback-key-file", "", "file holding the secret the fallback Workers send; lets them pass on the real client address")
	trustedProxies := flag.String("trusted-proxies", "", "honour CF-Connecting-IP only from these proxies: \"cloudflare\" (built-in Cloudflare ranges) or comma-separated CIDRs; empty = never")
	siwaKey := flag.String("siwa-key", "", "path to a Sign in with Apple .p8 key (enables revoking the user's Apple grant on DELETE /v1/accounts/me)")
	siwaKeyID := flag.String("siwa-key-id", "", "Sign in with Apple key id")
	siwaTeamID := flag.String("siwa-team-id", "", "Apple team id for Sign in with Apple (default: -apns-team-id)")
	siwaClientID := flag.String("siwa-client-id", "app.relaymsg", "Sign in with Apple client id (the app's bundle id)")
	fcmServiceAccount := flag.String("fcm-service-account", "", "path to a Firebase service-account JSON key (enables FCM push for Android devices)")
	turnURLs := flag.String("turn-urls", "", "comma-separated TURN server URLs (enables dynamic TURN credentials)")
	turnSecret := flag.String("turn-secret", os.Getenv("RELAY_TURN_SECRET"), "shared HMAC-SHA1 secret for coturn REST API credential generation (default $RELAY_TURN_SECRET)")
	turnStatusURL := flag.String("turn-status-url", "", "turnload agent URL on the TURN box (e.g. http://turn.example:9478/status); with -cloudflare-turn-key-id, calls fail over to Cloudflare before coturn is overloaded")
	cfTURNKeyID := flag.String("cloudflare-turn-key-id", "", "Cloudflare Realtime TURN key id (enables failover to Cloudflare TURN when our coturn is down or overloaded)")
	cfTURNTokenFile := flag.String("cloudflare-turn-token-file", "", "path to a file holding the Cloudflare TURN key's API token")
	demoCodeFile := flag.String("demo-code-file", "", "path to a file holding the App Review sign-in code (enables POST /v1/accounts/demo-signin)")
	supabaseURL := flag.String("supabase-url", "", "Supabase project URL (enables social-login account recovery via POST /v1/accounts/oauth)")
	supabaseAnonKey := flag.String("supabase-anon-key", "", "Supabase anon API key (sent as the apikey header when verifying user tokens)")
	twilioAccountSID := flag.String("twilio-account-sid", "", "Twilio account SID (with -twilio-auth-token-file and -twilio-verify-service-sid, enables optional phone numbers)")
	twilioAuthTokenFile := flag.String("twilio-auth-token-file", "", "path to a file holding the Twilio auth token")
	twilioVerifySID := flag.String("twilio-verify-service-sid", "", "Twilio Verify service SID used to text phone-number codes")
	phonePrefixes := flag.String("phone-allowed-prefixes", "+61", "comma-separated calling codes phone numbers may have, e.g. +61,+64")
	phoneDailyCap := flag.Int("phone-daily-cap", 30, "most phone-number codes texted per day, across all accounts")
	appAttestOff := flag.Bool("phone-signin-without-app-attest", false, "DEVELOPMENT ONLY: let new devices request phone sign-in codes without App Attest (the simulator has none)")
	appAttestDev := flag.Bool("app-attest-allow-development", false, "accept App Attest keys from development (Xcode-installed) builds as well as TestFlight and App Store builds")
	deviceCheckKey := flag.String("devicecheck-key", "", "path to a .p8 key with DeviceCheck enabled (enables device bans)")
	deviceCheckKeyID := flag.String("devicecheck-key-id", "", "the DeviceCheck key's id")
	deviceCheckDev := flag.Bool("devicecheck-allow-development", false, "also read DeviceCheck tokens from development (Xcode-installed) builds")
	requireDeviceCheck := flag.Bool("require-device-check", false, "refuse sign-up and sign-in without a readable DeviceCheck token; only once every build in use sends one")
	supabaseServiceKeyFile := flag.String("supabase-service-key-file", "", "path to a file holding the Supabase service-role key (enables deleting the Supabase auth user on account deletion)")
	sealedKey := flag.String("sealed-sender-trust-key", "", "path to the sealed-sender trust-root private key (hex, 32 bytes); generated if absent, enables GET /v1/certificate/delivery")
	oprfKey := flag.String("oprf-key", "", "path to the blinded-discovery OPRF secret key (hex ristretto255 scalar); generated if absent, enables /v1/directory/*")
	passkeyRPID := flag.String("passkey-rp-id", api.DefaultPasskeyRPID, "WebAuthn relying party ID for passkey sign-in")
	passkeyOrigins := flag.String("passkey-origins", api.DefaultPasskeyOrigin, "comma-separated origins accepted in passkey clientDataJSON")
	inboxOn := flag.Bool("inbox", true, "with -resend-key-file: pull mail sent to -inbox-domain's addresses from Resend for relayadmin's Mail tab, and send its replies")
	inboxDomain := flag.String("inbox-domain", "relaymsg.app", "the domain whose received mail -inbox keeps")
	inboxEvery := flag.Duration("inbox-every", time.Minute, "how often -inbox checks for new mail")
	resendKeyFile := flag.String("resend-key-file", "", "path to a file holding the Resend API key; enables email codes (POST /v1/email/code)")
	emailFrom := flag.String("email-from", "Relay <codes@relaymsg.app>", "From address for code emails (its domain must be verified with Resend)")
	emailDailyCap := flag.Int("email-daily-cap", 90, "code emails sent per day across everyone (Resend's free plan allows 100)")
	appleSignIn := flag.Bool("apple-sign-in", false, "verify Sign in with Apple tokens for -apns-topic (POST /v1/identity/apple); needs -oprf-key")
	googleClientID := flag.String("google-client-id", "", "the app's Google OAuth client id; enables POST /v1/identity/google (needs -oprf-key)")
	migrateSupabase := flag.Bool("migrate-supabase", false, "give Supabase-linked accounts the relay's own Apple/Google links and email tokens, then exit")
	tunnelKey := flag.String("tunnel-key", "", "path to the encrypted tunnel's private key (created on first run; the app builds in its public half, so never replace it); empty = no /v1/t")
	sendTokenKey := flag.String("send-token-key", "", "path to the anonymous send-token key (created on first run; the app builds in its public half, so never replace it); empty = sealed sends limited by IP only")
	sendTokenPublic := flag.Bool("send-token-public-key", false, "print the send-token key's public half (base64) and exit")
	requireSendTokens := flag.Bool("require-send-tokens", false, "refuse anonymous sends, rings and sealed fetches without a send token (426, update the app)")
	tunnelOnly := flag.Bool("tunnel-only", false, "refuse direct requests (426, update the app) except attachments and public keys; needs -tunnel-key")
	tunnelPublic := flag.Bool("tunnel-public-key", false, "print the tunnel key's public half (base64) and exit")
	supporterKey := flag.String("supporter-key", "", "path to the Relay Supporter credential master secret (hex, 32 bytes); generated if absent, enables /v1/supporter/*")
	supporterAttachment := flag.Int64("max-supporter-attachment", 95<<20+1024, "max attachment blob size in bytes for Relay Supporter accounts (Cloudflare caps one request at 100 MB)")
	supporterSandbox := flag.Bool("supporter-allow-sandbox", false, "accept App Store sandbox (TestFlight) purchases for Relay Supporter; their credentials last an hour")
	historyDir := flag.String("history-dir", "/var/lib/relay/history", "directory for encrypted chat-history backup segments")
	historyMinFree := flag.Int64("history-min-free", 2<<30, "free bytes to keep on the -history-dir filesystem; below it new segments go to -history-remote-url")
	historyRemoteURL := flag.String("history-remote-url", "", "historyd base URL for segments when local disk is low (e.g. https://turn.example:9479)")
	historyRemoteSecretFile := flag.String("history-remote-secret-file", "", "path to the secret shared with historyd")
	adminSocket := flag.String("admin-socket", "", "Unix socket path for relayadmin's read-only GET /status (counts and health only); empty = off")
	adminSocketGroup := flag.String("admin-socket-group", "", "group given read/write on -admin-socket (relayadmin's group); empty = relayd's own")
	flag.Parse()
	startedAt := time.Now()
	if *sendTokenPublic {
		is, err := sendtoken.LoadOrCreateIssuer(*sendTokenKey)
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
		fmt.Println(base64.StdEncoding.EncodeToString(is.PublicKey()))
		return
	}
	if *tunnelPublic {
		key, err := tunnel.LoadOrCreateKey(*tunnelKey)
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
		fmt.Println(base64.StdEncoding.EncodeToString(key.PublicKey()))
		return
	}
	if *ktRotate {
		pub, err := kt.RotateSignKey(*ktKeyDir)
		if err != nil {
			slog.Error("rotate kt signing key", "err", err)
			os.Exit(1)
		}
		fmt.Printf("new key transparency signing key: %s\nrestart relayd to use it\n", base64.StdEncoding.EncodeToString(pub))
		return
	}

	level, err := parseLogLevel(*logLevel)
	if err != nil {
		slog.Error("invalid -log-level", "value", *logLevel)
		os.Exit(1)
	}
	slog.SetDefault(slog.New(slog.NewTextHandler(os.Stderr, &slog.HandlerOptions{Level: level})))

	if *dsn == "" {
		slog.Error("no database configured: pass -dsn or set RELAY_DSN (e.g. postgres:///relay?host=/var/run/postgresql)")
		os.Exit(1)
	}
	if (*tlsCert == "") != (*tlsKey == "") {
		slog.Error("-tls-cert and -tls-key must be provided together")
		os.Exit(1)
	}

	st, err := store.Open(*dsn)
	if err != nil {
		slog.Error("failed to open store", "err", privlog.Error(err))
		os.Exit(1)
	}
	defer st.Close()

	blobs, err := blob.Open(*blobDir, *maxAttachment)
	if err != nil {
		slog.Error("failed to open blob store", "err", privlog.Error(err))
		os.Exit(1)
	}
	go runBlobGC(blobs, *blobTTL)

	h := hub.New(st)
	go runRetentionSweeper(st, h)
	if *apnsKey != "" {
		pusher, err := apns.New(*apnsKey, *apnsKeyID, *apnsTeamID, *apnsTopic, *apnsProduction)
		if err != nil {
			slog.Error("failed to load APNs key", "err", privlog.Error(err))
			os.Exit(1)
		}
		h.SetPusher(pusher)
		h.SetVoIPPusher(pusher) // same key/cert sends VoIP pushes on the .voip sub-topic
		slog.Info("apns push enabled", "topic", *apnsTopic, "production", *apnsProduction)
	}
	if *fcmServiceAccount != "" {
		fcmPusher, err := fcm.New(*fcmServiceAccount)
		if err != nil {
			slog.Error("failed to load FCM service account", "err", privlog.Error(err))
			os.Exit(1)
		}
		h.SetFCMPusher(fcmPusher)
		slog.Info("fcm push enabled")
	}

	apiServer := api.New(st, h, blobs, *turnURLs, *turnSecret)
	if *demoCodeFile != "" {
		code, err := os.ReadFile(*demoCodeFile)
		if err != nil {
			slog.Error("read demo code", "err", err)
			os.Exit(1)
		}
		apiServer.SetDemoCode(string(code))
		slog.Info("review-code demo sign-in enabled")
	}
	if *twilioAccountSID != "" && *twilioAuthTokenFile != "" && *twilioVerifySID != "" {
		token, err := os.ReadFile(*twilioAuthTokenFile)
		if err != nil {
			slog.Error("read twilio auth token", "err", err)
			os.Exit(1)
		}
		var prefixes []string
		for _, p := range strings.Split(*phonePrefixes, ",") {
			if p = strings.TrimSpace(p); p != "" {
				prefixes = append(prefixes, p)
			}
		}
		apiServer.SetPhoneVerification(
			api.NewTwilioVerify(*twilioAccountSID, strings.TrimSpace(string(token)), *twilioVerifySID),
			prefixes, *phoneDailyCap)
		slog.Info("phone numbers enabled", "prefixes", prefixes, "dailyCap", *phoneDailyCap)
		// Phone sign-in from a new device needs App Attest, for the app id
		// "<team id>.<bundle id>".
		if *apnsTeamID != "" {
			v, err := appattest.NewVerifier(*apnsTeamID+"."+*apnsTopic, *appAttestDev)
			if err != nil {
				slog.Error("app attest", "err", err)
				os.Exit(1)
			}
			apiServer.SetAppAttest(v)
			slog.Info("phone sign-in enabled (App Attest)", "development", *appAttestDev)
		}
		if *appAttestOff {
			apiServer.SetPhoneSignInWithoutAppAttest(true)
			slog.Warn("phone sign-in codes don't require App Attest (development only)")
		}
	}
	if *deviceCheckKey != "" {
		c, err := devicecheck.New(*deviceCheckKey, *deviceCheckKeyID, *apnsTeamID, *deviceCheckDev)
		if err != nil {
			slog.Error("devicecheck", "err", err)
			os.Exit(1)
		}
		apiServer.SetDeviceCheck(c, *requireDeviceCheck)
		slog.Info("device bans enabled (DeviceCheck)", "development", *deviceCheckDev, "required", *requireDeviceCheck)
	}
	if *cfTURNKeyID != "" {
		token, err := os.ReadFile(*cfTURNTokenFile)
		if err != nil {
			slog.Error("read cloudflare turn token", "err", err)
			os.Exit(1)
		}
		probeAddr := turnProbeAddr(*turnURLs)
		if probeAddr == "" {
			slog.Error("-cloudflare-turn-key-id needs a turn: URL in -turn-urls to health-check")
			os.Exit(1)
		}
		health := api.NewTURNHealth(probeAddr, *turnStatusURL)
		go health.Run(context.Background())
		apiServer.SetTURNFailover(health, &api.CloudflareTURN{
			KeyID: *cfTURNKeyID, APIToken: strings.TrimSpace(string(token)),
		})
		slog.Info("turn failover to cloudflare enabled", "probe", probeAddr, "status", *turnStatusURL)
	}
	var origins []string
	for _, o := range strings.Split(*passkeyOrigins, ",") {
		if o = strings.TrimSpace(o); o != "" {
			origins = append(origins, o)
		}
	}
	if err := apiServer.SetPasskeyRP(*passkeyRPID, origins); err != nil {
		slog.Error("invalid passkey config", "err", err)
		os.Exit(1)
	}
	apiServer.SetAttachmentQuota(*attachDailyBytes, *attachDailyCount)
	apiServer.SetAttachmentDiskCap(*attachDiskCap)
	if *supabaseURL != "" {
		apiServer.SetSupabaseAuth(*supabaseURL, *supabaseAnonKey)
		slog.Info("supabase social login enabled", "url", *supabaseURL)
		if *supabaseServiceKeyFile != "" {
			key, err := os.ReadFile(*supabaseServiceKeyFile)
			if err != nil {
				slog.Error("read supabase service key", "err", err)
				os.Exit(1)
			}
			apiServer.SetSupabaseServiceKey(string(key))
			slog.Info("supabase auth-user deletion enabled")
			go runSupabaseDeletionRetry(apiServer)
		}
	}
	if *ktKeyDir != "" {
		vrfKey, signKey, err := kt.LoadOrCreateKeys(*ktKeyDir)
		if err != nil {
			slog.Error("kt keys", "err", err)
			os.Exit(1)
		}
		dir := kt.NewDirectory(vrfKey, signKey)
		histories, heads, err := st.KTLoad()
		if err != nil {
			slog.Error("kt load", "err", err)
			os.Exit(1)
		}
		for account, versions := range histories {
			dir.Restore(account, versions)
		}
		dir.RestoreLog(heads)
		if err := dir.CheckRestored(); err != nil {
			slog.Error("kt: stored directory doesn't match its last head", "err", err)
			os.Exit(1)
		}
		apiServer.SetKeyTransparency(dir, time.Minute)
		endorsements, err := kt.LoadEndorsements(*ktKeyDir)
		if err != nil {
			slog.Error("kt endorsements", "err", err)
			os.Exit(1)
		}
		apiServer.SetKeyTransparencyEndorsements(endorsements)
		slog.Info("key transparency enabled", "epochs", len(heads))
	}
	if *fallbackHostsFile != "" {
		apiServer.SetFallbackHostsFile(*fallbackHostsFile)
	}
	if *fallbackKeyFile != "" {
		key, err := os.ReadFile(*fallbackKeyFile)
		if err != nil {
			slog.Error("read fallback key", "err", err)
			os.Exit(1)
		}
		api.SetFallbackKey(string(key))
	}
	if err := api.SetTrustedProxies(*trustedProxies); err != nil {
		slog.Error("invalid -trusted-proxies", "err", err)
		os.Exit(1)
	}
	if *siwaKey != "" {
		teamID := *siwaTeamID
		if teamID == "" {
			teamID = *apnsTeamID
		}
		revoker, err := siwa.New(*siwaKey, *siwaKeyID, teamID, *siwaClientID)
		if err != nil {
			slog.Error("failed to load Sign in with Apple key", "err", privlog.Error(err))
			os.Exit(1)
		}
		apiServer.SetAppleRevoker(revoker)
		slog.Info("sign in with apple token revocation enabled", "clientId", *siwaClientID)
	}
	if *sealedKey != "" {
		trustRoot, err := sealedsender.LoadOrCreateTrustRoot(*sealedKey)
		if err != nil {
			slog.Error("failed to load sealed-sender trust root", "err", privlog.Error(err))
			os.Exit(1)
		}
		if err := apiServer.SetSealedSender(trustRoot); err != nil {
			slog.Error("failed to init sealed sender", "err", privlog.Error(err))
			os.Exit(1)
		}
		// The client must embed this trust-root public key to validate certs.
		slog.Info("sealed sender enabled",
			"trustRootPublicBase64", base64.StdEncoding.EncodeToString(trustRoot.Public))
	}
	if *supporterKey != "" {
		issuer, err := supporter.LoadOrCreateIssuer(*supporterKey)
		if err != nil {
			slog.Error("failed to load supporter key", "err", privlog.Error(err))
			os.Exit(1)
		}
		verifier, err := supporter.NewAppStoreVerifier(*apnsTopic, supporter.ProductIDs, *supporterSandbox)
		if err != nil {
			slog.Error("failed to init App Store verification", "err", privlog.Error(err))
			os.Exit(1)
		}
		apiServer.SetSupporter(issuer, verifier)
		apiServer.SetSupporterAttachmentMax(*supporterAttachment)
		slog.Info("relay supporter enabled", "sandbox", *supporterSandbox)
	}
	if *resendKeyFile != "" {
		key, err := os.ReadFile(*resendKeyFile)
		if err != nil {
			slog.Error("read resend key", "err", privlog.Error(err))
			os.Exit(1)
		}
		apiServer.SetEmailCodes(mail.NewResend(strings.TrimSpace(string(key)), *emailFrom), *emailDailyCap)
		slog.Info("email codes enabled")
		if *inboxOn {
			ib := inbox.New(inbox.NewResendAPI(strings.TrimSpace(string(key))), st, *inboxDomain)
			apiServer.SetInbox(ib)
			go ib.Run(context.Background(), *inboxEvery)
			slog.Info("inbox enabled", "domain", *inboxDomain)
		}
	}
	if *tunnelKey != "" {
		key, err := tunnel.LoadOrCreateKey(*tunnelKey)
		if err != nil {
			slog.Error("failed to load tunnel key", "err", privlog.Error(err))
			os.Exit(1)
		}
		apiServer.SetTunnel(key)
		apiServer.SetTunnelOnly(*tunnelOnly)
		slog.Info("encrypted tunnel enabled", "required", *tunnelOnly)
	}
	if *sendTokenKey != "" {
		is, err := sendtoken.LoadOrCreateIssuer(*sendTokenKey)
		if err != nil {
			slog.Error("failed to load send-token key", "err", privlog.Error(err))
			os.Exit(1)
		}
		apiServer.SetSendTokens(is, *requireSendTokens)
		slog.Info("anonymous send tokens enabled", "required", *requireSendTokens)
	}
	if *oprfKey != "" {
		key, err := oprf.LoadOrCreateKey(*oprfKey)
		if err != nil {
			slog.Error("failed to load OPRF key", "err", privlog.Error(err))
			os.Exit(1)
		}
		if err := apiServer.SetOPRF(key); err != nil {
			slog.Error("failed to init blinded discovery", "err", privlog.Error(err))
			os.Exit(1)
		}
		slog.Info("blinded discovery enabled")
		// Apple and Google links are keyed from the OPRF key too.
		var apple, google *idtoken.Verifier
		if *appleSignIn {
			apple = idtoken.NewVerifier(idtoken.Apple(*apnsTopic))
		}
		if *googleClientID != "" {
			google = idtoken.NewVerifier(idtoken.Google(*googleClientID))
		}
		apiServer.SetIdentityProviders(apple, google)
		// Blob names are keyed from the OPRF key: no new secret to keep, and
		// the names stay findable across restarts. Never sent to historyd.
		if hs := openHistory(key.DeriveKey("history-blob-names"), *historyDir, *historyMinFree,
			*historyRemoteURL, *historyRemoteSecretFile); hs != nil {
			apiServer.SetHistory(hs)
			go runHistorySweeper(apiServer)
		}
	} else {
		slog.Warn("no -oprf-key: blinded discovery, email features, the 7-day username reuse cooldown and history backup are disabled")
	}
	apiHandler := apiServer.Handler()
	go runRateLimiterGC(apiServer)
	if *adminSocket != "" {
		if err := serveAdminSocket(*adminSocket, *adminSocketGroup, apiServer.AdminHandler(startedAt)); err != nil {
			slog.Error("admin socket", "err", err)
			os.Exit(1)
		}
		slog.Info("admin status socket enabled", "path", *adminSocket)
	}

	// With TLS, serve HTTP/3 (QUIC) on UDP alongside HTTP/2 on TCP. Clients
	// with assumesHTTP3Capable try QUIC first and fall back to TCP.
	var h3srv *http3.Server
	servedHandler := apiHandler

	tlsEnabled := *tlsCert != ""
	if tlsEnabled {
		h3srv = &http3.Server{
			Addr:    *addr,
			Handler: apiHandler,
		}
		// Wrap the TCP handler so HTTP/2 responses advertise Alt-Svc: h3,
		// letting any client discover HTTP/3 even without assumesHTTP3Capable.
		inner := apiHandler
		servedHandler = http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			h3srv.SetQUICHeaders(w.Header()) //nolint:errcheck
			inner.ServeHTTP(w, r)
		})
		go func() {
			slog.Info("http/3 listening", "addr", *addr)
			if err := h3srv.ListenAndServeTLS(*tlsCert, *tlsKey); err != nil {
				slog.Warn("http/3 server stopped", "err", err)
			}
		}()
	}

	if *migrateSupabase {
		linked, emails, skipped, err := apiServer.MigrateSupabaseIdentities(context.Background())
		fmt.Printf("migrated: %d Apple/Google links, %d email tokens, %d Supabase users gone\n", linked, emails, skipped)
		if err != nil {
			fmt.Fprintln(os.Stderr, "migration stopped:", err)
			os.Exit(1)
		}
		return
	}

	srv := &http.Server{
		Addr:              *addr,
		Handler:           servedHandler,
		ReadHeaderTimeout: 10 * time.Second,
		// No blanket ReadTimeout/WriteTimeout: the WebSocket is long-lived.
		// Ordinary requests get per-request deadlines from the API handler
		// (30 s read / 60 s write; 10 min for attachment transfers).
		IdleTimeout:    120 * time.Second,
		MaxHeaderBytes: 16 << 10,
		// Discard stdlib HTTP error logs: they include client IP addresses
		// (e.g. TLS handshake failures from scanners), which would otherwise
		// persist in the systemd journal.
		ErrorLog: log.New(io.Discard, "", 0),
	}

	go func() {
		slog.Info("relayd listening", "addr", *addr, "tls", tlsEnabled)
		var err error
		if tlsEnabled {
			err = srv.ListenAndServeTLS(*tlsCert, *tlsKey)
		} else {
			err = srv.ListenAndServe()
		}
		if err != nil && !errors.Is(err, http.ErrServerClosed) {
			slog.Error("server failed", "err", privlog.Error(err))
			os.Exit(1)
		}
	}()

	stop := make(chan os.Signal, 1)
	signal.Notify(stop, os.Interrupt, syscall.SIGTERM)
	<-stop

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if h3srv != nil {
		h3srv.Close()
	}
	srv.Shutdown(ctx)
	slog.Info("relayd stopped")
}

// serveAdminSocket serves h on a Unix socket at path, readable and writable
// only by relayd and group. A leftover socket from an earlier run is replaced;
// any other file at path is an error.
func serveAdminSocket(path, group string, h http.Handler) error {
	if fi, err := os.Lstat(path); err == nil {
		if fi.Mode()&os.ModeSocket == 0 {
			return fmt.Errorf("%s exists and isn't a socket", path)
		}
		if err := os.Remove(path); err != nil {
			return err
		}
	}
	ln, err := net.Listen("unix", path)
	if err != nil {
		return err
	}
	if err := os.Chmod(path, 0o660); err != nil {
		ln.Close()
		return err
	}
	if group != "" {
		g, err := user.LookupGroup(group)
		if err != nil {
			ln.Close()
			return err
		}
		gid, err := strconv.Atoi(g.Gid)
		if err != nil {
			ln.Close()
			return err
		}
		if err := os.Chown(path, -1, gid); err != nil {
			ln.Close()
			return err
		}
	}
	srv := &http.Server{
		Handler:           h,
		ReadHeaderTimeout: 5 * time.Second,
		ReadTimeout:       10 * time.Second,
		WriteTimeout:      10 * time.Second,
		ErrorLog:          log.New(io.Discard, "", 0),
	}
	go func() {
		if err := srv.Serve(ln); err != nil && !errors.Is(err, http.ErrServerClosed) {
			slog.Warn("admin socket stopped", "err", privlog.Error(err))
		}
	}()
	return nil
}

// turnProbeAddr returns host:port of the first plain turn: URL (UDP), for the
// health prober.
func turnProbeAddr(urls string) string {
	for _, u := range strings.Split(urls, ",") {
		u = strings.TrimSpace(u)
		if !strings.HasPrefix(u, "turn:") {
			continue
		}
		hostport := strings.TrimPrefix(u, "turn:")
		if i := strings.IndexByte(hostport, '?'); i >= 0 {
			hostport = hostport[:i]
		}
		if !strings.Contains(hostport, ":") {
			hostport += ":3478"
		}
		return hostport
	}
	return ""
}
