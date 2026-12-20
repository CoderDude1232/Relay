package devicecheck

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
)

// fakeApple keeps bits per token, and reads only tokens with its prefix (to
// play one environment).
type fakeApple struct {
	mu     sync.Mutex
	prefix string
	bits   map[string]bool
	auth   []string
}

func (f *fakeApple) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.auth = append(f.auth, r.Header.Get("Authorization"))
	var req map[string]any
	_ = json.NewDecoder(r.Body).Decode(&req)
	tok, _ := req["device_token"].(string)
	if !strings.HasPrefix(tok, f.prefix) || req["transaction_id"] == "" || req["timestamp"] == nil {
		w.WriteHeader(http.StatusBadRequest)
		_, _ = w.Write([]byte("Missing or badly formatted device token payload"))
		return
	}
	switch r.URL.Path {
	case "/v1/query_two_bits":
		b, ok := f.bits[tok]
		if !ok {
			_, _ = w.Write([]byte("Bit State Not Found"))
			return
		}
		_ = json.NewEncoder(w).Encode(map[string]any{"bit0": b, "bit1": false, "last_update_time": "2026-12"})
	case "/v1/update_two_bits":
		f.bits[tok], _ = req["bit0"].(bool)
	}
}

func TestBits(t *testing.T) {
	key, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	prod := &fakeApple{prefix: "prod-", bits: map[string]bool{}}
	dev := &fakeApple{prefix: "dev-", bits: map[string]bool{}}
	ps, ds := httptest.NewServer(prod), httptest.NewServer(dev)
	defer ps.Close()
	defer ds.Close()
	c := newClient(key, "KEY123", "TEAM456", []string{ps.URL, ds.URL})
	ctx := context.Background()

	for _, tok := range []string{"prod-a", "dev-b"} {
		if banned, err := c.Banned(ctx, tok); err != nil || banned {
			t.Fatalf("%s: new device banned=%v err=%v", tok, banned, err)
		}
		if err := c.SetBanned(ctx, tok, true); err != nil {
			t.Fatal(err)
		}
		if banned, err := c.Banned(ctx, tok); err != nil || !banned {
			t.Fatalf("%s: after ban banned=%v err=%v", tok, banned, err)
		}
	}
	if err := c.SetBanned(ctx, "prod-a", false); err != nil {
		t.Fatal(err)
	}
	if banned, _ := c.Banned(ctx, "prod-a"); banned {
		t.Fatal("bit0 not cleared")
	}
	if _, err := c.Banned(ctx, "neither"); err != ErrBadToken {
		t.Fatalf("unreadable token err = %v", err)
	}
	if _, err := c.Banned(ctx, "prod-\nx"); err != ErrBadToken {
		t.Fatal("token with a line break sent to Apple")
	}
	if !strings.HasPrefix(prod.auth[0], "Bearer ey") || strings.Count(prod.auth[0], ".") != 2 {
		t.Fatalf("authorization = %q", prod.auth[0])
	}

	prodOnly := newClient(key, "KEY123", "TEAM456", []string{ps.URL})
	if _, err := prodOnly.Banned(ctx, "dev-b"); err != ErrBadToken {
		t.Fatal("a development token was read without -devicecheck-allow-development")
	}
}
