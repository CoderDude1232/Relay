package store

import (
	"bytes"
	"encoding/base64"
	"errors"

	"golang.org/x/crypto/bcrypt"
)

// AccountPassword is what a client presents for the account password.
//
// Clients never send the password itself, only values derived from it on the
// device. Key2 is Argon2id under the account's own random Salt (16 bytes,
// kept inside the stored hash and handed back before each check), so a stolen
// table has to be attacked one account at a time. Key is the older
// derivation under one salt shared by every account; it's sent only while an
// account's stored hash is still of it, and a check that passes with Key
// stores a hash of Key2 instead. The chat-list blob's password slot is keyed
// by a different derivation, so none of these can open it. Legacy is the raw
// password from much older clients.
type AccountPassword struct {
	Key    string
	Key2   string
	Salt   []byte
	Legacy string
}

// AccountPasswordSaltBytes is the size of an account's password salt.
const AccountPasswordSaltBytes = 16

// LegacyPassword wraps a raw password (older clients).
func LegacyPassword(raw string) AccountPassword { return AccountPassword{Legacy: raw} }

// Empty reports whether nothing was presented.
func (p AccountPassword) Empty() bool { return p.Key == "" && p.Key2 == "" && p.Legacy == "" }

// keyedHashPrefix marks a stored hash of a derived key; a bare bcrypt hash
// ("$2a$...") is of a raw password.
var keyedHashPrefix = []byte("k2$")

func keyedSecret(key string) []byte { return []byte("k2:" + key) }

// saltedHashPrefix marks a hash of a per-account-salted key:
// "k3$" ‖ base64url(salt) ‖ "$" ‖ bcrypt.
var saltedHashPrefix = []byte("k3$")

func saltedSecret(key2 string) []byte { return []byte("k3:" + key2) }

// parseSalted splits a "k3$" hash into its salt and bcrypt hash.
func parseSalted(stored []byte) (salt, bc []byte, ok bool) {
	rest := stored[len(saltedHashPrefix):]
	i := bytes.IndexByte(rest, '$')
	if i <= 0 {
		return nil, nil, false
	}
	salt, err := base64.RawURLEncoding.DecodeString(string(rest[:i]))
	if err != nil || len(salt) != AccountPasswordSaltBytes {
		return nil, nil, false
	}
	return salt, rest[i+1:], true
}

// PasswordSalt returns the salt in a stored hash. legacy is true when the
// hash predates per-account salts (the client must also send Key, and the
// caller picks a salt for Key2 that the upgrade then stores).
func PasswordSalt(stored []byte) (salt []byte, legacy bool) {
	if bytes.HasPrefix(stored, saltedHashPrefix) {
		if salt, _, ok := parseSalted(stored); ok {
			return salt, false
		}
	}
	return nil, true
}

// hash is what to store for a newly set password: the salted key when the
// client sent one, else the older key, else (older clients) the raw password.
func (p AccountPassword) hash() ([]byte, error) {
	if p.Key2 != "" && len(p.Salt) == AccountPasswordSaltBytes {
		h, err := bcrypt.GenerateFromPassword(saltedSecret(p.Key2), bcrypt.DefaultCost)
		if err != nil {
			return nil, err
		}
		out := append([]byte{}, saltedHashPrefix...)
		out = append(out, base64.RawURLEncoding.EncodeToString(p.Salt)...)
		out = append(out, '$')
		return append(out, h...), nil
	}
	if p.Key != "" {
		h, err := bcrypt.GenerateFromPassword(keyedSecret(p.Key), bcrypt.DefaultCost)
		if err != nil {
			return nil, err
		}
		return append(append([]byte{}, keyedHashPrefix...), h...), nil
	}
	if p.Legacy != "" {
		return bcrypt.GenerateFromPassword([]byte(p.Legacy), bcrypt.DefaultCost)
	}
	return nil, nil
}

// ErrAccountPasswordUpgradeRequired is no longer returned (see verify); kept
// so callers that still map it compile.
var ErrAccountPasswordUpgradeRequired = errors.New("store: account password needs a one-time upgrade")

// upgradedHash is what to store after an older hash matched: the salted key
// when the client sent one.
func (p AccountPassword) upgradedHash() ([]byte, error) {
	if p.Key2 == "" || len(p.Salt) != AccountPasswordSaltBytes {
		return nil, nil
	}
	return AccountPassword{Key2: p.Key2, Salt: p.Salt}.hash()
}

// verify checks p against a stored hash (always one bcrypt). upgraded, when
// non-nil, is the hash to store instead (an older hash matched, and the
// client also sent the salted key).
func (p AccountPassword) verify(stored []byte) (ok bool, upgraded []byte, err error) {
	if bytes.HasPrefix(stored, saltedHashPrefix) {
		_, bc, valid := parseSalted(stored)
		if !valid || p.Key2 == "" {
			p.burn()
			return false, nil, nil
		}
		return bcrypt.CompareHashAndPassword(bc, saltedSecret(p.Key2)) == nil, nil, nil
	}
	if bytes.HasPrefix(stored, keyedHashPrefix) {
		if p.Key == "" {
			p.burn()
			return false, nil, nil
		}
		if bcrypt.CompareHashAndPassword(stored[len(keyedHashPrefix):], keyedSecret(p.Key)) != nil {
			return false, nil, nil
		}
		upgraded, err = p.upgradedHash()
		if err != nil {
			return false, nil, err
		}
		return true, upgraded, nil
	}
	if p.Legacy == "" {
		// A hash of a raw password checked against a key: a wrong password.
		// (Asking the client for the raw password instead would let a
		// malicious relay collect it on demand.) Such accounts set a new
		// password from a signed-in device, or reset it.
		burnRecoveryBcrypt("k2:" + p.Key)
		return false, nil, nil
	}
	if bcrypt.CompareHashAndPassword(stored, []byte(p.Legacy)) != nil {
		return false, nil, nil
	}
	if upgraded, err = p.upgradedHash(); err != nil {
		return false, nil, err
	}
	if upgraded == nil && p.Key != "" {
		if upgraded, err = (AccountPassword{Key: p.Key}).hash(); err != nil {
			return false, nil, err
		}
	}
	return true, upgraded, nil
}

// burn spends one bcrypt so a missing account costs the same as a wrong
// password.
func (p AccountPassword) burn() {
	if p.Key2 != "" {
		burnRecoveryBcrypt("k3:" + p.Key2)
	} else if p.Key != "" {
		burnRecoveryBcrypt("k2:" + p.Key)
	} else {
		burnRecoveryBcrypt(p.Legacy)
	}
}
