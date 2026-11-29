package api

import (
	"crypto/sha512"
	"encoding/base64"
	"errors"
	"net/http"
	"slices"
	"time"

	"github.com/gtank/ristretto255"
	"github.com/relayapp/relay-server/internal/pinguard"
	"github.com/relayapp/relay-server/internal/store"
)

// Account password hardening (server README "Account password"). The client
// never sends its password or anything it alone derives from it. It blinds
// H(salt ‖ password) and sends B = r·H(…); the relay answers E = k·B with its
// password OPRF key k (derived from the OPRF key, never stored with the
// database); the client unblinds to k·H(…), stretches that with Argon2id
// under the account's salt, and presents the result (accountPasswordKey2).
// The relay keeps only a bcrypt of that, so a stolen database or backup can't
// be used to guess passwords at all without k, and guessing with k still
// costs an Argon2id and a bcrypt per account per guess, since the salt is in
// the hashed input. Every guess needs an evaluation, so evaluations are
// limited per account as well as per IP.

// passwordEvaluateLimiter caps evaluations per account: each one is a guess.
var passwordEvaluateLimiter = newSlidingWindowLimiter(30, time.Hour)

// passwordOPRFScalar is k: a scalar derived from the OPRF key, so it's the
// same across restarts and recoverable from the key's backup.
func (s *Server) passwordOPRFScalar() []byte {
	seed := sha512.Sum512(s.oprf.DeriveKey("account-password-oprf-v1"))
	return ristretto255.NewScalar().FromUniformBytes(seed[:]).Encode(nil)
}

// evaluatePassword answers one blinded element for accountID. false: an error
// was written.
func (s *Server) evaluatePassword(w http.ResponseWriter, accountID, blindedB64 string) bool {
	blinded, ok := decodeFixed(blindedB64, 32)
	if !ok {
		httpError(w, http.StatusBadRequest, "invalid blinded element")
		return false
	}
	if !passwordEvaluateLimiter.allow(accountID) {
		httpError(w, http.StatusTooManyRequests, "too many attempts; try again later")
		return false
	}
	evaluated, err := pinguard.Evaluate(s.passwordOPRFScalar(), blinded)
	if errors.Is(err, pinguard.ErrBadElement) {
		httpError(w, http.StatusBadRequest, "invalid blinded element")
		return false
	} else if err != nil {
		internalError(w, err)
		return false
	}
	writeJSON(w, http.StatusOK, map[string]any{"evaluated": base64.StdEncoding.EncodeToString(evaluated)})
	return true
}

// POST /v1/accounts/two-step/pin-evaluate {ticket, blinded} → 200 {evaluated}.
// Unauthenticated: the ticket (from a two-step or step-up challenge that
// offers the PIN) is the capability. 401 unknown ticket; 429 too many.
func (s *Server) handleTwoStepPinEvaluate(w http.ResponseWriter, r *http.Request) {
	if s.twoStepUnavailable(w, "") {
		return
	}
	if !twoStepIPLimiter.allow(clientIP(r)) {
		httpError(w, http.StatusTooManyRequests, "too many attempts; try again later")
		return
	}
	var req struct {
		Ticket  string `json:"ticket"`
		Blinded string `json:"blinded"`
	}
	if err := decodeJSON(r, &req); err != nil {
		httpError(w, http.StatusBadRequest, "ticket and blinded required")
		return
	}
	t, ok := s.twoStep.get(req.Ticket)
	if !ok || !slices.Contains(store.ParseTwoStepMethods(t.method), store.TwoStepPIN) {
		httpError(w, http.StatusUnauthorized, errTwoStepTicket)
		return
	}
	s.evaluatePassword(w, t.accountID, req.Blinded)
}

// POST /v1/accounts/me/account-password/evaluate {blinded} → 200 {evaluated}:
// a signed-in device setting a new PIN derives its key with this.
func (s *Server) handleAccountPasswordEvaluate(w http.ResponseWriter, r *http.Request, dev *store.Device) {
	if s.twoStepUnavailable(w, dev.AccountID) {
		return
	}
	var req struct {
		Blinded string `json:"blinded"`
	}
	if err := decodeJSON(r, &req); err != nil {
		httpError(w, http.StatusBadRequest, "blinded required")
		return
	}
	s.evaluatePassword(w, dev.AccountID, req.Blinded)
}
