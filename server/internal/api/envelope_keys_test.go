package api

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"net/http"
	"testing"
)

// TestEnvelopeKeys: a device publishes its envelope key (replacing the last
// one); the anonymous fetch needs the access key and returns it.
func TestEnvelopeKeys(t *testing.T) {
	env := newTestEnv(t)
	bob := env.register("bob-envkeys", "password-bob")
	bob.uploadKeys(2)
	accessKey := bytes.Repeat([]byte{0x33}, 32)
	env.doJSON("PUT", "/v1/accounts/me/access-key", bob.authUser(), bob.password,
		map[string]string{"accessKey": base64.StdEncoding.EncodeToString(accessKey)},
		http.StatusNoContent, nil)

	put := func(keyID uint32, keyLen, sigLen int, want int) {
		t.Helper()
		env.doJSON("PUT", "/v1/keys/envelope", bob.authUser(), bob.password, map[string]any{
			"keyId":     keyID,
			"publicKey": base64.StdEncoding.EncodeToString(bytes.Repeat([]byte{byte(keyID)}, keyLen)),
			"signature": base64.StdEncoding.EncodeToString(bytes.Repeat([]byte{0x01}, sigLen)),
		}, want, nil)
	}
	put(7, 1215, 64, http.StatusBadRequest)
	put(7, 1216, 63, http.StatusBadRequest)
	put(7, 1216, 64, http.StatusNoContent)
	put(9, 1216, 64, http.StatusNoContent)

	fetch := func(key []byte) (int, []map[string]json.RawMessage) {
		t.Helper()
		req, _ := http.NewRequest("GET", env.srv.URL+"/v1/keys/"+bob.accountID+"/envelope", nil)
		req.Header.Set("Relay-Access-Key", base64.StdEncoding.EncodeToString(key))
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		defer resp.Body.Close()
		var body struct {
			Devices []map[string]json.RawMessage `json:"devices"`
		}
		json.NewDecoder(resp.Body).Decode(&body)
		return resp.StatusCode, body.Devices
	}
	if code, _ := fetch(bytes.Repeat([]byte{0x44}, 32)); code != http.StatusForbidden {
		t.Fatalf("wrong access key: got %d, want 403", code)
	}
	code, devices := fetch(accessKey)
	if code != http.StatusOK || len(devices) != 1 {
		t.Fatalf("got %d with %d devices, want 200 with 1", code, len(devices))
	}
	if string(devices[0]["keyId"]) != "9" {
		t.Fatalf("keyId %s, want the replacement 9", devices[0]["keyId"])
	}
}
