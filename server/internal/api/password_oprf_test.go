package api

import (
	"crypto/sha256"
	"crypto/sha512"
	"encoding/base64"
	"encoding/hex"
	"testing"

	"github.com/gtank/ristretto255"
	"golang.org/x/crypto/argon2"

	"github.com/relayapp/relay-server/internal/pinguard"
)

// The client's key2 for a fixed password, salt, blinding scalar and relay
// key, computed here from the relay's side of the maths. The iOS client must
// produce the same string (SecureStorage AccountPasswordCryptoTests); if
// either side changes its domain tags, hashing or Argon2id parameters, both
// tests fail.
const (
	vectorScalarHex = "e9962f0cd6ca51f41cc498a6b390150eccafd28a5586c9eccee5ea79fe841a02"
	vectorPassword  = "correct horse 1234"
	vectorSaltHex   = "000102030405060708090a0b0c0d0e0f"
	vectorKey2      = "aaGS7787aw0YnFOG25QBRjiypOfxUc2g01rANUTPl4U"
)

func vectorKey2Compute(t *testing.T) string {
	t.Helper()
	scalar, _ := hex.DecodeString(vectorScalarHex)
	salt, _ := hex.DecodeString(vectorSaltHex)

	// Client: point = H(salt ‖ password), blinded with r.
	h := sha512.New()
	h.Write([]byte("Relay-AccountPassword-v2-h2g"))
	h.Write(salt)
	h.Write([]byte(vectorPassword))
	point := ristretto255.NewElement().FromUniformBytes(h.Sum(nil))
	rSeed := sha512.Sum512([]byte("vector blind"))
	r := ristretto255.NewScalar().FromUniformBytes(rSeed[:])
	blinded := ristretto255.NewElement().ScalarMult(r, point).Encode(nil)

	// Relay: E = k·B.
	evaluated, err := pinguard.Evaluate(scalar, blinded)
	if err != nil {
		t.Fatal(err)
	}

	// Client: N = r⁻¹·E = k·H(salt ‖ password), then Argon2id.
	e := ristretto255.NewElement()
	if err := e.Decode(evaluated); err != nil {
		t.Fatal(err)
	}
	n := ristretto255.NewElement().ScalarMult(ristretto255.NewScalar().Invert(r), e).Encode(nil)
	stretchSalt := sha256.Sum256(append([]byte("relay-account-password-key-v2"), salt...))
	// libsodium crypto_pwhash ARGON2ID13, OPSLIMIT_MODERATE (3),
	// MEMLIMIT_INTERACTIVE (64 MiB), one lane.
	key := argon2.IDKey(n, stretchSalt[:16], 3, 64*1024, 1, 32)
	return base64.RawURLEncoding.EncodeToString(key)
}

func TestAccountPasswordVector(t *testing.T) {
	if got := vectorKey2Compute(t); got != vectorKey2 {
		t.Fatalf("key2 = %s, want %s", got, vectorKey2)
	}
}
