// Package admin is relayadmin's web panel (docs/ADMIN_PANEL.md): Cloudflare
// Access in front, its own passkey sign-in, an audit log of every sign-in,
// a read-only health page, the abuse-report queue, and suspending or
// deleting a reported account (each behind its own passkey tap). It holds no
// keys and can't reach users.
package admin

import (
	"bytes"
	"context"
	"crypto/rand"
	"embed"
	"encoding/json"
	"errors"
	"fmt"
	"html/template"
	"io/fs"
	"log/slog"
	"net/http"
	"net/url"
	"strings"
	"time"

	"github.com/go-webauthn/webauthn/protocol"
	"github.com/go-webauthn/webauthn/webauthn"
)

//go:embed web
var webFS embed.FS

// Config sets up a Server.
type Config struct {
	// Origin is the panel's public origin, e.g. https://admin.relaymsg.app.
	// Its host is the passkey RP id.
	Origin   string
	Identity Identity
	Store    Store
	Status   StatusSource
	// Accounts carries out account actions; nil turns them off.
	Accounts AccountActions
	// Mail fetches mail, sends replies and links to files; nil turns those off.
	Mail MailActions
	// Reporter sends updates to reporters; nil turns that off.
	Reporter ReporterUpdates
	Now      func() time.Time
}

// Server is the panel's HTTP handler.
type Server struct {
	origin   string
	secure   bool
	identity Identity
	store    Store
	status   StatusSource
	accounts AccountActions
	mail     MailActions
	reporter ReporterUpdates
	now      func() time.Time
	wa       *webauthn.WebAuthn
	sessions *sessionStore
	pages    *template.Template
	static   http.Handler
}

type ctxKey struct{}

const maxJSONBody = 64 << 10

// New builds the panel.
func New(cfg Config) (*Server, error) {
	u, err := url.Parse(cfg.Origin)
	if err != nil || u.Host == "" || u.Path != "" || (u.Scheme != "https" && u.Scheme != "http") {
		return nil, fmt.Errorf("admin: origin must look like https://admin.example.com")
	}
	if cfg.Identity == nil || cfg.Store == nil || cfg.Status == nil {
		return nil, errors.New("admin: identity, store and status are required")
	}
	now := cfg.Now
	if now == nil {
		now = time.Now
	}
	timeout := webauthn.TimeoutConfig{Enforce: true, Timeout: ceremonyTTL, TimeoutUVD: ceremonyTTL}
	wa, err := webauthn.New(&webauthn.Config{
		RPID:          u.Hostname(),
		RPDisplayName: "Relay admin",
		RPOrigins:     []string{cfg.Origin},
		Timeouts:      webauthn.TimeoutsConfig{Login: timeout, Registration: timeout},
	})
	if err != nil {
		return nil, err
	}
	pages, err := template.New("").Funcs(templateFuncs).ParseFS(webFS, "web/*.html")
	if err != nil {
		return nil, err
	}
	static, err := fs.Sub(webFS, "web/static")
	if err != nil {
		return nil, err
	}
	return &Server{
		origin: cfg.Origin, secure: u.Scheme == "https",
		identity: cfg.Identity, store: cfg.Store, status: cfg.Status, accounts: cfg.Accounts, mail: cfg.Mail, reporter: cfg.Reporter, now: now,
		wa: wa, sessions: newSessionStore(now), pages: pages,
		static: http.StripPrefix("/static/", http.FileServerFS(static)),
	}, nil
}

// Handler serves the panel.
func (s *Server) Handler() http.Handler {
	mux := http.NewServeMux()
	mux.Handle("GET /static/", s.static)
	mux.HandleFunc("GET /{$}", s.handleDashboard)
	mux.HandleFunc("GET /login", s.handleLoginPage)
	mux.HandleFunc("POST /login/begin", s.handleLoginBegin)
	mux.HandleFunc("POST /login/finish", s.handleLoginFinish)
	mux.HandleFunc("GET /enroll", s.handleEnrollPage)
	mux.HandleFunc("POST /enroll/begin", s.handleEnrollBegin)
	mux.HandleFunc("POST /enroll/finish", s.handleEnrollFinish)
	mux.HandleFunc("POST /logout", s.handleLogout)
	mux.HandleFunc("GET /reports", s.handleReports)
	mux.HandleFunc("GET /reports/{id}", s.handleReport)
	mux.HandleFunc("POST /reports/{id}/content", s.handleReportContent)
	mux.HandleFunc("GET /reports/{id}/attachments/{idx}", s.handleReportAttachment)
	mux.HandleFunc("POST /reports/{id}/status", s.handleReportStatus)
	mux.HandleFunc("POST /reports/{id}/referral", s.handleReportReferral)
	mux.HandleFunc("POST /reports/{id}/reporter-update", s.handleReporterUpdate)
	mux.HandleFunc("POST /reports/{id}/contact", s.handleReportContact)
	mux.HandleFunc("POST /reports/{id}/action/begin", s.handleActionBegin)
	mux.HandleFunc("POST /reports/{id}/action/finish", s.handleActionFinish)
	mux.HandleFunc("GET /fingerprints", s.handleFingerprints)
	mux.HandleFunc("POST /fingerprints/add", s.handleFingerprintAdd)
	mux.HandleFunc("POST /fingerprints/import", s.handleFingerprintImport)
	mux.HandleFunc("POST /fingerprints/{id}/remove", s.handleFingerprintRemove)
	mux.HandleFunc("GET /mail", s.handleMailList)
	mux.HandleFunc("POST /mail/sync", s.handleMailSync)
	mux.HandleFunc("GET /mail/{id}", s.handleMail)
	mux.HandleFunc("POST /mail/{id}/status", s.handleMailStatus)
	mux.HandleFunc("POST /mail/{id}/reply", s.handleMailReply)
	mux.HandleFunc("GET /mail/{id}/files/{file}", s.handleMailFile)
	mux.HandleFunc("GET /appeals", s.handleAppeals)
	mux.HandleFunc("POST /appeals/{id}/action/begin", s.handleAppealBegin)
	mux.HandleFunc("POST /appeals/{id}/action/finish", s.handleAppealFinish)
	return s.secureHeaders(s.requireIdentity(mux))
}

func (s *Server) secureHeaders(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		h := w.Header()
		h.Set("Content-Security-Policy", "default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self'; media-src 'self'; "+
			"connect-src 'self'; form-action 'self'; frame-ancestors 'none'; base-uri 'none'")
		h.Set("X-Content-Type-Options", "nosniff")
		// Not no-referrer: with it, browsers send "Origin: null" on form
		// posts, which requireIdentity refuses. same-origin still sends no
		// referrer to any other site.
		h.Set("Referrer-Policy", "same-origin")
		h.Set("Cache-Control", "no-store")
		h.Set("Cross-Origin-Opener-Policy", "same-origin")
		h.Set("Cross-Origin-Resource-Policy", "same-origin")
		h.Set("Permissions-Policy", "camera=(), microphone=(), geolocation=(), publickey-credentials-get=(self), publickey-credentials-create=(self)")
		h.Set("X-Robots-Tag", "noindex, nofollow")
		if s.secure {
			h.Set("Strict-Transport-Security", "max-age=31536000")
		}
		r.Body = http.MaxBytesReader(w, r.Body, maxJSONBody)
		next.ServeHTTP(w, r)
	})
}

// requireIdentity: every request needs a valid Access identity, and a POST
// must come from the panel's own pages.
func (s *Server) requireIdentity(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		email, err := s.identity.Email(r)
		if err != nil {
			http.Error(w, "Forbidden", http.StatusForbidden)
			return
		}
		if r.Method != http.MethodGet && r.Method != http.MethodHead && r.Header.Get("Origin") != s.origin {
			http.Error(w, "Forbidden", http.StatusForbidden)
			return
		}
		next.ServeHTTP(w, r.WithContext(context.WithValue(r.Context(), ctxKey{}, email)))
	})
}

func emailFrom(r *http.Request) string { e, _ := r.Context().Value(ctxKey{}).(string); return e }

func (s *Server) cookieName(base string) string {
	if s.secure {
		return "__Host-" + base
	}
	return base
}

func (s *Server) setCookie(w http.ResponseWriter, base, value string, maxAge time.Duration) {
	http.SetCookie(w, &http.Cookie{
		Name: s.cookieName(base), Value: value, Path: "/",
		Secure: s.secure, HttpOnly: true, SameSite: http.SameSiteStrictMode,
		MaxAge: int(maxAge / time.Second),
	})
}

func (s *Server) clearCookie(w http.ResponseWriter, base string) {
	http.SetCookie(w, &http.Cookie{
		Name: s.cookieName(base), Value: "", Path: "/",
		Secure: s.secure, HttpOnly: true, SameSite: http.SameSiteStrictMode, MaxAge: -1,
	})
}

func (s *Server) cookie(r *http.Request, base string) string {
	c, err := r.Cookie(s.cookieName(base))
	if err != nil {
		return ""
	}
	return c.Value
}

func (s *Server) currentSession(r *http.Request, touch bool) *session {
	return s.sessions.get(s.cookie(r, "relayadmin"), emailFrom(r), touch)
}

func (s *Server) render(w http.ResponseWriter, name string, data any) {
	var buf bytes.Buffer
	if err := s.pages.ExecuteTemplate(&buf, name, data); err != nil {
		slog.Error("admin: render", "page", name, "err", err)
		http.Error(w, "Internal error", http.StatusInternalServerError)
		return
	}
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	_, _ = buf.WriteTo(w)
}

func writeJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(v)
}

func jsonError(w http.ResponseWriter, status int, msg string) {
	writeJSON(w, status, map[string]string{"error": msg})
}

func isJSON(r *http.Request) bool {
	return strings.HasPrefix(r.Header.Get("Content-Type"), "application/json")
}

// audit writes to the audit log. Callers that grant access fail closed when
// it can't be written.
func (s *Server) audit(ctx context.Context, actor, action, target, detail string) error {
	if err := s.store.Audit(ctx, actor, action, target, detail); err != nil {
		slog.Error("admin: audit write failed", "action", action, "err", err)
		return err
	}
	return nil
}

// MARK: - Sign-in

// adminUser is one admin as WebAuthn sees them.
type adminUser struct {
	handle []byte
	email  string
	creds  []webauthn.Credential
}

func (u *adminUser) WebAuthnID() []byte                         { return u.handle }
func (u *adminUser) WebAuthnName() string                       { return u.email }
func (u *adminUser) WebAuthnDisplayName() string                { return u.email }
func (u *adminUser) WebAuthnCredentials() []webauthn.Credential { return u.creds }

func (s *Server) handleLoginPage(w http.ResponseWriter, r *http.Request) {
	if s.currentSession(r, true) != nil {
		http.Redirect(w, r, "/", http.StatusSeeOther)
		return
	}
	locked, until := s.sessions.locked(emailFrom(r))
	s.render(w, "login.html", map[string]any{"Email": emailFrom(r), "Locked": locked, "Until": until})
}

func (s *Server) handleLoginBegin(w http.ResponseWriter, r *http.Request) {
	if !isJSON(r) {
		jsonError(w, http.StatusUnsupportedMediaType, "expected JSON")
		return
	}
	email := emailFrom(r)
	if locked, _ := s.sessions.locked(email); locked {
		jsonError(w, http.StatusTooManyRequests, "Sign-in is locked for a while after too many failures.")
		return
	}
	assertion, sd, err := s.wa.BeginDiscoverableLogin(webauthn.WithUserVerification(protocol.VerificationRequired))
	if err != nil {
		jsonError(w, http.StatusInternalServerError, "Couldn't start sign-in.")
		return
	}
	id := s.sessions.putCeremony(&ceremony{data: *sd, email: email})
	s.setCookie(w, "relayadmin-ceremony", id, ceremonyTTL)
	writeJSON(w, http.StatusOK, assertion.Response)
}

func (s *Server) handleLoginFinish(w http.ResponseWriter, r *http.Request) {
	if !isJSON(r) {
		jsonError(w, http.StatusUnsupportedMediaType, "expected JSON")
		return
	}
	email := emailFrom(r)
	ctx := r.Context()
	c := s.sessions.takeCeremony(s.cookie(r, "relayadmin-ceremony"))
	s.clearCookie(w, "relayadmin-ceremony")
	if locked, _ := s.sessions.locked(email); locked {
		jsonError(w, http.StatusTooManyRequests, "Sign-in is locked for a while after too many failures.")
		return
	}
	fail := func(why string) {
		_ = s.audit(ctx, email, ActionSignInFailed, "", why)
		if s.sessions.fail(email) {
			_ = s.audit(ctx, email, ActionSignInLocked, "", fmt.Sprintf("%d failures", maxFailures))
		}
		jsonError(w, http.StatusUnauthorized, "That passkey didn't sign you in.")
	}
	if c == nil || c.email != email {
		fail("no sign-in in progress")
		return
	}
	parsed, err := protocol.ParseCredentialRequestResponseBody(r.Body)
	if err != nil {
		fail("malformed response")
		return
	}
	var found *Passkey
	handler := func(rawID, userHandle []byte) (webauthn.User, error) {
		p, err := s.store.Passkey(ctx, rawID)
		if err != nil {
			return nil, err
		}
		if !bytes.Equal(p.UserHandle, userHandle) {
			return nil, errors.New("user handle mismatch")
		}
		found = p
		return &adminUser{handle: p.UserHandle, email: p.Email, creds: []webauthn.Credential{p.Credential}}, nil
	}
	cred, err := s.wa.ValidateDiscoverableLogin(handler, c.data, parsed)
	if err != nil || found == nil {
		fail("passkey not accepted")
		return
	}
	// Both layers must name the same person.
	if found.Email != email {
		fail("passkey belongs to another admin")
		return
	}
	if cred.Authenticator.CloneWarning {
		fail("signature counter went backwards (possible cloned key): " + found.Name)
		return
	}
	if err := s.store.PasskeyUsed(ctx, found.CredentialID, *cred); err != nil {
		jsonError(w, http.StatusInternalServerError, "Couldn't sign in.")
		return
	}
	if s.audit(ctx, email, ActionSignIn, "", "passkey "+found.Name) != nil {
		jsonError(w, http.StatusInternalServerError, "Couldn't write the audit log, so sign-in is refused.")
		return
	}
	s.sessions.succeeded(email)
	s.setCookie(w, "relayadmin", s.sessions.create(email, found.Name), sessionMaxAge)
	writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
}

func (s *Server) handleLogout(w http.ResponseWriter, r *http.Request) {
	sess := s.currentSession(r, false)
	if sess == nil {
		http.Redirect(w, r, "/login", http.StatusSeeOther)
		return
	}
	if err := r.ParseForm(); err != nil || !csrfMatches(sess.csrf, r.PostForm.Get("csrf")) {
		http.Error(w, "Forbidden", http.StatusForbidden)
		return
	}
	s.sessions.end(s.cookie(r, "relayadmin"))
	s.clearCookie(w, "relayadmin")
	_ = s.audit(r.Context(), sess.email, ActionSignOut, "", "")
	http.Redirect(w, r, "/login", http.StatusSeeOther)
}

// MARK: - Enrolment

func (s *Server) handleEnrollPage(w http.ResponseWriter, r *http.Request) {
	s.render(w, "enroll.html", map[string]any{"Email": emailFrom(r)})
}

type enrollBeginRequest struct {
	Token string `json:"token"`
}

func (s *Server) handleEnrollBegin(w http.ResponseWriter, r *http.Request) {
	if !isJSON(r) {
		jsonError(w, http.StatusUnsupportedMediaType, "expected JSON")
		return
	}
	ctx := r.Context()
	email := emailFrom(r)
	var req enrollBeginRequest
	if json.NewDecoder(r.Body).Decode(&req) != nil || req.Token == "" {
		jsonError(w, http.StatusBadRequest, "This page needs the link from relayadmin enroll.")
		return
	}
	token := []byte(req.Token)
	t, err := s.store.EnrollToken(ctx, token)
	if err != nil || t.ExpiresAt <= s.now().UnixMilli() {
		_ = s.audit(ctx, email, ActionEnrollFailed, "", "link unknown, used or expired")
		jsonError(w, http.StatusBadRequest, "This link is used or expired. Make a new one with relayadmin enroll.")
		return
	}
	if t.Email != email {
		_ = s.audit(ctx, email, ActionEnrollFailed, "", "link made for another admin")
		jsonError(w, http.StatusForbidden, "This link was made for another admin.")
		return
	}
	existing, err := s.store.Passkeys(ctx, email)
	if err != nil {
		jsonError(w, http.StatusInternalServerError, "Couldn't start.")
		return
	}
	user := &adminUser{email: email}
	if len(existing) > 0 {
		user.handle = existing[0].UserHandle
	} else {
		user.handle = make([]byte, 32)
		if _, err := rand.Read(user.handle); err != nil {
			jsonError(w, http.StatusInternalServerError, "Couldn't start.")
			return
		}
	}
	exclude := make([]protocol.CredentialDescriptor, 0, len(existing))
	for _, p := range existing {
		user.creds = append(user.creds, p.Credential)
		exclude = append(exclude, protocol.CredentialDescriptor{Type: protocol.PublicKeyCredentialType, CredentialID: p.CredentialID})
	}
	creation, sd, err := s.wa.BeginRegistration(user,
		webauthn.WithAuthenticatorSelection(protocol.AuthenticatorSelection{
			ResidentKey:      protocol.ResidentKeyRequirementRequired,
			UserVerification: protocol.VerificationRequired,
		}),
		webauthn.WithConveyancePreference(protocol.PreferNoAttestation),
		webauthn.WithExclusions(exclude))
	if err != nil {
		jsonError(w, http.StatusInternalServerError, "Couldn't start.")
		return
	}
	id := s.sessions.putCeremony(&ceremony{data: *sd, email: email, token: token, name: t.Name})
	s.setCookie(w, "relayadmin-ceremony", id, ceremonyTTL)
	writeJSON(w, http.StatusOK, creation.Response)
}

func (s *Server) handleEnrollFinish(w http.ResponseWriter, r *http.Request) {
	if !isJSON(r) {
		jsonError(w, http.StatusUnsupportedMediaType, "expected JSON")
		return
	}
	ctx := r.Context()
	email := emailFrom(r)
	c := s.sessions.takeCeremony(s.cookie(r, "relayadmin-ceremony"))
	s.clearCookie(w, "relayadmin-ceremony")
	if c == nil || c.email != email || c.token == nil {
		jsonError(w, http.StatusBadRequest, "That took too long. Reload the link and try again.")
		return
	}
	parsed, err := protocol.ParseCredentialCreationResponseBody(r.Body)
	if err != nil {
		jsonError(w, http.StatusBadRequest, "The passkey's answer couldn't be read.")
		return
	}
	cred, err := s.wa.CreateCredential(&adminUser{handle: c.data.UserID, email: email}, c.data, parsed)
	if err != nil {
		_ = s.audit(ctx, email, ActionEnrollFailed, "", "passkey not accepted")
		jsonError(w, http.StatusBadRequest, "The passkey wasn't accepted.")
		return
	}
	p := Passkey{
		CredentialID: cred.ID, Email: email, UserHandle: c.data.UserID,
		Credential: *cred, Name: c.name, CreatedAt: s.now().UnixMilli(),
	}
	if err := s.store.Enroll(ctx, c.token, p); err != nil {
		jsonError(w, http.StatusBadRequest, "This link is used or expired. Make a new one with relayadmin enroll.")
		return
	}
	_ = s.audit(ctx, email, ActionEnrolled, "", "passkey "+c.name)
	writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
}
