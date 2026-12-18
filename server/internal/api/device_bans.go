package api

// Device bans (docs/ADMIN_PANEL.md, stage 3b). The app sends a DeviceCheck
// token in the Relay-Device-Check header on sign-up and sign-in requests and
// now and then on authenticated ones. A device whose bit0 is set can't sign
// up or in, or use an account it's already signed in to. When an admin bans
// an account, each of its devices is marked with the newest token it sent,
// or on its next request that carries one; once all are marked the account
// is deleted.

import (
	"context"
	"encoding/json"
	"errors"
	"log/slog"
	"net/http"
	"strings"
	"time"

	"github.com/relayapp/relay-server/internal/devicecheck"
	"github.com/relayapp/relay-server/internal/privlog"
	"github.com/relayapp/relay-server/internal/store"
)

const (
	deviceCheckHeader = "Relay-Device-Check"
	// errDeviceNotAllowed is what a banned device gets.
	errDeviceNotAllowed = "device not allowed"
	// errNotAllowed is what a banned email, phone number or identity gets.
	errNotAllowed      = "not allowed"
	deviceCheckTimeout = 4 * time.Second
)

// DeviceChecker is devicecheck.Client, or a fake in tests.
type DeviceChecker interface {
	Banned(ctx context.Context, token string) (bool, error)
	SetBanned(ctx context.Context, token string, banned bool) error
}

// SetDeviceCheck turns on device bans. With require, sign-up and sign-in
// requests without a readable token are refused; turn it on only once every
// build in use sends one.
func (s *Server) SetDeviceCheck(c DeviceChecker, require bool) {
	s.deviceCheck, s.requireDeviceCheck = c, require
}

func deviceToken(r *http.Request) string {
	t := strings.TrimSpace(r.Header.Get(deviceCheckHeader))
	if len(t) > devicecheck.MaxTokenLen {
		return ""
	}
	return t
}

// deviceGate refuses sign-up and sign-in from a banned device. If Apple
// can't be reached the request goes through (logged): an outage there
// shouldn't stop every sign-in.
func (s *Server) deviceGate(next http.HandlerFunc) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if s.deviceCheck == nil {
			next(w, r)
			return
		}
		token := deviceToken(r)
		if token == "" {
			if s.requireDeviceCheck {
				httpError(w, http.StatusForbidden, "device check required; update Relay")
				return
			}
			next(w, r)
			return
		}
		ctx, cancel := context.WithTimeout(r.Context(), deviceCheckTimeout)
		banned, err := s.deviceCheck.Banned(ctx, token)
		cancel()
		switch {
		case banned:
			httpError(w, http.StatusForbidden, errDeviceNotAllowed)
			return
		case errors.Is(err, devicecheck.ErrBadToken) && s.requireDeviceCheck:
			httpError(w, http.StatusForbidden, "device check failed")
			return
		case err != nil:
			slog.Warn("devicecheck: query failed, letting the request through", "err", privlog.Error(err))
		}
		next(w, r)
	}
}

// checkDeviceToken handles the header on an authenticated request: it keeps
// the token for a later ban, marks the device if its account is being
// banned, and refuses a banned device. true = answered.
func (s *Server) checkDeviceToken(w http.ResponseWriter, r *http.Request, dev *store.Device) bool {
	token := deviceToken(r)
	if s.deviceCheck == nil || token == "" {
		return false
	}
	if err := s.store.SetDeviceCheckToken(dev.AccountID, dev.DeviceID, token); err != nil {
		slog.Warn("devicecheck: couldn't store token", "err", privlog.Error(err))
	}
	ctx, cancel := context.WithTimeout(r.Context(), deviceCheckTimeout)
	defer cancel()
	if dev.BanPending {
		if err := s.deviceCheck.SetBanned(ctx, token, true); err != nil {
			slog.Warn("devicecheck: couldn't mark a banned account's device", "err", privlog.Error(err))
			return false // still suspended; refuseSuspended answers
		}
		remaining, err := s.store.MarkDeviceBanned(dev.AccountID, dev.DeviceID)
		if err == nil && remaining == 0 {
			accountID := dev.AccountID
			go func() {
				ctx, cancel := context.WithTimeout(context.Background(), time.Minute)
				defer cancel()
				if err := s.deleteAccountData(ctx, accountID); err != nil && !errors.Is(err, store.ErrNotFound) {
					slog.Error("ban: deleting the account failed", "err", privlog.Error(err))
				}
			}()
		}
		httpError(w, http.StatusForbidden, errDeviceNotAllowed)
		return true
	}
	banned, err := s.deviceCheck.Banned(ctx, token)
	if err != nil {
		return false
	}
	if banned {
		httpError(w, http.StatusForbidden, errDeviceNotAllowed)
		return true
	}
	return false
}

// BanResult is the admin socket's answer to a ban.
type BanResult struct {
	Deleted bool `json:"deleted"`
	// Pending counts devices not yet marked; they're marked on their next
	// request that carries a token, then the account is deleted.
	Pending int `json:"pending"`
}

// banAccount suspends the account, bans its identifiers, marks every device
// it has a token for, and deletes the account if that covered them all.
func (s *Server) banAccount(ctx context.Context, accountID string) (BanResult, error) {
	devices, err := s.store.BeginBan(accountID)
	if err != nil {
		return BanResult{}, err
	}
	s.hub.DisconnectAccount(accountID, errAccountSuspended)
	pending := 0
	for _, d := range devices {
		if d.Marked {
			continue
		}
		if s.deviceCheck != nil && d.Token != "" {
			cctx, cancel := context.WithTimeout(ctx, deviceCheckTimeout)
			err := s.deviceCheck.SetBanned(cctx, d.Token, true)
			cancel()
			if err == nil {
				if _, err := s.store.MarkDeviceBanned(accountID, d.DeviceID); err == nil {
					continue
				}
			}
		}
		pending++
	}
	if pending > 0 {
		return BanResult{Pending: pending}, nil
	}
	if err := s.deleteAccountData(ctx, accountID); err != nil {
		return BanResult{}, err
	}
	return BanResult{Deleted: true}, nil
}

func (s *Server) handleAdminBan(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	if !adminAccountIDPattern.MatchString(id) {
		httpError(w, http.StatusBadRequest, "bad account id")
		return
	}
	res, err := s.banAccount(r.Context(), id)
	switch {
	case errors.Is(err, store.ErrNotFound), errors.Is(err, store.ErrAccountNotFound):
		httpError(w, http.StatusNotFound, "no such account")
	case err != nil:
		slog.Error("admin socket: ban failed", "err", privlog.Error(err))
		httpError(w, http.StatusInternalServerError, "failed")
	default:
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(res)
	}
}
