package admin

// Cloudflare Access puts a signed JWT on every request that passed its login
// (Cf-Access-Jwt-Assertion). relayadmin checks it on every request, so a
// request that reached the box some other way gets nothing.

import (
	"context"
	"crypto/rsa"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math/big"
	"net/http"
	"strings"
	"sync"
	"time"

	"github.com/golang-jwt/jwt/v5"
)

// AccessHeader carries Cloudflare Access's JWT.
const AccessHeader = "Cf-Access-Jwt-Assertion"

// Identity checks a request and returns the signed-in email.
type Identity interface {
	Email(r *http.Request) (string, error)
}

var errNoAccess = errors.New("no valid Cloudflare Access token")

// AccessVerifier checks Cloudflare Access JWTs for one application.
type AccessVerifier struct {
	issuer   string // https://<team>.cloudflareaccess.com
	audience string // the Access application's AUD tag
	allowed  map[string]bool
	certsURL string
	client   *http.Client
	now      func() time.Time

	mu        sync.Mutex
	keys      map[string]*rsa.PublicKey
	fetchedAt time.Time
}

// NewAccessVerifier trusts tokens from team (the <team> in
// <team>.cloudflareaccess.com) for the application with audience tag aud,
// and only for the listed emails.
func NewAccessVerifier(team, aud string, emails []string) (*AccessVerifier, error) {
	if team == "" || aud == "" || len(emails) == 0 {
		return nil, errors.New("access: team, audience and at least one email are required")
	}
	allowed := map[string]bool{}
	for _, e := range emails {
		allowed[strings.ToLower(strings.TrimSpace(e))] = true
	}
	issuer := "https://" + team + ".cloudflareaccess.com"
	return &AccessVerifier{
		issuer: issuer, audience: aud, allowed: allowed,
		certsURL: issuer + "/cdn-cgi/access/certs",
		client:   &http.Client{Timeout: 10 * time.Second},
		now:      time.Now,
	}, nil
}

const (
	accessKeysMaxAge     = time.Hour
	accessKeysMinRefetch = time.Minute
)

// Email returns the token's email if the token is valid and the email allowed.
func (v *AccessVerifier) Email(r *http.Request) (string, error) {
	raw := r.Header.Get(AccessHeader)
	if raw == "" {
		return "", errNoAccess
	}
	claims := jwt.MapClaims{}
	_, err := jwt.ParseWithClaims(raw, claims, func(t *jwt.Token) (any, error) {
		kid, _ := t.Header["kid"].(string)
		return v.key(r.Context(), kid)
	},
		jwt.WithValidMethods([]string{"RS256"}),
		jwt.WithIssuer(v.issuer),
		jwt.WithAudience(v.audience),
		jwt.WithExpirationRequired(),
		jwt.WithIssuedAt(),
		jwt.WithLeeway(30*time.Second),
		jwt.WithTimeFunc(v.now),
	)
	if err != nil {
		return "", errNoAccess
	}
	email, _ := claims["email"].(string)
	email = strings.ToLower(email)
	if email == "" || !v.allowed[email] {
		return "", errNoAccess
	}
	return email, nil
}

// key returns the signing key kid, fetching Access's keys when they're old
// or kid is new (Cloudflare rotates them), at most once a minute.
func (v *AccessVerifier) key(ctx context.Context, kid string) (*rsa.PublicKey, error) {
	v.mu.Lock()
	defer v.mu.Unlock()
	age := v.now().Sub(v.fetchedAt)
	k, ok := v.keys[kid]
	if ok && age < accessKeysMaxAge {
		return k, nil
	}
	if v.keys == nil || age >= accessKeysMinRefetch {
		if keys, err := v.fetch(ctx); err == nil {
			v.keys, v.fetchedAt = keys, v.now()
		} else if v.keys == nil {
			return nil, err
		}
	}
	if k, ok := v.keys[kid]; ok {
		return k, nil
	}
	return nil, fmt.Errorf("access: unknown key id")
}

func (v *AccessVerifier) fetch(ctx context.Context) (map[string]*rsa.PublicKey, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, v.certsURL, nil)
	if err != nil {
		return nil, err
	}
	resp, err := v.client.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("access: certs: %s", resp.Status)
	}
	return parseJWKS(io.LimitReader(resp.Body, 1<<20))
}

func parseJWKS(r io.Reader) (map[string]*rsa.PublicKey, error) {
	var set struct {
		Keys []struct {
			Kid string `json:"kid"`
			Kty string `json:"kty"`
			N   string `json:"n"`
			E   string `json:"e"`
		} `json:"keys"`
	}
	if err := json.NewDecoder(r).Decode(&set); err != nil {
		return nil, err
	}
	keys := map[string]*rsa.PublicKey{}
	for _, k := range set.Keys {
		if k.Kty != "RSA" || k.Kid == "" {
			continue
		}
		n, err1 := base64.RawURLEncoding.DecodeString(k.N)
		e, err2 := base64.RawURLEncoding.DecodeString(k.E)
		if err1 != nil || err2 != nil || len(e) == 0 || len(e) > 4 {
			continue
		}
		exp := int(new(big.Int).SetBytes(e).Int64())
		pub := &rsa.PublicKey{N: new(big.Int).SetBytes(n), E: exp}
		if pub.N.BitLen() < 2048 {
			continue
		}
		keys[k.Kid] = pub
	}
	if len(keys) == 0 {
		return nil, errors.New("access: no usable keys")
	}
	return keys, nil
}

// DevIdentity is for running relayadmin on this Mac without Cloudflare: every
// request is the one email. The command refuses it unless the panel listens
// on loopback and its origin is http://localhost.
type DevIdentity struct{ EmailAddress string }

func (d DevIdentity) Email(*http.Request) (string, error) { return d.EmailAddress, nil }
