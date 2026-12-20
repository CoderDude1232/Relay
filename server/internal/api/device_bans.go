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
	"io"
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
		if dev.DeviceBlocked {
			restrictedError(w, errDeviceNotAllowed, deviceRule(dev))
			return true
		}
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
		restrictedError(w, errDeviceNotAllowed, deviceRule(dev))
		return true
	}
	if dev.DeviceBlocked {
		if dev.DeviceBlockPending {
			if err := s.deviceCheck.SetBanned(ctx, token, true); err != nil {
				slog.Warn("devicecheck: couldn't mark a blocked device", "err", privlog.Error(err))
			} else if _, err := s.store.MarkDeviceBanned(dev.AccountID, dev.DeviceID); err != nil {
				slog.Warn("devicecheck: couldn't record a blocked device", "err", privlog.Error(err))
			}
		} else if banned, err := s.deviceCheck.Banned(ctx, token); err == nil && !banned {
			// Apple's bit is clear again: only an approved review does
			// that, so the device is let back in.
			if err := s.store.UnblockDevice(dev.AccountID, dev.DeviceID); err == nil {
				return false
			}
		}
		restrictedError(w, errDeviceNotAllowed, deviceRule(dev))
		return true
	}
	banned, err := s.deviceCheck.Banned(ctx, token)
	if err != nil {
		return false
	}
	if banned {
		restrictedError(w, errDeviceNotAllowed, deviceRule(dev))
		return true
	}
	return false
}

// deviceRule is the rule shown when dev is refused: its own block's, else
// its account's ban.
func deviceRule(dev *store.Device) string {
	if dev.DeviceBlocked && dev.BlockRule != "" {
		return dev.BlockRule
	}
	return dev.RestrictionRule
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

// DeviceBlockResult is the admin socket's answer to blocking devices.
type DeviceBlockResult struct {
	Marked int `json:"marked"`
	// Pending: refused already, marked with Apple on their next request
	// that carries a token.
	Pending int `json:"pending"`
}

// handleAdminBlockDevices blocks some of an account's devices and leaves the
// account alone: POST /accounts/{id}/block-devices {"devices": [1, 2]}.
func (s *Server) handleAdminBlockDevices(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	if !adminAccountIDPattern.MatchString(id) {
		httpError(w, http.StatusBadRequest, "bad account id")
		return
	}
	var req struct {
		Devices []uint32 `json:"devices"`
		Rule    string   `json:"rule"`
	}
	if err := json.NewDecoder(io.LimitReader(r.Body, 1<<12)).Decode(&req); err != nil || len(req.Devices) == 0 || len(req.Devices) > 64 {
		httpError(w, http.StatusBadRequest, "devices required")
		return
	}
	res, err := s.blockDevices(r.Context(), id, req.Devices, req.Rule)
	if errors.Is(err, store.ErrNotFound) {
		httpError(w, http.StatusNotFound, "no such devices")
		return
	} else if err != nil {
		slog.Error("admin socket: blocking devices failed", "err", privlog.Error(err))
		httpError(w, http.StatusInternalServerError, "failed")
		return
	}
	w.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(res)
}

// blockDevices blocks some of an account's devices (refused from now on,
// marked with Apple when they can be) with the rule they broke.
func (s *Server) blockDevices(ctx context.Context, id string, deviceIDs []uint32, rule string) (DeviceBlockResult, error) {
	devices, err := s.store.BeginDeviceBlock(id, deviceIDs)
	if err == nil && validReportReasons[rule] {
		err = s.store.SetDeviceBlockRule(id, deviceIDs, rule)
	}
	if err != nil {
		return DeviceBlockResult{}, err
	}
	var res DeviceBlockResult
	for _, d := range devices {
		s.hub.DisconnectDevice(id, d.DeviceID, errDeviceNotAllowed)
		if d.Marked {
			res.Marked++
			continue
		}
		if s.deviceCheck != nil && d.Token != "" {
			cctx, cancel := context.WithTimeout(ctx, deviceCheckTimeout)
			err := s.deviceCheck.SetBanned(cctx, d.Token, true)
			cancel()
			if err == nil {
				if _, err := s.store.MarkDeviceBanned(id, d.DeviceID); err == nil {
					res.Marked++
					continue
				}
			}
		}
		res.Pending++
	}
	return res, nil
}

// blocksDevicesOnSuspend: suspending for one of these rules also blocks
// every device of the account, so a new account can't be made on them while
// the report is looked at. Unsuspending leaves them blocked; the panel
// unblocks them separately if the report was wrong.
var blocksDevicesOnSuspend = map[string]bool{"child_safety": true, "terrorism": true}

// suspendAccount suspends an account with the rule it broke, and for a
// child-safety or terrorism rule blocks its devices too (nil result if not).
func (s *Server) suspendAccount(ctx context.Context, id, rule string) (*DeviceBlockResult, error) {
	if err := s.store.SetAccountSuspended(id, time.Now().UnixMilli()); err != nil {
		return nil, err
	}
	if err := s.store.SetRestrictionRule(id, rule); err != nil {
		return nil, err
	}
	s.hub.DisconnectAccount(id, errAccountSuspended)
	if !blocksDevicesOnSuspend[rule] {
		return nil, nil
	}
	devices, err := s.store.ListDevices(id)
	if err != nil {
		return nil, err
	}
	ids := make([]uint32, 0, len(devices))
	for _, d := range devices {
		ids = append(ids, d.DeviceID)
	}
	if len(ids) == 0 {
		return &DeviceBlockResult{}, nil
	}
	res, err := s.blockDevices(ctx, id, ids, rule)
	return &res, err
}

// handleAdminSuspend: POST /accounts/{id}/suspend {"rule": "..."}. 204, or
// 200 with a DeviceBlockResult when the rule blocked its devices too.
func (s *Server) handleAdminSuspend(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	if !adminAccountIDPattern.MatchString(id) {
		httpError(w, http.StatusBadRequest, "bad account id")
		return
	}
	res, err := s.suspendAccount(r.Context(), id, adminRule(r))
	switch {
	case errors.Is(err, store.ErrNotFound), errors.Is(err, store.ErrAccountNotFound):
		httpError(w, http.StatusNotFound, "no such account")
	case err != nil:
		slog.Error("admin socket: suspend failed", "err", privlog.Error(err))
		httpError(w, http.StatusInternalServerError, "failed")
	case res == nil:
		w.WriteHeader(http.StatusNoContent)
	default:
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(res)
	}
}

// DeviceUnblockResult is the admin socket's answer to unblocking devices.
type DeviceUnblockResult struct {
	// Cleared: Apple's bit cleared with the device's newest token.
	Cleared int `json:"cleared"`
	// Unconfirmed: let back in by the relay, but Apple's bit couldn't be
	// cleared (no token, or Apple refused it); the phone stays refused
	// wherever it sends a token until a review clears it.
	Unconfirmed int `json:"unconfirmed"`
}

// handleAdminUnblockDevices undoes a block: POST
// /accounts/{id}/unblock-devices {"devices": [1, 2]}.
func (s *Server) handleAdminUnblockDevices(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	if !adminAccountIDPattern.MatchString(id) {
		httpError(w, http.StatusBadRequest, "bad account id")
		return
	}
	var req struct {
		Devices []uint32 `json:"devices"`
	}
	if err := json.NewDecoder(io.LimitReader(r.Body, 1<<12)).Decode(&req); err != nil || len(req.Devices) == 0 || len(req.Devices) > 64 {
		httpError(w, http.StatusBadRequest, "devices required")
		return
	}
	devices, err := s.store.BlockedDevices(id, req.Devices)
	if err != nil {
		slog.Error("admin socket: reading blocked devices failed", "err", privlog.Error(err))
		httpError(w, http.StatusInternalServerError, "failed")
		return
	}
	if len(devices) == 0 {
		httpError(w, http.StatusNotFound, "no such blocked devices")
		return
	}
	var res DeviceUnblockResult
	for _, d := range devices {
		cleared := false
		if s.deviceCheck != nil && d.Token != "" && d.Marked {
			ctx, cancel := context.WithTimeout(r.Context(), deviceCheckTimeout)
			cleared = s.deviceCheck.SetBanned(ctx, d.Token, false) == nil
			cancel()
		}
		if err := s.store.UnblockDevice(id, d.DeviceID); err != nil {
			httpError(w, http.StatusInternalServerError, "failed")
			return
		}
		if cleared || !d.Marked {
			res.Cleared++
		} else {
			res.Unconfirmed++
		}
	}
	w.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(res)
}

func (s *Server) handleAdminBan(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	if !adminAccountIDPattern.MatchString(id) {
		httpError(w, http.StatusBadRequest, "bad account id")
		return
	}
	rule := adminRule(r)
	if rule != "" {
		if err := s.store.SetRestrictionRule(id, rule); err != nil {
			slog.Error("admin socket: recording the ban's rule failed", "err", privlog.Error(err))
		}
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
