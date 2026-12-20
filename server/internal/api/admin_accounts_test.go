package api

import (
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

func (env *testEnv) adminPost(path string) int {
	env.t.Helper()
	rec := httptest.NewRecorder()
	env.api.AdminHandler(time.Now()).ServeHTTP(rec, httptest.NewRequest(http.MethodPost, path, nil))
	return rec.Code
}

// TestAdminSuspend: a suspended account's socket closes and its requests are
// refused, except deleting itself; unsuspending restores it.
func TestAdminSuspend(t *testing.T) {
	env := newTestEnv(t)
	alice := env.registerAs(uniqueUsername("susp"), "password-alice")
	alice.uploadKeys(5)
	ws := alice.connectWS()

	if code := env.adminPost("/accounts/" + alice.accountID + "/suspend"); code != http.StatusNoContent {
		t.Fatalf("suspend = %d", code)
	}
	ws.conn.SetReadDeadline(time.Now().Add(5 * time.Second))
	if _, _, err := ws.conn.ReadMessage(); err == nil || strings.Contains(err.Error(), "timeout") {
		t.Fatalf("websocket not closed on suspension: %v", err)
	}
	var e struct {
		Error string `json:"error"`
	}
	env.doJSON("GET", "/v1/keys/count", alice.authUser(), alice.password, nil, http.StatusForbidden, &e)
	if e.Error != errAccountSuspended {
		t.Fatalf("error = %q", e.Error)
	}

	if code := env.adminPost("/accounts/" + alice.accountID + "/unsuspend"); code != http.StatusNoContent {
		t.Fatalf("unsuspend = %d", code)
	}
	env.doJSON("GET", "/v1/keys/count", alice.authUser(), alice.password, nil, http.StatusOK, nil)

	env.adminPost("/accounts/" + alice.accountID + "/suspend")
	env.doJSON("DELETE", "/v1/accounts/me", alice.authUser(), alice.password, nil, http.StatusNoContent, nil)
}

func TestAdminDelete(t *testing.T) {
	env := newTestEnv(t)
	bob := env.registerAs(uniqueUsername("admdel"), "password-bob")
	bob.uploadKeys(5)
	if code := env.adminPost("/accounts/" + bob.accountID + "/delete"); code != http.StatusNoContent {
		t.Fatalf("delete = %d", code)
	}
	env.doJSON("GET", "/v1/keys/count", bob.authUser(), bob.password, nil, http.StatusUnauthorized, nil)
	if code := env.adminPost("/accounts/" + bob.accountID + "/delete"); code != http.StatusNotFound {
		t.Fatalf("second delete = %d, want 404", code)
	}
	if code := env.adminPost("/accounts/" + bob.accountID + "/suspend"); code != http.StatusNotFound {
		t.Fatalf("suspend a deleted account = %d, want 404", code)
	}
	if code := env.adminPost("/accounts/not-an-id/suspend"); code != http.StatusBadRequest {
		t.Fatalf("bad id = %d, want 400", code)
	}
}
