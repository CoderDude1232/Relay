package admin

import (
	"context"
	"os"
	"testing"
	"time"

	"github.com/go-webauthn/webauthn/webauthn"
	"github.com/relayapp/relay-server/internal/store"
)

// Runs against a throwaway database: RELAY_TEST_DSN.
func TestDB(t *testing.T) {
	dsn := os.Getenv("RELAY_TEST_DSN")
	if dsn == "" {
		t.Skip("set RELAY_TEST_DSN to run Postgres-backed admin tests")
	}
	st, err := store.Open(dsn) // creates the admin tables and views
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	ctx := context.Background()
	db, err := OpenDB(ctx, dsn)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	for _, table := range []string{"admin_audit", "admin_passkeys", "admin_enroll_tokens"} {
		if _, err := db.pool.Exec(ctx, "DELETE FROM "+table); err != nil {
			t.Fatal(err)
		}
	}

	for _, a := range []string{"one", "two", "three"} {
		if err := db.Audit(ctx, "tester", a, "", "detail "+a); err != nil {
			t.Fatal(err)
		}
	}
	entries, err := db.AllAudit(ctx)
	if err != nil || len(entries) != 3 {
		t.Fatalf("audit = %d entries, %v", len(entries), err)
	}
	if bad := VerifyChain(entries); bad != 0 {
		t.Fatalf("chain broken at %d", bad)
	}

	token := []byte(randomToken())
	if err := db.CreateEnrollToken(ctx, token, "owner@example.com", "Key", time.Now().Add(time.Minute)); err != nil {
		t.Fatal(err)
	}
	if got, err := db.EnrollToken(ctx, token); err != nil || got.Email != "owner@example.com" {
		t.Fatalf("EnrollToken = %+v, %v", got, err)
	}
	p := Passkey{CredentialID: []byte("cred-1"), Email: "owner@example.com", UserHandle: []byte("handle"),
		Credential: webauthn.Credential{ID: []byte("cred-1"), PublicKey: []byte{1, 2, 3}}, Name: "Key",
		CreatedAt: time.Now().UnixMilli()}
	if err := db.Enroll(ctx, token, p); err != nil {
		t.Fatal(err)
	}
	if err := db.Enroll(ctx, token, Passkey{CredentialID: []byte("cred-2")}); err == nil {
		t.Fatal("a token was spent twice")
	}
	got, err := db.Passkey(ctx, []byte("cred-1"))
	if err != nil || got.Name != "Key" || string(got.Credential.PublicKey) != "\x01\x02\x03" {
		t.Fatalf("Passkey = %+v, %v", got, err)
	}
	got.Credential.Authenticator.SignCount = 7
	if err := db.PasskeyUsed(ctx, got.CredentialID, got.Credential); err != nil {
		t.Fatal(err)
	}
	if again, _ := db.Passkey(ctx, []byte("cred-1")); again.Credential.Authenticator.SignCount != 7 || again.LastUsedAt == 0 {
		t.Fatalf("PasskeyUsed didn't stick: %+v", again)
	}
	if list, err := db.Passkeys(ctx, "owner@example.com"); err != nil || len(list) != 1 {
		t.Fatalf("Passkeys = %d, %v", len(list), err)
	}

	expired := []byte(randomToken())
	_ = db.CreateEnrollToken(ctx, expired, "owner@example.com", "Old", time.Now().Add(-time.Minute))
	if err := db.Enroll(ctx, expired, Passkey{CredentialID: []byte("cred-3")}); err == nil {
		t.Fatal("an expired token was spent")
	}

	if _, err := db.Totals(ctx); err != nil {
		t.Fatal(err)
	}
	if _, err := db.SignupsByDay(ctx); err != nil {
		t.Fatal(err)
	}
}
