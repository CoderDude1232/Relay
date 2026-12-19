package api

// Account actions for relayadmin (docs/ADMIN_PANEL.md, stage 3), served
// only on the admin socket. The panel writes its audit entry and checks a
// passkey before it calls these; relayd just carries them out.

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"net/http"
	"regexp"
	"time"

	"github.com/relayapp/relay-server/internal/store"
)

// errAccountSuspended is the error body a suspended account gets.
const errAccountSuspended = "account suspended"

// allowedWhileSuspended are the routes a suspended account can still use:
// deleting itself (with the step-up it may need), signing a device out, and
// a new device's first auth-key upload so it can sign those requests.
var allowedWhileSuspended = map[string]bool{
	"DELETE /v1/accounts/me":                         true,
	"POST /v1/accounts/me/two-step/challenge":        true,
	"POST /v1/accounts/me/two-step/verify":           true,
	"POST /v1/accounts/me/account-password/evaluate": true,
	"DELETE /v1/devices/{id}":                        true,
	"PUT /v1/devices/auth-key":                       true,
}

// refuseSuspended answers 403 "account suspended" (true) when dev's account
// is suspended and the route isn't one it may still use.
func (s *Server) refuseSuspended(w http.ResponseWriter, r *http.Request, dev *store.Device) bool {
	if !dev.Suspended || allowedWhileSuspended[r.Pattern] {
		return false
	}
	restrictedError(w, errAccountSuspended, dev.RestrictionRule)
	return true
}

// restrictedError is a 403 for a suspended account or refused device, with
// the rule it broke when one was recorded, so the app can say why.
func restrictedError(w http.ResponseWriter, msg, rule string) {
	if rule == "" {
		httpError(w, http.StatusForbidden, msg)
		return
	}
	writeJSON(w, http.StatusForbidden, map[string]string{"error": msg, "rule": rule})
}

// adminRule reads the optional {"rule": "..."} body of an admin action: a
// report reason, or "" if missing or unknown.
func adminRule(r *http.Request) string {
	var req struct {
		Rule string `json:"rule"`
	}
	if r.Body == nil || json.NewDecoder(io.LimitReader(r.Body, 1<<12)).Decode(&req) != nil || !validReportReasons[req.Rule] {
		return ""
	}
	return req.Rule
}

var adminAccountIDPattern = regexp.MustCompile(`^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$`)

func (s *Server) mountAdminAccountRoutes(mux *http.ServeMux) {
	mux.HandleFunc("POST /accounts/{id}/suspend", s.adminAccountRule(func(ctx context.Context, id, rule string) error {
		if err := s.store.SetAccountSuspended(id, time.Now().UnixMilli()); err != nil {
			return err
		}
		if err := s.store.SetRestrictionRule(id, rule); err != nil {
			return err
		}
		s.hub.DisconnectAccount(id, errAccountSuspended)
		return nil
	}))
	mux.HandleFunc("POST /accounts/{id}/unsuspend", s.adminAccount(func(ctx context.Context, id string) error {
		return s.store.SetAccountSuspended(id, 0)
	}))
	mux.HandleFunc("POST /accounts/{id}/delete", s.adminAccount(s.deleteAccountData))
	mux.HandleFunc("POST /accounts/{id}/ban", s.handleAdminBan)
	mux.HandleFunc("POST /accounts/{id}/block-devices", s.handleAdminBlockDevices)
	mux.HandleFunc("POST /accounts/{id}/unblock-devices", s.handleAdminUnblockDevices)
	mux.HandleFunc("POST /appeals/{id}/approve", s.handleAdminAppeal(true))
	mux.HandleFunc("POST /appeals/{id}/decline", s.handleAdminAppeal(false))
}

// adminAccountRule is adminAccount for an action that names the rule broken.
func (s *Server) adminAccountRule(act func(ctx context.Context, id, rule string) error) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		rule := adminRule(r)
		s.adminAccount(func(ctx context.Context, id string) error { return act(ctx, id, rule) })(w, r)
	}
}

func (s *Server) adminAccount(act func(ctx context.Context, id string) error) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		id := r.PathValue("id")
		if !adminAccountIDPattern.MatchString(id) {
			httpError(w, http.StatusBadRequest, "bad account id")
			return
		}
		err := act(r.Context(), id)
		switch {
		case errors.Is(err, store.ErrNotFound), errors.Is(err, store.ErrAccountNotFound):
			httpError(w, http.StatusNotFound, "no such account")
		case err != nil:
			slog.Error("admin socket: account action failed", "path", r.Pattern, "err", err)
			httpError(w, http.StatusInternalServerError, "failed")
		default:
			w.WriteHeader(http.StatusNoContent)
		}
	}
}
