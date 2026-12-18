package admin

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/go-webauthn/webauthn/protocol"
	"github.com/go-webauthn/webauthn/webauthn"
)

// Stage 3 (docs/ADMIN_PANEL.md): suspending, unsuspending and deleting the
// account a report is about. Only a report's reported account can be acted
// on. Each action needs a typed reason and its own passkey tap, bound to
// that one action; the audit entry is written after the tap and before
// relayd is asked, and no entry means no action.

const maxActionReason = 500

var actionAudit = map[string]string{
	"suspend":   ActionAccountSuspended,
	"unsuspend": ActionAccountUnsuspended,
	"delete":    ActionAccountDeleted,
	"ban":       ActionAccountBanned,
}

// actionAllowed is whether action makes sense for the report's account now.
func actionAllowed(rep *Report, action string) bool {
	if rep.ReportedDeleted() {
		return false
	}
	switch action {
	case "suspend":
		return rep.ReportedSuspendedAt == 0
	case "unsuspend":
		return rep.ReportedSuspendedAt != 0
	case "delete":
		return true
	case "ban":
		return rep.ReportedBanPendingAt == 0
	}
	return false
}

type actionBeginRequest struct {
	Action string `json:"action"`
	Reason string `json:"reason"`
	CSRF   string `json:"csrf"`
}

// handleActionBegin checks the request and returns passkey options for a
// tap that authorizes exactly this action.
func (s *Server) handleActionBegin(w http.ResponseWriter, r *http.Request) {
	if !isJSON(r) {
		jsonError(w, http.StatusUnsupportedMediaType, "expected JSON")
		return
	}
	sess := s.currentSession(r, true)
	if sess == nil {
		jsonError(w, http.StatusUnauthorized, "Your session ended. Sign in again.")
		return
	}
	var req actionBeginRequest
	if json.NewDecoder(r.Body).Decode(&req) != nil || !csrfMatches(sess.csrf, req.CSRF) {
		jsonError(w, http.StatusForbidden, "Forbidden")
		return
	}
	if s.accounts == nil {
		jsonError(w, http.StatusServiceUnavailable, "Account actions are turned off.")
		return
	}
	if locked, _ := s.sessions.locked(sess.email); locked {
		jsonError(w, http.StatusTooManyRequests, "Passkey checks are locked for a while after too many failures.")
		return
	}
	reason := strings.TrimSpace(req.Reason)
	if reason == "" {
		jsonError(w, http.StatusBadRequest, "Write a reason first. It goes in the audit log.")
		return
	}
	if utf8.RuneCountInString(reason) > maxActionReason {
		jsonError(w, http.StatusBadRequest, fmt.Sprintf("Keep the reason under %d characters.", maxActionReason))
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 5*time.Second)
	defer cancel()
	rep, ok := s.actionReport(w, r, ctx)
	if !ok {
		return
	}
	if _, known := actionAudit[req.Action]; !known || !actionAllowed(rep, req.Action) {
		jsonError(w, http.StatusConflict, "That doesn't apply to this account any more. Reload the page.")
		return
	}
	user, err := s.adminUserFor(ctx, sess.email)
	if err != nil {
		jsonError(w, http.StatusInternalServerError, "Couldn't start the passkey check.")
		return
	}
	assertion, sd, err := s.wa.BeginLogin(user, webauthn.WithUserVerification(protocol.VerificationRequired))
	if err != nil {
		jsonError(w, http.StatusInternalServerError, "Couldn't start the passkey check.")
		return
	}
	id := s.sessions.putCeremony(&ceremony{data: *sd, email: sess.email, action: &pendingAction{
		report: rep.ID, account: rep.ReportedAccount, action: req.Action, reason: reason, csrf: sess.csrf,
	}})
	s.setCookie(w, "relayadmin-action", id, ceremonyTTL)
	writeJSON(w, http.StatusOK, assertion.Response)
}

// handleActionFinish checks the tap, writes the audit entry, then asks relayd.
func (s *Server) handleActionFinish(w http.ResponseWriter, r *http.Request) {
	if !isJSON(r) {
		jsonError(w, http.StatusUnsupportedMediaType, "expected JSON")
		return
	}
	c := s.sessions.takeCeremony(s.cookie(r, "relayadmin-action"))
	s.clearCookie(w, "relayadmin-action")
	sess := s.currentSession(r, true)
	if sess == nil {
		jsonError(w, http.StatusUnauthorized, "Your session ended. Sign in again.")
		return
	}
	email := sess.email
	ctx, cancel := context.WithTimeout(r.Context(), 30*time.Second)
	defer cancel()
	if c == nil || c.action == nil || c.email != email || !csrfMatches(c.action.csrf, sess.csrf) ||
		c.action.report != r.PathValue("id") {
		jsonError(w, http.StatusBadRequest, "That took too long. Try again.")
		return
	}
	if locked, _ := s.sessions.locked(email); locked {
		jsonError(w, http.StatusTooManyRequests, "Passkey checks are locked for a while after too many failures.")
		return
	}
	a := c.action
	fail := func(why string) {
		_ = s.audit(ctx, email, ActionSignInFailed, a.account, "passkey check for "+a.action+": "+why)
		if s.sessions.fail(email) {
			_ = s.audit(ctx, email, ActionSignInLocked, "", fmt.Sprintf("%d failures", maxFailures))
		}
		jsonError(w, http.StatusUnauthorized, "That passkey wasn't accepted, so nothing was done.")
	}
	parsed, err := protocol.ParseCredentialRequestResponseBody(r.Body)
	if err != nil {
		fail("malformed response")
		return
	}
	user, err := s.adminUserFor(ctx, email)
	if err != nil {
		jsonError(w, http.StatusInternalServerError, "Couldn't check the passkey.")
		return
	}
	cred, err := s.wa.ValidateLogin(user, c.data, parsed)
	if err != nil {
		fail("passkey not accepted")
		return
	}
	p, err := s.store.Passkey(ctx, cred.ID)
	if err != nil || p.Email != email {
		fail("passkey not found")
		return
	}
	if cred.Authenticator.CloneWarning {
		fail("signature counter went backwards (possible cloned key): " + p.Name)
		return
	}
	if err := s.store.PasskeyUsed(ctx, p.CredentialID, *cred); err != nil {
		jsonError(w, http.StatusInternalServerError, "Couldn't check the passkey.")
		return
	}
	s.sessions.succeeded(email)

	// The account may have changed since the page was drawn.
	rep, err := s.store.Report(ctx, a.report)
	if err != nil || rep.ReportedAccount != a.account || !actionAllowed(rep, a.action) {
		jsonError(w, http.StatusConflict, "That doesn't apply to this account any more. Nothing was done.")
		return
	}
	label := accountLabel(rep.ReportedUsername, rep.ReportedAccount)
	if s.audit(ctx, email, actionAudit[a.action], a.account,
		fmt.Sprintf("%s, report %s, passkey %s: %s", label, rep.ID, p.Name, a.reason)) != nil {
		jsonError(w, http.StatusInternalServerError, "The audit log couldn't be written, so nothing was done.")
		return
	}
	note, err := s.accounts.AccountAction(ctx, a.account, a.action)
	if err != nil {
		detail := a.action + ": " + err.Error()
		msg := "relayd didn't carry it out. The audit log records the attempt."
		if errors.Is(err, errNotFound) {
			detail, msg = a.action+": no such account", "That account no longer exists."
		}
		_ = s.audit(context.WithoutCancel(ctx), email, ActionAccountFailed, a.account, detail)
		jsonError(w, http.StatusBadGateway, msg)
		return
	}
	if note != "" {
		_ = s.audit(context.WithoutCancel(ctx), email, ActionAccountBanResult, a.account, note)
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "note": note})
}

// actionReport loads the report in the path for a JSON request.
func (s *Server) actionReport(w http.ResponseWriter, r *http.Request, ctx context.Context) (*Report, bool) {
	id := r.PathValue("id")
	if !reportIDPattern.MatchString(id) {
		jsonError(w, http.StatusNotFound, "No such report.")
		return nil, false
	}
	rep, err := s.store.Report(ctx, id)
	if errors.Is(err, errNotFound) {
		jsonError(w, http.StatusNotFound, "No such report.")
		return nil, false
	}
	if err != nil {
		jsonError(w, http.StatusInternalServerError, "Couldn't read the report.")
		return nil, false
	}
	return rep, true
}

// adminUserFor is the admin with all their passkeys, for a non-discoverable
// passkey check.
func (s *Server) adminUserFor(ctx context.Context, email string) (*adminUser, error) {
	keys, err := s.store.Passkeys(ctx, email)
	if err != nil {
		return nil, err
	}
	if len(keys) == 0 {
		return nil, errors.New("no passkeys")
	}
	u := &adminUser{handle: keys[0].UserHandle, email: email}
	for _, k := range keys {
		u.creds = append(u.creds, k.Credential)
	}
	return u, nil
}
