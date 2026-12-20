package api

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/relayapp/relay-server/internal/oprf"
	"github.com/relayapp/relay-server/internal/store"
)

func uniqueUsername(prefix string) string {
	var b [4]byte
	rand.Read(b[:])
	return prefix + "-" + hex.EncodeToString(b[:])
}

// TestDeleteAccount: an account deletes itself; its live WebSocket is closed,
// its credentials stop authenticating, and its username is free again.
func TestDeleteAccount(t *testing.T) {
	env := newTestEnv(t)
	name := uniqueUsername("delme")
	alice := env.registerAs(name, "password-alice")
	alice.uploadKeys(5)
	ws := alice.connectWS()

	env.doJSON("DELETE", "/v1/accounts/me", alice.authUser(), alice.password, nil, http.StatusNoContent, nil)

	// The live socket is torn down by the server.
	ws.conn.SetReadDeadline(time.Now().Add(5 * time.Second))
	if _, _, err := ws.conn.ReadMessage(); err == nil {
		t.Fatal("websocket still open after account deletion")
	} else if strings.Contains(err.Error(), "timeout") {
		t.Fatalf("websocket was not closed: %v", err)
	}

	// Its credentials stop authenticating.
	env.doJSON("GET", "/v1/keys/count", alice.authUser(), alice.password, nil, http.StatusUnauthorized, nil)
	env.doJSON("DELETE", "/v1/accounts/me", alice.authUser(), alice.password, nil, http.StatusUnauthorized, nil)

	// Without a release key (no OPRF) there is no reuse cooldown: the
	// username is released and can be registered again right away.
	var avail struct {
		Available bool `json:"available"`
	}
	env.doJSON("GET", "/v1/usernames/"+name+"/available", "", "", nil, http.StatusOK, &avail)
	if !avail.Available {
		t.Fatal("deleted account's username is still reported taken")
	}
	again := env.registerAs(name, "password-again")
	if again.accountID == alice.accountID {
		t.Fatal("re-registration reused the deleted account id")
	}
}

// TestDeleteAccountRetriesSupabaseDeletion: when Supabase can't be reached at
// deletion time the linked user stays queued, and a later retry deletes it.
func TestDeleteAccountRetriesSupabaseDeletion(t *testing.T) {
	env := newTestEnv(t)
	stubSupabase(env)
	var mu sync.Mutex
	down := true
	var deleted []string
	admin := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		defer mu.Unlock()
		if r.Method != http.MethodDelete || !strings.HasPrefix(r.URL.Path, "/auth/v1/admin/users/") {
			w.WriteHeader(http.StatusNotFound)
			return
		}
		if down {
			w.WriteHeader(http.StatusServiceUnavailable)
			return
		}
		deleted = append(deleted, strings.TrimPrefix(r.URL.Path, "/auth/v1/admin/users/"))
		w.WriteHeader(http.StatusOK)
	}))
	t.Cleanup(admin.Close)
	env.api.SetSupabaseAuth(admin.URL, "anon")
	env.api.SetSupabaseServiceKey("service")

	sfx := uniqueUsername("")
	uid := "del-u" + sfx
	name := "delsb" + strings.ReplaceAll(sfx, "-", "")
	var resp struct {
		AccountID string `json:"accountId"`
		DeviceID  uint32 `json:"deviceId"`
	}
	env.doJSON("POST", "/v1/accounts", "", "", map[string]string{
		"username": name, "password": "device-pw-1", "supabaseAccessToken": uid + "|d" + sfx + "@x.com|0",
	}, http.StatusCreated, &resp)
	c := &client{env: env, username: name, accountID: resp.AccountID, deviceID: resp.DeviceID, password: "device-pw-1"}
	env.clients[c.authUser()] = c
	c.uploadDeviceAuthKey()

	// Supabase is down: the account still goes, the user stays queued.
	env.doJSON("DELETE", "/v1/accounts/me", c.authUser(), c.password, nil, http.StatusNoContent, nil)
	pending := func() bool {
		ids, err := env.api.store.PendingSupabaseDeletions(1000)
		if err != nil {
			t.Fatal(err)
		}
		for _, id := range ids {
			if id == uid {
				return true
			}
		}
		return false
	}
	if !pending() {
		t.Fatal("supabase user not queued after a failed delete")
	}

	mu.Lock()
	down = false
	mu.Unlock()
	env.api.RetrySupabaseDeletions(context.Background())
	mu.Lock()
	gotDeleted := strings.Join(deleted, ",")
	mu.Unlock()
	if !strings.Contains(gotDeleted, uid) {
		t.Fatalf("retry did not delete the supabase user (deleted %q)", gotDeleted)
	}
	if pending() {
		t.Fatal("supabase user still queued after a successful retry")
	}
}

// TestUsernameReuseCooldown: with the cooldown enabled (OPRF configured), a
// released username can't be taken by another account, neither after a
// rename nor after account deletion, while the renaming account may take its
// own old name back. Expiry is covered by the store test.
func TestUsernameReuseCooldown(t *testing.T) {
	env := newTestEnv(t)
	key, err := oprf.Generate()
	if err != nil {
		t.Fatal(err)
	}
	if err := env.api.SetOPRF(key); err != nil {
		t.Fatal(err)
	}
	available := func(name string) bool {
		var avail struct {
			Available bool `json:"available"`
		}
		env.doJSON("GET", "/v1/usernames/"+name+"/available", "", "", nil, http.StatusOK, &avail)
		return avail.Available
	}

	old := uniqueUsername("cool")
	alice := env.registerAs(old, "password-alice")
	bob := env.register("cool-bob", "password-bob")
	env.doJSON("PUT", "/v1/accounts/me/username", alice.authUser(), alice.password,
		map[string]string{"username": uniqueUsername("cool-new")}, http.StatusNoContent, nil)
	if available(old) || available(strings.ToUpper(old)) {
		t.Fatal("renamed-away username reported available during the cooldown")
	}
	env.doJSON("PUT", "/v1/accounts/me/username", bob.authUser(), bob.password,
		map[string]string{"username": old}, http.StatusConflict, nil)
	env.doJSON("POST", "/v1/accounts", "", "",
		map[string]string{"username": strings.ToUpper(old), "password": "password-carol"}, http.StatusConflict, nil)
	// The original owner may reclaim it.
	env.doJSON("PUT", "/v1/accounts/me/username", alice.authUser(), alice.password,
		map[string]string{"username": old}, http.StatusNoContent, nil)

	// Deleting the account blocks the name for everyone.
	env.doJSON("DELETE", "/v1/accounts/me", alice.authUser(), alice.password, nil, http.StatusNoContent, nil)
	if available(old) {
		t.Fatal("deleted account's username reported available during the cooldown")
	}
	env.doJSON("POST", "/v1/accounts", "", "",
		map[string]string{"username": old, "password": "password-dave"}, http.StatusConflict, nil)
}

// TestReports covers validation, success, and the deletion semantics: reports
// an account filed are removed with it; reports against it are kept.
func TestReports(t *testing.T) {
	env := newTestEnv(t)
	alice := env.registerAs(uniqueUsername("rep-alice"), "password-alice")
	bob := env.registerAs(uniqueUsername("rep-bob"), "password-bob")

	post := func(c *client, body map[string]any, want int) {
		t.Helper()
		env.doJSON("POST", "/v1/reports", c.authUser(), c.password, body, want, nil)
	}

	post(alice, map[string]any{"reportedAccount": bob.accountID, "reason": "bogus"}, http.StatusBadRequest)
	post(alice, map[string]any{"reportedAccount": alice.accountID, "reason": "spam"}, http.StatusBadRequest)
	post(alice, map[string]any{"reportedAccount": "00000000-0000-4000-8000-000000000000", "reason": "spam"}, http.StatusNotFound)
	post(alice, map[string]any{"reportedAccount": bob.accountID, "reason": "spam", "details": strings.Repeat("x", 2001)}, http.StatusBadRequest)
	post(alice, map[string]any{"reportedAccount": bob.accountID, "reason": "spam", "messages": make([]string, 11)}, http.StatusBadRequest)
	post(alice, map[string]any{"reportedAccount": bob.accountID, "reason": "spam", "messages": []string{strings.Repeat("y", 4001)}}, http.StatusBadRequest)

	post(alice, map[string]any{
		"reportedAccount": bob.accountID,
		"reason":          "harassment",
		"details":         "keeps messaging me",
		"messages":        []string{"forwarded message 1", "forwarded message 2"},
	}, http.StatusNoContent)
	post(bob, map[string]any{"reportedAccount": alice.accountID, "reason": "other"}, http.StatusNoContent)

	reports, err := env.api.store.ReportsAgainst(bob.accountID)
	if err != nil {
		t.Fatal(err)
	}
	if len(reports) != 1 || reports[0].ReporterAccount != alice.accountID || reports[0].Reason != "harassment" ||
		reports[0].Messages != `["forwarded message 1","forwarded message 2"]` {
		t.Fatalf("stored report: %+v", reports)
	}

	// Alice deletes her account: the report she filed goes, the one against her stays.
	env.doJSON("DELETE", "/v1/accounts/me", alice.authUser(), alice.password, nil, http.StatusNoContent, nil)
	if reports, _ := env.api.store.ReportsAgainst(bob.accountID); len(reports) != 0 {
		t.Fatalf("report filed by deleted account survived: %+v", reports)
	}
	if reports, _ := env.api.store.ReportsAgainst(alice.accountID); len(reports) != 1 {
		t.Fatalf("report against deleted account was removed: %+v", reports)
	}

	// Rate limit: 20 per reporter per 24h (bob has used 1).
	carol := env.registerAs(uniqueUsername("rep-carol"), "password-carol")
	for i := 0; i < 19; i++ {
		post(bob, map[string]any{"reportedAccount": carol.accountID, "reason": "spam"}, http.StatusNoContent)
	}
	post(bob, map[string]any{"reportedAccount": carol.accountID, "reason": "spam"}, http.StatusTooManyRequests)
}

// An anonymous report is stored without its reporter, and the new reasons
// from the app's safety cards are accepted.
func TestAnonymousReport(t *testing.T) {
	env := newTestEnv(t)
	dana := env.registerAs(uniqueUsername("anon-dana"), "password-dana")
	eve := env.registerAs(uniqueUsername("anon-eve"), "password-eve")
	env.doJSON("POST", "/v1/reports", dana.authUser(), dana.password, map[string]any{
		"reportedAccount": eve.accountID, "reason": "child_safety", "anonymous": true,
		"messages": []string{"forwarded"},
	}, http.StatusNoContent, nil)
	env.doJSON("POST", "/v1/reports", dana.authUser(), dana.password, map[string]any{
		"reportedAccount": eve.accountID, "reason": "violence",
	}, http.StatusNoContent, nil)
	reports, err := env.api.store.ReportsAgainst(eve.accountID)
	if err != nil || len(reports) != 2 {
		t.Fatalf("reports = %+v, %v", reports, err)
	}
	if reports[0].ReporterAccount != "" || reports[0].Reason != "child_safety" {
		t.Fatalf("anonymous report kept its reporter: %+v", reports[0])
	}
	if reports[1].ReporterAccount != dana.accountID {
		t.Fatalf("named report lost its reporter: %+v", reports[1])
	}
	// Deleting the reporter's account leaves the anonymous one: nothing links it.
	env.doJSON("DELETE", "/v1/accounts/me", dana.authUser(), dana.password, nil, http.StatusNoContent, nil)
	if reports, _ := env.api.store.ReportsAgainst(eve.accountID); len(reports) != 1 || reports[0].ReporterAccount != "" {
		t.Fatalf("after the reporter left: %+v", reports)
	}
}

func TestReportAttachments(t *testing.T) {
	env := newTestEnv(t)
	fay := env.registerAs(uniqueUsername("att-fay"), "password-fay")
	gus := env.registerAs(uniqueUsername("att-gus"), "password-gus")
	sum := strings.Repeat("ab", 32)
	one := 1
	// A spam report keeps a copy of the photo.
	env.doJSON("POST", "/v1/reports", fay.authUser(), fay.password, map[string]any{
		"reportedAccount": gus.accountID, "reason": "spam", "messages": []string{"look", "(photo)"},
		"attachments": []map[string]any{{"message": one, "contentType": "image/jpeg", "size": 3, "sha256": sum, "data": []byte{1, 2, 3}}},
	}, http.StatusNoContent, nil)
	// A child-safety report may describe attachments but never carry one.
	env.doJSON("POST", "/v1/reports", fay.authUser(), fay.password, map[string]any{
		"reportedAccount": gus.accountID, "reason": "child_safety", "messages": []string{"(photo)"},
		"attachments": []map[string]any{{"message": 0, "contentType": "image/jpeg", "size": 3, "sha256": sum, "data": []byte{1, 2, 3}}},
	}, http.StatusBadRequest, nil)
	env.doJSON("POST", "/v1/reports", fay.authUser(), fay.password, map[string]any{
		"reportedAccount": gus.accountID, "reason": "child_safety", "messages": []string{"(photo)"},
		"attachments": []map[string]any{{"message": 0, "contentType": "image/jpeg", "size": 3000, "sha256": sum}},
	}, http.StatusNoContent, nil)
	// Nor may a terrorism report, which goes against another account so the
	// counts below stay as they are.
	hal := env.registerAs(uniqueUsername("att-hal"), "password-hal")
	env.doJSON("POST", "/v1/reports", fay.authUser(), fay.password, map[string]any{
		"reportedAccount": hal.accountID, "reason": "terrorism", "messages": []string{"(video)"},
		"attachments": []map[string]any{{"message": 0, "contentType": "video/mp4", "size": 3, "sha256": sum, "data": []byte{1, 2, 3}}},
	}, http.StatusBadRequest, nil)
	env.doJSON("POST", "/v1/reports", fay.authUser(), fay.password, map[string]any{
		"reportedAccount": hal.accountID, "reason": "terrorism", "messages": []string{"(video)"},
		"attachments": []map[string]any{{"message": 0, "contentType": "video/mp4", "size": 3000, "sha256": sum}},
	}, http.StatusNoContent, nil)
	// With MD5 and a photo's PDQ hash, for the known-fingerprints list.
	env.doJSON("POST", "/v1/reports", fay.authUser(), fay.password, map[string]any{
		"reportedAccount": hal.accountID, "reason": "terrorism", "messages": []string{"(photo)"},
		"attachments": []map[string]any{{"message": 0, "contentType": "image/jpeg", "size": 3000, "sha256": sum,
			"md5": "0123456789abcdef0123456789abcdef", "pdq": sum, "pdqCrops": []string{strings.Repeat("1", 64), strings.Repeat("2", 64)}}},
	}, http.StatusNoContent, nil)
	// Malformed ones are refused.
	for _, bad := range []map[string]any{
		{"message": 5, "contentType": "image/jpeg", "size": 1},
		{"contentType": "not a type", "size": 1},
		{"contentType": "image/jpeg", "size": 1, "sha256": "xyz"},
		{"contentType": "image/jpeg", "size": 1, "md5": sum},
		{"contentType": "image/jpeg", "size": 1, "pdq": "0123456789abcdef0123456789abcdef"},
		{"contentType": "image/jpeg", "size": 1, "pdqCrops": []string{sum}}, // crops without the photo's hash
		{"contentType": "image/jpeg", "size": 1, "pdq": sum, "pdqCrops": []string{"XYZ"}},
		{"contentType": "image/jpeg", "size": 1, "pdq": sum, "pdqCrops": []string{sum, sum, sum, sum, sum, sum, sum, sum, sum}},
	} {
		env.doJSON("POST", "/v1/reports", fay.authUser(), fay.password, map[string]any{
			"reportedAccount": gus.accountID, "reason": "spam", "messages": []string{"x"},
			"attachments": []map[string]any{bad},
		}, http.StatusBadRequest, nil)
	}
	reports, err := env.api.store.ReportsAgainst(gus.accountID)
	if err != nil || len(reports) != 2 {
		t.Fatalf("reports = %+v, %v", reports, err)
	}
	kept, err := env.api.store.ReportAttachments(reports[0].ID)
	if err != nil || len(kept) != 1 || kept[0].MessageIndex != 1 || string(kept[0].Data) != "\x01\x02\x03" || kept[0].SHA256 != sum {
		t.Fatalf("spam attachments = %+v, %v", kept, err)
	}
	described, err := env.api.store.ReportAttachments(reports[1].ID)
	if err != nil || len(described) != 1 || described[0].Data != nil || described[0].Size != 3000 {
		t.Fatalf("child-safety attachments = %+v, %v", described, err)
	}
	againstHal, err := env.api.store.ReportsAgainst(hal.accountID)
	if err != nil || len(againstHal) != 2 {
		t.Fatalf("reports against hal = %+v, %v", againstHal, err)
	}
	var withHashes []store.ReportAttachment
	for _, r := range againstHal {
		if a, _ := env.api.store.ReportAttachments(r.ID); len(a) == 1 && a[0].PDQ != "" {
			withHashes = a
		}
	}
	if len(withHashes) != 1 || withHashes[0].PDQ != sum || withHashes[0].MD5 != "0123456789abcdef0123456789abcdef" ||
		withHashes[0].PDQCrops != strings.Repeat("1", 64)+" "+strings.Repeat("2", 64) {
		t.Fatalf("fingerprints not stored: %+v", withHashes)
	}
}

func TestRestrictionRule(t *testing.T) {
	env := newTestEnv(t)
	hal := env.registerAs(uniqueUsername("rule-hal"), "password-hal")
	if err := env.api.store.SetAccountSuspended(hal.accountID, 1); err != nil {
		t.Fatal(err)
	}
	if err := env.api.store.SetRestrictionRule(hal.accountID, "spam"); err != nil {
		t.Fatal(err)
	}
	var body map[string]string
	env.doJSON("GET", "/v1/devices", hal.authUser(), hal.password, nil, http.StatusForbidden, &body)
	if body["error"] != "account suspended" || body["rule"] != "spam" {
		t.Fatalf("refusal = %v", body)
	}
	// Lifting the suspension forgets the rule.
	if err := env.api.store.SetAccountSuspended(hal.accountID, 0); err != nil {
		t.Fatal(err)
	}
	dev, err := env.api.store.DeviceByID(hal.accountID, 1)
	if err != nil || dev.Suspended || dev.RestrictionRule != "" {
		t.Fatalf("after unsuspending: %+v, %v", dev, err)
	}
}
