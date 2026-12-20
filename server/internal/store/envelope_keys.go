package store

import (
	"context"
)

// Envelope keys: each device's post-quantum key that senders seal the
// sealed-sender envelope to (X-Wing, see the iOS CryptoCore PQEnvelope). The
// relay only stores and serves them; clients check the identity-key signature.
// One per device, replaced on upload; rows go with their device (foreign key,
// ON DELETE CASCADE).

// EnvelopeKeyLength is the size of an X-Wing public key.
const EnvelopeKeyLength = 1216

// EnvelopeKey is one device's published envelope key.
type EnvelopeKey struct {
	DeviceID  uint32
	KeyID     uint32
	PublicKey []byte
	Signature []byte
}

// SetEnvelopeKey stores the device's envelope key, replacing any earlier one.
func (s *Store) SetEnvelopeKey(accountID string, deviceID uint32, k EnvelopeKey) error {
	_, err := s.db.Exec(context.Background(),
		`INSERT INTO envelope_keys (account_id, device_id, key_id, public_key, signature)
         VALUES ($1, $2, $3, $4, $5)
         ON CONFLICT (account_id, device_id)
         DO UPDATE SET key_id = EXCLUDED.key_id, public_key = EXCLUDED.public_key, signature = EXCLUDED.signature`,
		accountID, deviceID, int64(k.KeyID), k.PublicKey, k.Signature)
	return err
}

// EnvelopeKeys returns the envelope keys of the account's devices; devices
// that never published one are left out.
func (s *Store) EnvelopeKeys(accountID string) ([]EnvelopeKey, error) {
	rows, err := s.db.Query(context.Background(),
		`SELECT device_id, key_id, public_key, signature FROM envelope_keys
         WHERE account_id = $1 ORDER BY device_id`, accountID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []EnvelopeKey
	for rows.Next() {
		var k EnvelopeKey
		var keyID int64
		if err := rows.Scan(&k.DeviceID, &keyID, &k.PublicKey, &k.Signature); err != nil {
			return nil, err
		}
		k.KeyID = uint32(keyID)
		out = append(out, k)
	}
	return out, rows.Err()
}
