package api

// Appeals from banned iPhones (docs/ADMIN_PANEL.md, stage 3b): a phone sold
// on, or a ban made in error. The phone asks from its "can't use Relay"
// screen with a fresh DeviceCheck token; an admin approves or declines in
// the panel. Approving clears bit0 with the stored token if Apple still
// takes it; either way the phone redeems the approval with a fresh token
// and the secret it kept, since tokens don't last.

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"net/http"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/relayapp/relay-server/internal/privlog"
	"github.com/relayapp/relay-server/internal/store"
)

const maxAppealMessage = 1000

var (
	appealCreateLimiter = newSlidingWindowLimiter(3, 24*time.Hour)
	appealCheckLimiter  = newSlidingWindowLimiter(60, time.Hour)
)

func appealSecretHash(secret string) []byte {
	h := sha256.Sum256([]byte("relay-device-appeal-v1|" + secret))
	return h[:]
}

// POST /v1/device-check/appeals {message} with Relay-Device-Check →
// 201 {id, secret}.
func (s *Server) handleCreateAppeal(w http.ResponseWriter, r *http.Request) {
	if s.deviceCheck == nil {
		httpError(w, http.StatusNotFound, "not available")
		return
	}
	var req struct {
		Message string `json:"message"`
	}
	if err := decodeJSON(r, &req); err != nil {
		httpError(w, http.StatusBadRequest, "invalid body")
		return
	}
	req.Message = strings.TrimSpace(req.Message)
	if utf8.RuneCountInString(req.Message) > maxAppealMessage {
		httpError(w, http.StatusBadRequest, "message too long (max 1000 characters)")
		return
	}
	token := deviceToken(r)
	if token == "" {
		httpError(w, http.StatusBadRequest, "device check token required")
		return
	}
	if !appealCreateLimiter.allow(clientIP(r)) {
		httpError(w, http.StatusTooManyRequests, "too many review requests; try again tomorrow")
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), deviceCheckTimeout)
	banned, month, err := s.queryDevice(ctx, token)
	cancel()
	if err != nil {
		httpError(w, http.StatusServiceUnavailable, "couldn't check this device; try again later")
		return
	}
	if !banned {
		httpError(w, http.StatusConflict, "this device isn't blocked")
		return
	}
	var raw [32]byte
	if _, err := rand.Read(raw[:]); err != nil {
		internalError(w, err)
		return
	}
	secret := base64.RawURLEncoding.EncodeToString(raw[:])
	id := newAppealID()
	if err := s.store.CreateAppeal(id, appealSecretHash(secret), token, req.Message, month); err != nil {
		internalError(w, err)
		return
	}
	writeJSON(w, http.StatusCreated, map[string]string{"id": id, "secret": secret})
}

// queryDevice is DeviceChecker.Banned plus the ban month when the checker
// can give it.
func (s *Server) queryDevice(ctx context.Context, token string) (bool, string, error) {
	if q, ok := s.deviceCheck.(interface {
		Query(context.Context, string) (bool, string, error)
	}); ok {
		return q.Query(ctx, token)
	}
	banned, err := s.deviceCheck.Banned(ctx, token)
	return banned, "", err
}

// loadAppeal checks the path id and the body's secret. nil = answered.
func (s *Server) loadAppeal(w http.ResponseWriter, r *http.Request) *store.DeviceAppeal {
	if !appealCheckLimiter.allow(clientIP(r)) {
		httpError(w, http.StatusTooManyRequests, "too many requests; try again later")
		return nil
	}
	var req struct {
		Secret string `json:"secret"`
	}
	if err := decodeJSON(r, &req); err != nil || req.Secret == "" {
		httpError(w, http.StatusBadRequest, "secret required")
		return nil
	}
	a, err := s.store.Appeal(r.PathValue("id"))
	if err != nil || subtle.ConstantTimeCompare(a.SecretHash, appealSecretHash(req.Secret)) != 1 {
		// The same answer for an unknown id and a wrong secret.
		httpError(w, http.StatusNotFound, "no such review request")
		return nil
	}
	return a
}

// POST /v1/device-check/appeals/{id}/status {secret} → 200 {status}.
func (s *Server) handleAppealStatus(w http.ResponseWriter, r *http.Request) {
	if a := s.loadAppeal(w, r); a != nil {
		writeJSON(w, http.StatusOK, map[string]string{"status": a.Status})
	}
}

// POST /v1/device-check/appeals/{id}/redeem {secret} with
// Relay-Device-Check → 204 once bit0 is cleared.
func (s *Server) handleRedeemAppeal(w http.ResponseWriter, r *http.Request) {
	if s.deviceCheck == nil {
		httpError(w, http.StatusNotFound, "not available")
		return
	}
	a := s.loadAppeal(w, r)
	if a == nil {
		return
	}
	switch a.Status {
	case store.AppealRedeemed:
		w.WriteHeader(http.StatusNoContent)
		return
	case store.AppealApproved:
	default:
		writeJSON(w, http.StatusConflict, map[string]string{"error": "not approved", "status": a.Status})
		return
	}
	token := deviceToken(r)
	if token == "" {
		httpError(w, http.StatusBadRequest, "device check token required")
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), deviceCheckTimeout)
	defer cancel()
	if err := s.deviceCheck.SetBanned(ctx, token, false); err != nil {
		slog.Warn("devicecheck: clearing an approved appeal failed", "err", privlog.Error(err))
		httpError(w, http.StatusServiceUnavailable, "couldn't unblock this device; try again later")
		return
	}
	if err := s.store.DecideAppeal(a.ID, store.AppealApproved, store.AppealRedeemed); err != nil && !errors.Is(err, store.ErrNotFound) {
		internalError(w, err)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

// AppealResult is the admin socket's answer to an approval.
type AppealResult struct {
	// Cleared: bit0 was cleared straight away with the stored token. If not,
	// it's cleared when the phone redeems the approval.
	Cleared bool `json:"cleared"`
}

func (s *Server) handleAdminAppeal(approve bool) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		a, err := s.store.Appeal(r.PathValue("id"))
		if errors.Is(err, store.ErrNotFound) {
			httpError(w, http.StatusNotFound, "no such appeal")
			return
		} else if err != nil {
			httpError(w, http.StatusInternalServerError, "failed")
			return
		}
		if a.Status != store.AppealOpen {
			httpError(w, http.StatusConflict, "already decided")
			return
		}
		to := store.AppealDeclined
		var res AppealResult
		if approve {
			to = store.AppealApproved
			if s.deviceCheck != nil && a.Token != "" {
				ctx, cancel := context.WithTimeout(r.Context(), deviceCheckTimeout)
				res.Cleared = s.deviceCheck.SetBanned(ctx, a.Token, false) == nil
				cancel()
			}
		}
		if err := s.store.DecideAppeal(a.ID, store.AppealOpen, to); errors.Is(err, store.ErrNotFound) {
			httpError(w, http.StatusConflict, "already decided")
			return
		} else if err != nil {
			httpError(w, http.StatusInternalServerError, "failed")
			return
		}
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(res)
	}
}

// newAppealID is a random UUID (version 4).
func newAppealID() string {
	var b [16]byte
	_, _ = rand.Read(b[:])
	b[6] = b[6]&0x0f | 0x40
	b[8] = b[8]&0x3f | 0x80
	return fmt.Sprintf("%x-%x-%x-%x-%x", b[0:4], b[4:6], b[6:8], b[8:10], b[10:16])
}
