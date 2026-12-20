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
	// Block some of the account's devices and leave the account alone.
	"block_devices":   ActionDevicesBlocked,
	"unblock_devices": ActionDevicesUnblocked,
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
		// Deleting would free the phone, email and number for a new
		// account; for these reasons only a ban is offered.
		// ("Delete now" on a ban under way is fine: they're blocked already.)
		return !banOnlyReason(rep.Reason) || rep.ReportedBanPendingAt != 0
	case "ban", "block_devices", "unblock_devices":
		return rep.ReportedBanPendingAt == 0
	}
	return false
}

// banOnlyReason: a report reason whose account can be banned but not just
// deleted. Suspending for one of these blocks the account's devices too
// (relayd's blocksDevicesOnSuspend).
func banOnlyReason(reason string) bool {
	return reason == "child_safety" || reason == "terrorism"
}

// BanOnly is banOnlyReason for the report page.
func (r *Report) BanOnly() bool { return banOnlyReason(r.Reason) }

type actionBeginRequest struct {
	Action  string   `json:"action"`
	Reason  string   `json:"reason"`
	CSRF    string   `json:"csrf"`
	Devices []uint32 `json:"devices,omitempty"`
}

// beginRequest reads a begin request: a session, its CSRF token and a
// reason. nil = answered.
func (s *Server) beginRequest(w http.ResponseWriter, r *http.Request) (*session, *actionBeginRequest, string) {
	if !isJSON(r) {
		jsonError(w, http.StatusUnsupportedMediaType, "expected JSON")
		return nil, nil, ""
	}
	sess := s.currentSession(r, true)
	if sess == nil {
		jsonError(w, http.StatusUnauthorized, "Your session ended. Sign in again.")
		return nil, nil, ""
	}
	var req actionBeginRequest
	if json.NewDecoder(r.Body).Decode(&req) != nil || !csrfMatches(sess.csrf, req.CSRF) {
		jsonError(w, http.StatusForbidden, "Forbidden")
		return nil, nil, ""
	}
	if s.accounts == nil {
		jsonError(w, http.StatusServiceUnavailable, "Actions are turned off.")
		return nil, nil, ""
	}
	if locked, _ := s.sessions.locked(sess.email); locked {
		jsonError(w, http.StatusTooManyRequests, "Passkey checks are locked for a while after too many failures.")
		return nil, nil, ""
	}
	reason := strings.TrimSpace(req.Reason)
	if reason == "" {
		jsonError(w, http.StatusBadRequest, "Write a reason first. It goes in the audit log.")
		return nil, nil, ""
	}
	if utf8.RuneCountInString(reason) > maxActionReason {
		jsonError(w, http.StatusBadRequest, fmt.Sprintf("Keep the reason under %d characters.", maxActionReason))
		return nil, nil, ""
	}
	return sess, &req, reason
}

// startTap answers with passkey options for a tap bound to pa.
func (s *Server) startTap(w http.ResponseWriter, ctx context.Context, sess *session, pa *pendingAction) {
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
	pa.csrf = sess.csrf
	id := s.sessions.putCeremony(&ceremony{data: *sd, email: sess.email, action: pa})
	s.setCookie(w, "relayadmin-action", id, ceremonyTTL)
	writeJSON(w, http.StatusOK, assertion.Response)
}

// handleActionBegin checks the request and returns passkey options for a
// tap that authorizes exactly this action.
func (s *Server) handleActionBegin(w http.ResponseWriter, r *http.Request) {
	sess, req, reason := s.beginRequest(w, r)
	if sess == nil {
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
	var devices []uint32
	if deviceAction(req.Action) {
		if devices, ok = s.chosenDevices(w, ctx, rep.ReportedAccount, req.Devices, req.Action == "unblock_devices"); !ok {
			return
		}
	}
	s.startTap(w, ctx, sess, &pendingAction{report: rep.ID, account: rep.ReportedAccount, action: req.Action, reason: reason, devices: devices})
}

// checkTap checks the passkey answer against the pending action for the
// path's id. On success the tap is spent and the caller may act.
func (s *Server) checkTap(w http.ResponseWriter, r *http.Request, ctx context.Context, isFor func(*pendingAction) bool) (*session, *pendingAction, *Passkey) {
	if !isJSON(r) {
		jsonError(w, http.StatusUnsupportedMediaType, "expected JSON")
		return nil, nil, nil
	}
	c := s.sessions.takeCeremony(s.cookie(r, "relayadmin-action"))
	s.clearCookie(w, "relayadmin-action")
	sess := s.currentSession(r, true)
	if sess == nil {
		jsonError(w, http.StatusUnauthorized, "Your session ended. Sign in again.")
		return nil, nil, nil
	}
	email := sess.email
	if c == nil || c.action == nil || c.email != email || !csrfMatches(c.action.csrf, sess.csrf) || !isFor(c.action) {
		jsonError(w, http.StatusBadRequest, "That took too long. Try again.")
		return nil, nil, nil
	}
	if locked, _ := s.sessions.locked(email); locked {
		jsonError(w, http.StatusTooManyRequests, "Passkey checks are locked for a while after too many failures.")
		return nil, nil, nil
	}
	a := c.action
	target := a.account
	if target == "" {
		target = a.appeal
	}
	fail := func(why string) {
		_ = s.audit(ctx, email, ActionSignInFailed, target, "passkey check for "+a.action+": "+why)
		if s.sessions.fail(email) {
			_ = s.audit(ctx, email, ActionSignInLocked, "", fmt.Sprintf("%d failures", maxFailures))
		}
		jsonError(w, http.StatusUnauthorized, "That passkey wasn't accepted, so nothing was done.")
	}
	parsed, err := protocol.ParseCredentialRequestResponseBody(r.Body)
	if err != nil {
		fail("malformed response")
		return nil, nil, nil
	}
	user, err := s.adminUserFor(ctx, email)
	if err != nil {
		jsonError(w, http.StatusInternalServerError, "Couldn't check the passkey.")
		return nil, nil, nil
	}
	cred, err := s.wa.ValidateLogin(user, c.data, parsed)
	if err != nil {
		fail("passkey not accepted")
		return nil, nil, nil
	}
	p, err := s.store.Passkey(ctx, cred.ID)
	if err != nil || p.Email != email {
		fail("passkey not found")
		return nil, nil, nil
	}
	if cred.Authenticator.CloneWarning {
		fail("signature counter went backwards (possible cloned key): " + p.Name)
		return nil, nil, nil
	}
	if err := s.store.PasskeyUsed(ctx, p.CredentialID, *cred); err != nil {
		jsonError(w, http.StatusInternalServerError, "Couldn't check the passkey.")
		return nil, nil, nil
	}
	s.sessions.succeeded(email)
	return sess, a, p
}

// handleActionFinish checks the tap, writes the audit entry, then asks relayd.
func (s *Server) handleActionFinish(w http.ResponseWriter, r *http.Request) {
	ctx, cancel := context.WithTimeout(r.Context(), 30*time.Second)
	defer cancel()
	sess, a, p := s.checkTap(w, r, ctx, func(a *pendingAction) bool { return a.report != "" && a.report == r.PathValue("id") })
	if sess == nil {
		return
	}
	email := sess.email

	// The account may have changed since the page was drawn.
	rep, err := s.store.Report(ctx, a.report)
	if err != nil || rep.ReportedAccount != a.account || !actionAllowed(rep, a.action) {
		jsonError(w, http.StatusConflict, "That doesn't apply to this account any more. Nothing was done.")
		return
	}
	label := accountLabel(rep.ReportedUsername, rep.ReportedAccount)
	if deviceAction(a.action) {
		if _, ok := s.chosenDevices(w, ctx, a.account, a.devices, a.action == "unblock_devices"); !ok {
			return
		}
		label += ", devices " + deviceList(a.devices)
	}
	if s.audit(ctx, email, actionAudit[a.action], a.account,
		fmt.Sprintf("%s, report %s, passkey %s: %s", label, rep.ID, p.Name, a.reason)) != nil {
		jsonError(w, http.StatusInternalServerError, "The audit log couldn't be written, so nothing was done.")
		return
	}
	var note string
	switch a.action {
	case "block_devices":
		note, err = s.accounts.BlockDevices(ctx, a.account, a.devices, rep.Reason)
	case "unblock_devices":
		note, err = s.accounts.UnblockDevices(ctx, a.account, a.devices)
	default:
		// The report's reason is what the person is told they broke.
		note, err = s.accounts.AccountAction(ctx, a.account, a.action, rep.Reason)
	}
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

func deviceAction(action string) bool {
	return action == "block_devices" || action == "unblock_devices"
}

// chosenDevices checks the chosen devices belong to the account and are
// blocked (wantBlocked) or not. Answers itself when not.
func (s *Server) chosenDevices(w http.ResponseWriter, ctx context.Context, accountID string, chosen []uint32, wantBlocked bool) ([]uint32, bool) {
	if len(chosen) == 0 {
		jsonError(w, http.StatusBadRequest, "Choose at least one device.")
		return nil, false
	}
	devices, err := s.store.ReportDevices(ctx, accountID)
	if err != nil {
		jsonError(w, http.StatusInternalServerError, "Couldn't read the account's devices.")
		return nil, false
	}
	open := map[uint32]bool{}
	for _, d := range devices {
		open[d.DeviceID] = d.Blocked() == wantBlocked
	}
	seen := map[uint32]bool{}
	var out []uint32
	for _, id := range chosen {
		if !open[id] {
			jsonError(w, http.StatusConflict, "That device is gone or has changed. Reload the page.")
			return nil, false
		}
		if !seen[id] {
			seen[id] = true
			out = append(out, id)
		}
	}
	return out, true
}

func deviceList(ids []uint32) string {
	parts := make([]string, len(ids))
	for i, id := range ids {
		parts[i] = fmt.Sprint(id)
	}
	return strings.Join(parts, ", ")
}
