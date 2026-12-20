package api

import (
	"crypto/subtle"
	"encoding/base64"
	"net/http"

	"github.com/relayapp/relay-server/internal/store"
)

// Post-quantum envelope keys (store/envelope_keys.go). Each device publishes
// one X-Wing public key, signed by the account identity key; senders seal the
// sealed-sender envelope to it. The relay never checks the signature (it
// doesn't need to trust the key; the sender does, against the identity key it
// already holds).

// handleSetEnvelopeKey serves PUT /v1/keys/envelope.
func (s *Server) handleSetEnvelopeKey(w http.ResponseWriter, r *http.Request, dev *store.Device) {
	if !keyUploadLimiter.allow(dev.AccountID) {
		httpError(w, http.StatusTooManyRequests, "key upload rate limit exceeded; try again later")
		return
	}
	var req struct {
		KeyID     uint32 `json:"keyId"`
		PublicKey b64    `json:"publicKey"`
		Signature b64    `json:"signature"`
	}
	if err := decodeJSON(r, &req); err != nil {
		httpError(w, http.StatusBadRequest, "malformed body: "+err.Error())
		return
	}
	if len(req.PublicKey) != store.EnvelopeKeyLength || len(req.Signature) != 64 {
		httpError(w, http.StatusBadRequest, "publicKey must be 1216 bytes and signature 64")
		return
	}
	if err := s.store.SetEnvelopeKey(dev.AccountID, dev.DeviceID, store.EnvelopeKey{
		KeyID: req.KeyID, PublicKey: req.PublicKey, Signature: req.Signature,
	}); err != nil {
		internalError(w, err)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

// handleGetEnvelopeKeys serves GET /v1/keys/{account}/envelope to an anonymous
// caller holding the account's access key, like the sealed bundle fetch but
// without using up prekeys. Unknown account and wrong key get the same 403.
func (s *Server) handleGetEnvelopeKeys(w http.ResponseWriter, r *http.Request) {
	ok, _ := s.anonymousAllowed(w, r, envelopeKeyFetchIPLimiter, "rate limit exceeded; try again later")
	if !ok {
		return
	}
	account := r.PathValue("account")
	token, err := base64.StdEncoding.DecodeString(r.Header.Get("Relay-Access-Key"))
	if err != nil || len(token) != 32 {
		httpError(w, http.StatusForbidden, "not allowed")
		return
	}
	stored, err := s.store.AccessKey(account)
	if err != nil || len(stored) != 32 || subtle.ConstantTimeCompare(stored, token) != 1 {
		httpError(w, http.StatusForbidden, "not allowed")
		return
	}
	keys, err := s.store.EnvelopeKeys(account)
	if err != nil {
		internalError(w, err)
		return
	}
	type jsonKey struct {
		DeviceID  uint32 `json:"deviceId"`
		KeyID     uint32 `json:"keyId"`
		PublicKey b64    `json:"publicKey"`
		Signature b64    `json:"signature"`
	}
	out := struct {
		Devices []jsonKey `json:"devices"`
	}{Devices: make([]jsonKey, 0, len(keys))}
	for _, k := range keys {
		out.Devices = append(out.Devices, jsonKey{k.DeviceID, k.KeyID, k.PublicKey, k.Signature})
	}
	writeJSON(w, http.StatusOK, out)
}
