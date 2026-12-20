package admin

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"testing"

	"github.com/fxamacker/cbor/v2"
)

// softKey is a software passkey, enough to drive the real WebAuthn checks.
type softKey struct {
	t      *testing.T
	origin string
	rpID   string
	key    *ecdsa.PrivateKey
	id     []byte
	handle []byte
	count  uint32
}

func newSoftKey(t *testing.T, origin, rpID string) *softKey {
	k, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	id := make([]byte, 16)
	_, _ = rand.Read(id)
	return &softKey{t: t, origin: origin, rpID: rpID, key: k, id: id}
}

var b64 = base64.RawURLEncoding

func (s *softKey) clientData(typ, challenge string) []byte {
	data, _ := json.Marshal(map[string]any{"type": typ, "challenge": challenge, "origin": s.origin, "crossOrigin": false})
	return data
}

func (s *softKey) authData(flags byte, attested []byte) []byte {
	rp := sha256.Sum256([]byte(s.rpID))
	out := append([]byte{}, rp[:]...)
	out = append(out, flags)
	var c [4]byte
	binary.BigEndian.PutUint32(c[:], s.count)
	out = append(out, c[:]...)
	return append(out, attested...)
}

// create answers registration options (as the server sent them).
func (s *softKey) create(options map[string]any) map[string]any {
	challenge := options["challenge"].(string)
	user := options["user"].(map[string]any)
	handle, err := b64.DecodeString(user["id"].(string))
	if err != nil {
		s.t.Fatal(err)
	}
	s.handle = handle
	x, y := s.key.PublicKey.X.FillBytes(make([]byte, 32)), s.key.PublicKey.Y.FillBytes(make([]byte, 32))
	cose, _ := cbor.Marshal(map[int]any{1: 2, 3: -7, -1: 1, -2: x, -3: y})
	attested := make([]byte, 16) // AAGUID
	var l [2]byte
	binary.BigEndian.PutUint16(l[:], uint16(len(s.id)))
	attested = append(attested, l[:]...)
	attested = append(attested, s.id...)
	attested = append(attested, cose...)
	att, _ := cbor.Marshal(map[string]any{"fmt": "none", "attStmt": map[string]any{}, "authData": s.authData(0x45, attested)})
	return map[string]any{
		"id": b64.EncodeToString(s.id), "rawId": b64.EncodeToString(s.id), "type": "public-key",
		"clientExtensionResults": map[string]any{},
		"response": map[string]any{
			"clientDataJSON":    b64.EncodeToString(s.clientData("webauthn.create", challenge)),
			"attestationObject": b64.EncodeToString(att),
		},
	}
}

// get answers login options.
func (s *softKey) get(options map[string]any) map[string]any {
	challenge := options["challenge"].(string)
	s.count++
	auth := s.authData(0x05, nil)
	cd := s.clientData("webauthn.get", challenge)
	h := sha256.Sum256(cd)
	digest := sha256.Sum256(append(append([]byte{}, auth...), h[:]...))
	sig, err := ecdsa.SignASN1(rand.Reader, s.key, digest[:])
	if err != nil {
		s.t.Fatal(err)
	}
	return map[string]any{
		"id": b64.EncodeToString(s.id), "rawId": b64.EncodeToString(s.id), "type": "public-key",
		"clientExtensionResults": map[string]any{},
		"response": map[string]any{
			"clientDataJSON":    b64.EncodeToString(cd),
			"authenticatorData": b64.EncodeToString(auth),
			"signature":         b64.EncodeToString(sig),
			"userHandle":        b64.EncodeToString(s.handle),
		},
	}
}
