// Package devicecheck talks to Apple's DeviceCheck service: two bits Apple
// keeps per physical device for our developer team, which stay set when the
// app is deleted and reinstalled. Relay uses bit0 for "this iPhone is
// banned" (docs/ADMIN_PANEL.md, stage 3b); bit1 is unused.
//
// The app sends a token from DCDevice.generateToken; the token identifies
// nothing to us and is only usable with Apple. The relay authenticates with
// an ES256 JWT signed by a .p8 key that has DeviceCheck enabled.
package devicecheck

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"strings"
	"sync"
	"time"
)

const (
	hostProduction  = "https://api.devicecheck.apple.com"
	hostDevelopment = "https://api.development.devicecheck.apple.com"
	// MaxTokenLen bounds a token from a client before it's sent to Apple.
	MaxTokenLen = 8192
)

// ErrBadToken: Apple couldn't read the device token (malformed, expired, or
// from the other environment).
var ErrBadToken = errors.New("devicecheck: bad device token")

// Client queries and updates the bits.
type Client struct {
	keyID, teamID string
	key           *ecdsa.PrivateKey
	hosts         []string
	http          *http.Client

	mu       sync.Mutex
	jwt      string
	jwtIssAt time.Time
}

// New loads the .p8 key. allowDevelopment also accepts tokens from
// Xcode-installed builds, which Apple keeps in a separate environment: a
// token the production service can't read is retried there.
func New(keyPath, keyID, teamID string, allowDevelopment bool) (*Client, error) {
	if keyID == "" || teamID == "" {
		return nil, errors.New("devicecheck: key id and team id are required")
	}
	pemBytes, err := os.ReadFile(keyPath)
	if err != nil {
		return nil, fmt.Errorf("read devicecheck key: %w", err)
	}
	block, _ := pem.Decode(pemBytes)
	if block == nil {
		return nil, errors.New("devicecheck key is not valid PEM")
	}
	parsed, err := x509.ParsePKCS8PrivateKey(block.Bytes)
	if err != nil {
		return nil, fmt.Errorf("parse devicecheck key: %w", err)
	}
	key, ok := parsed.(*ecdsa.PrivateKey)
	if !ok {
		return nil, errors.New("devicecheck key is not an ECDSA key")
	}
	hosts := []string{hostProduction}
	if allowDevelopment {
		hosts = append(hosts, hostDevelopment)
	}
	return newClient(key, keyID, teamID, hosts), nil
}

func newClient(key *ecdsa.PrivateKey, keyID, teamID string, hosts []string) *Client {
	return &Client{keyID: keyID, teamID: teamID, key: key, hosts: hosts,
		http: &http.Client{Timeout: 5 * time.Second}}
}

// Banned reports bit0 for the device the token came from. A device Apple has
// no bits for is not banned.
func (c *Client) Banned(ctx context.Context, token string) (bool, error) {
	banned, _, err := c.Query(ctx, token)
	return banned, err
}

// Query is Banned plus the month Apple last changed the bits (YYYY-MM, ""
// if never).
func (c *Client) Query(ctx context.Context, token string) (banned bool, month string, err error) {
	body, err := c.call(ctx, "/v1/query_two_bits", token, nil)
	if err != nil {
		return false, "", err
	}
	// "Bit State Not Found" comes back as a 200 with a plain-text body.
	if !bytes.HasPrefix(bytes.TrimSpace(body), []byte("{")) {
		return false, "", nil
	}
	var bits struct {
		Bit0       bool   `json:"bit0"`
		LastUpdate string `json:"last_update_time"`
	}
	if err := json.Unmarshal(body, &bits); err != nil {
		return false, "", fmt.Errorf("devicecheck: query answer: %w", err)
	}
	return bits.Bit0, bits.LastUpdate, nil
}

// SetBanned sets or clears bit0 for the device the token came from.
func (c *Client) SetBanned(ctx context.Context, token string, banned bool) error {
	_, err := c.call(ctx, "/v1/update_two_bits", token, map[string]any{"bit0": banned})
	return err
}

func (c *Client) call(ctx context.Context, path, token string, extra map[string]any) ([]byte, error) {
	token = strings.TrimSpace(token)
	if token == "" || len(token) > MaxTokenLen || strings.ContainsAny(token, "\r\n") {
		return nil, ErrBadToken
	}
	var lastErr error
	for _, host := range c.hosts {
		body, status, err := c.post(ctx, host+path, token, extra)
		if err != nil {
			return nil, err
		}
		if status == http.StatusOK {
			return body, nil
		}
		if status == http.StatusBadRequest && strings.Contains(strings.ToLower(string(body)), "device token") {
			lastErr = ErrBadToken // maybe the other environment's
			continue
		}
		return nil, fmt.Errorf("devicecheck %s: %d %s", path, status, strings.TrimSpace(string(body)))
	}
	return nil, lastErr
}

func (c *Client) post(ctx context.Context, url, token string, extra map[string]any) ([]byte, int, error) {
	payload := map[string]any{
		"device_token":   token,
		"transaction_id": transactionID(),
		"timestamp":      time.Now().UnixMilli(),
	}
	for k, v := range extra {
		payload[k] = v
	}
	data, err := json.Marshal(payload)
	if err != nil {
		return nil, 0, err
	}
	jwt, err := c.authToken()
	if err != nil {
		return nil, 0, err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, url, bytes.NewReader(data))
	if err != nil {
		return nil, 0, err
	}
	req.Header.Set("Authorization", "Bearer "+jwt)
	req.Header.Set("Content-Type", "application/json")
	resp, err := c.http.Do(req)
	if err != nil {
		return nil, 0, err
	}
	defer resp.Body.Close()
	body, err := io.ReadAll(io.LimitReader(resp.Body, 1<<14))
	return body, resp.StatusCode, err
}

func transactionID() string {
	b := make([]byte, 16)
	_, _ = rand.Read(b)
	return hex.EncodeToString(b)
}

// authToken returns a cached JWT, refreshed well inside Apple's 1-hour limit.
func (c *Client) authToken() (string, error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.jwt != "" && time.Since(c.jwtIssAt) < 45*time.Minute {
		return c.jwt, nil
	}
	now := time.Now()
	header := b64url(fmt.Appendf(nil, `{"alg":"ES256","kid":%q}`, c.keyID))
	claims := b64url(fmt.Appendf(nil, `{"iss":%q,"iat":%d}`, c.teamID, now.Unix()))
	input := header + "." + claims
	digest := sha256.Sum256([]byte(input))
	r, s, err := ecdsa.Sign(rand.Reader, c.key, digest[:])
	if err != nil {
		return "", err
	}
	sig := make([]byte, 64) // JWS ES256: R‖S, 32 bytes each
	r.FillBytes(sig[:32])
	s.FillBytes(sig[32:])
	c.jwt, c.jwtIssAt = input+"."+b64url(sig), now
	return c.jwt, nil
}

func b64url(b []byte) string { return base64.RawURLEncoding.EncodeToString(b) }
