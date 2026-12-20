package api

import (
	"net/http"
	"testing"
)

// An account signed out everywhere answers bundle fetches with "no devices",
// so the sender's app can hold the message; an unknown account doesn't.
func TestKeysForAccountWithNoDevices(t *testing.T) {
	env := newTestEnv(t)
	alice := env.register("alice", "pw-alice-123")
	bob := env.register("bob", "pw-bob-123")
	bob.uploadKeys(2)
	alice.uploadKeys(2)

	var e struct {
		Error string `json:"error"`
	}
	env.doJSON("GET", "/v1/keys/"+bob.accountID, alice.authUser(), alice.password, nil, http.StatusOK, nil)
	if _, err := env.api.store.RemoveDevice(bob.accountID, bob.deviceID, bob.deviceListVersion()); err != nil {
		t.Fatal(err)
	}
	env.doJSON("GET", "/v1/keys/"+bob.accountID, alice.authUser(), alice.password, nil, http.StatusNotFound, &e)
	if e.Error != errNoDevices {
		t.Fatalf("no devices: %q", e.Error)
	}
	e.Error = ""
	env.doJSON("GET", "/v1/keys/00000000-0000-4000-8000-000000000000", alice.authUser(), alice.password, nil, http.StatusNotFound, &e)
	if e.Error == errNoDevices {
		t.Fatal("an unknown account answered as signed out")
	}
}
