package admin

import (
	"crypto/rand"
	"crypto/rsa"
	"encoding/base64"
	"encoding/json"
	"math/big"
	"net/http"
	"net/http/httptest"
	"sync/atomic"
	"testing"
	"time"

	"github.com/golang-jwt/jwt/v5"
)

type accessFixture struct {
	t       *testing.T
	key     *rsa.PrivateKey
	kid     string
	v       *AccessVerifier
	fetches atomic.Int32
	now     time.Time
}

func newAccessFixture(t *testing.T) *accessFixture {
	key, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		t.Fatal(err)
	}
	f := &accessFixture{t: t, key: key, kid: "k1", now: time.Now()}
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		f.fetches.Add(1)
		_ = json.NewEncoder(w).Encode(map[string]any{"keys": []map[string]string{{
			"kid": f.kid, "kty": "RSA", "alg": "RS256",
			"n": base64.RawURLEncoding.EncodeToString(f.key.N.Bytes()),
			"e": base64.RawURLEncoding.EncodeToString(big.NewInt(int64(f.key.E)).Bytes()),
		}}})
	}))
	t.Cleanup(srv.Close)
	v, err := NewAccessVerifier("relayteam", "aud-tag", []string{"Owner@Example.com"})
	if err != nil {
		t.Fatal(err)
	}
	v.certsURL = srv.URL
	v.now = func() time.Time { return f.now }
	f.v = v
	return f
}

func (f *accessFixture) token(mutate func(jwt.MapClaims), method jwt.SigningMethod, key any) string {
	claims := jwt.MapClaims{
		"iss":   "https://relayteam.cloudflareaccess.com",
		"aud":   []string{"aud-tag"},
		"email": "owner@example.com",
		"iat":   f.now.Unix(),
		"exp":   f.now.Add(time.Hour).Unix(),
	}
	if mutate != nil {
		mutate(claims)
	}
	tok := jwt.NewWithClaims(method, claims)
	tok.Header["kid"] = f.kid
	s, err := tok.SignedString(key)
	if err != nil {
		f.t.Fatal(err)
	}
	return s
}

func (f *accessFixture) check(token string) (string, error) {
	r := httptest.NewRequest(http.MethodGet, "/", nil)
	if token != "" {
		r.Header.Set(AccessHeader, token)
	}
	return f.v.Email(r)
}

func TestAccessAcceptsAValidToken(t *testing.T) {
	f := newAccessFixture(t)
	email, err := f.check(f.token(nil, jwt.SigningMethodRS256, f.key))
	if err != nil || email != "owner@example.com" {
		t.Fatalf("Email = %q, %v", email, err)
	}
}

func TestAccessRejectsBadTokens(t *testing.T) {
	f := newAccessFixture(t)
	other, _ := rsa.GenerateKey(rand.Reader, 2048)
	cases := map[string]string{
		"missing":           "",
		"wrong audience":    f.token(func(c jwt.MapClaims) { c["aud"] = []string{"another-app"} }, jwt.SigningMethodRS256, f.key),
		"wrong issuer":      f.token(func(c jwt.MapClaims) { c["iss"] = "https://evil.cloudflareaccess.com" }, jwt.SigningMethodRS256, f.key),
		"expired":           f.token(func(c jwt.MapClaims) { c["exp"] = f.now.Add(-time.Hour).Unix() }, jwt.SigningMethodRS256, f.key),
		"no expiry":         f.token(func(c jwt.MapClaims) { delete(c, "exp") }, jwt.SigningMethodRS256, f.key),
		"email not allowed": f.token(func(c jwt.MapClaims) { c["email"] = "someone@example.com" }, jwt.SigningMethodRS256, f.key),
		"no email":          f.token(func(c jwt.MapClaims) { delete(c, "email") }, jwt.SigningMethodRS256, f.key),
		"wrong key":         f.token(nil, jwt.SigningMethodRS256, other),
		"hmac":              f.token(nil, jwt.SigningMethodHS256, []byte("secret")),
		"none":              f.token(nil, jwt.SigningMethodNone, jwt.UnsafeAllowNoneSignatureType),
		"garbage":           "not.a.token",
	}
	for name, tok := range cases {
		if email, err := f.check(tok); err == nil {
			t.Errorf("%s: accepted as %q", name, email)
		}
	}
}

func TestAccessRefetchesKeysForANewKid(t *testing.T) {
	f := newAccessFixture(t)
	if _, err := f.check(f.token(nil, jwt.SigningMethodRS256, f.key)); err != nil {
		t.Fatal(err)
	}
	// Cloudflare rotates its key.
	f.key, _ = rsa.GenerateKey(rand.Reader, 2048)
	f.kid = "k2"
	f.now = f.now.Add(2 * accessKeysMinRefetch)
	if _, err := f.check(f.token(nil, jwt.SigningMethodRS256, f.key)); err != nil {
		t.Fatalf("after rotation: %v", err)
	}
	// Unknown kids don't make every request fetch.
	before := f.fetches.Load()
	for i := 0; i < 5; i++ {
		_, _ = f.check(func() string { f.kid = "unknown"; return f.token(nil, jwt.SigningMethodRS256, f.key) }())
	}
	if f.fetches.Load()-before > 1 {
		t.Fatalf("%d fetches for unknown kids within a minute", f.fetches.Load()-before)
	}
}
