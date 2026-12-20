package api

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"sync"
	"testing"
	"time"

	"github.com/relayapp/relay-server/internal/devicecheck"
)

// fakeDeviceCheck keeps bit0 per token; a token is a device here.
type fakeDeviceCheck struct {
	mu   sync.Mutex
	bits map[string]bool
	down bool
}

func (f *fakeDeviceCheck) Banned(_ context.Context, token string) (bool, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.down {
		return false, context.DeadlineExceeded
	}
	if token == "garbage" {
		return false, devicecheck.ErrBadToken
	}
	return f.bits[token], nil
}

func (f *fakeDeviceCheck) SetBanned(_ context.Context, token string, banned bool) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.down {
		return context.DeadlineExceeded
	}
	f.bits[token] = banned
	return nil
}

func (f *fakeDeviceCheck) banned(token string) bool {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.bits[token]
}

func (env *testEnv) adminBan(accountID string) BanResult {
	env.t.Helper()
	rec := httptest.NewRecorder()
	env.api.AdminHandler(time.Now()).ServeHTTP(rec, httptest.NewRequest(http.MethodPost, "/accounts/"+accountID+"/ban", nil))
	if rec.Code != http.StatusOK {
		env.t.Fatalf("ban = %d %s", rec.Code, rec.Body)
	}
	var res BanResult
	_ = json.Unmarshal(rec.Body.Bytes(), &res)
	return res
}

func (env *testEnv) withDevice(token string) {
	env.header = map[string]string{deviceCheckHeader: token}
}

// A device that sent a token is marked when its account is banned, the
// account is deleted, and the phone can't sign up again; another phone can.
func TestBanMarksTheDevice(t *testing.T) {
	env := newTestEnv(t)
	dc := &fakeDeviceCheck{bits: map[string]bool{}}
	env.api.SetDeviceCheck(dc, false)

	env.withDevice("phone-a")
	alice := env.registerAs(uniqueUsername("ban"), "password-alice")
	env.doJSON("GET", "/v1/keys/count", alice.authUser(), alice.password, nil, http.StatusOK, nil)

	if res := env.adminBan(alice.accountID); !res.Deleted || res.Pending != 0 {
		t.Fatalf("ban = %+v, want deleted", res)
	}
	if !dc.banned("phone-a") {
		t.Fatal("the device wasn't marked")
	}
	env.doJSON("GET", "/v1/keys/count", alice.authUser(), alice.password, nil, http.StatusUnauthorized, nil)

	// Reinstalled: same phone, new account.
	var e struct {
		Error string `json:"error"`
	}
	env.doJSON("POST", "/v1/accounts", "", "", map[string]string{"username": uniqueUsername("again"), "password": "password-again"},
		http.StatusForbidden, &e)
	if e.Error != errDeviceNotAllowed {
		t.Fatalf("error = %q", e.Error)
	}
	env.withDevice("phone-b")
	env.registerAs(uniqueUsername("other"), "password-other")
	// Older builds send no token and still get in (until -require-device-check).
	env.header = nil
	env.registerAs(uniqueUsername("old"), "password-old")
}

// A device with no token yet is marked on its next request that carries
// one; then the account is deleted.
func TestBanPendingUntilTheDeviceReturns(t *testing.T) {
	env := newTestEnv(t)
	dc := &fakeDeviceCheck{bits: map[string]bool{}}
	env.api.SetDeviceCheck(dc, false)
	env.header = nil
	bob := env.registerAs(uniqueUsername("pend"), "password-bob")

	if res := env.adminBan(bob.accountID); res.Deleted || res.Pending != 1 {
		t.Fatalf("ban = %+v, want 1 pending", res)
	}
	// Suspended meanwhile.
	env.doJSON("GET", "/v1/keys/count", bob.authUser(), bob.password, nil, http.StatusForbidden, nil)

	env.withDevice("phone-c")
	env.doJSON("GET", "/v1/keys/count", bob.authUser(), bob.password, nil, http.StatusForbidden, nil)
	if !dc.banned("phone-c") {
		t.Fatal("the device wasn't marked when it came back")
	}
	deadline := time.Now().Add(5 * time.Second)
	for {
		if exists, _ := env.api.store.AccountExists(bob.accountID); !exists {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("the account wasn't deleted after its last device was marked")
		}
		time.Sleep(50 * time.Millisecond)
	}
}

// A banned phone can't use an account it was already signed in to.
func TestBannedDeviceOnAnotherAccount(t *testing.T) {
	env := newTestEnv(t)
	dc := &fakeDeviceCheck{bits: map[string]bool{"phone-d": true}}
	env.api.SetDeviceCheck(dc, false)
	carol := env.registerAs(uniqueUsername("other"), "password-carol")
	env.withDevice("phone-d")
	env.doJSON("GET", "/v1/keys/count", carol.authUser(), carol.password, nil, http.StatusForbidden, nil)
	env.header = nil
	env.doJSON("GET", "/v1/keys/count", carol.authUser(), carol.password, nil, http.StatusOK, nil)
}

func TestDeviceGateFailsOpenAndRequire(t *testing.T) {
	env := newTestEnv(t)
	dc := &fakeDeviceCheck{bits: map[string]bool{}, down: true}
	env.api.SetDeviceCheck(dc, false)
	env.withDevice("phone-e")
	env.registerAs(uniqueUsername("down"), "password-down") // Apple unreachable: let through

	dc.down = false
	env.api.SetDeviceCheck(dc, true)
	env.header = nil
	env.doJSON("POST", "/v1/accounts", "", "", map[string]string{"username": uniqueUsername("req"), "password": "password-req"}, http.StatusForbidden, nil)
	env.withDevice("garbage")
	env.doJSON("POST", "/v1/accounts", "", "", map[string]string{"username": uniqueUsername("req"), "password": "password-req"}, http.StatusForbidden, nil)
	env.withDevice("phone-f")
	env.registerAs(uniqueUsername("req"), "password-req")
}

func (env *testEnv) adminBlockDevices(accountID string, devices ...uint32) (int, DeviceBlockResult) {
	env.t.Helper()
	body, _ := json.Marshal(map[string]any{"devices": devices})
	rec := httptest.NewRecorder()
	env.api.AdminHandler(time.Now()).ServeHTTP(rec, httptest.NewRequest(http.MethodPost, "/accounts/"+accountID+"/block-devices", bytes.NewReader(body)))
	var res DeviceBlockResult
	_ = json.Unmarshal(rec.Body.Bytes(), &res)
	return rec.Code, res
}

// Blocking a device leaves its account alone: the phone is refused and
// marked with Apple, and the account isn't suspended or deleted.
func TestBlockDevices(t *testing.T) {
	env := newTestEnv(t)
	dc := &fakeDeviceCheck{bits: map[string]bool{}}
	env.api.SetDeviceCheck(dc, false)

	env.withDevice("phone-e")
	dave := env.registerAs(uniqueUsername("blk"), "password-dave")
	env.doJSON("GET", "/v1/keys/count", dave.authUser(), dave.password, nil, http.StatusOK, nil)
	if code, res := env.adminBlockDevices(dave.accountID, 1); code != http.StatusOK || res.Marked != 1 || res.Pending != 0 {
		t.Fatalf("block = %d %+v", code, res)
	}
	if !dc.banned("phone-e") {
		t.Fatal("the phone wasn't marked")
	}
	env.doJSON("GET", "/v1/keys/count", dave.authUser(), dave.password, nil, http.StatusForbidden, nil)
	env.header = nil // refused without a token too
	env.doJSON("GET", "/v1/keys/count", dave.authUser(), dave.password, nil, http.StatusForbidden, nil)
	dev, err := env.api.store.DeviceByID(dave.accountID, 1)
	if err != nil || dev.Suspended || dev.BanPending {
		t.Fatalf("account touched: %+v, %v", dev, err)
	}
	// An approved review clears Apple's bit; the next token lets it back in.
	_ = dc.SetBanned(context.Background(), "phone-e", false)
	env.doJSON("GET", "/v1/keys/count", dave.authUser(), dave.password, nil, http.StatusForbidden, nil) // no token yet
	env.withDevice("phone-e")
	env.doJSON("GET", "/v1/keys/count", dave.authUser(), dave.password, nil, http.StatusOK, nil)
	env.header = nil
	env.doJSON("GET", "/v1/keys/count", dave.authUser(), dave.password, nil, http.StatusOK, nil)
	if code, _ := env.adminBlockDevices(dave.accountID, 9); code != http.StatusNotFound {
		t.Fatalf("unknown device = %d", code)
	}

	// No token yet: refused now, marked when it sends one.
	erin := env.registerAs(uniqueUsername("blk"), "password-erin")
	if code, res := env.adminBlockDevices(erin.accountID, 1); code != http.StatusOK || res.Pending != 1 {
		t.Fatalf("block = %d %+v", code, res)
	}
	env.doJSON("GET", "/v1/keys/count", erin.authUser(), erin.password, nil, http.StatusForbidden, nil)
	env.withDevice("phone-f")
	env.doJSON("GET", "/v1/keys/count", erin.authUser(), erin.password, nil, http.StatusForbidden, nil)
	if !dc.banned("phone-f") {
		t.Fatal("the pending device wasn't marked when it came back")
	}

	// Another phone can still sign up.
	env.withDevice("phone-g")
	env.registerAs(uniqueUsername("blk"), "password-frank")
}

// An admin can undo a block: Apple's bit is cleared and the device is let
// back in at once.
func TestUnblockDevices(t *testing.T) {
	env := newTestEnv(t)
	dc := &fakeDeviceCheck{bits: map[string]bool{}}
	env.api.SetDeviceCheck(dc, false)
	env.withDevice("phone-h")
	gina := env.registerAs(uniqueUsername("unb"), "password-gina")
	env.doJSON("GET", "/v1/keys/count", gina.authUser(), gina.password, nil, http.StatusOK, nil)
	env.adminBlockDevices(gina.accountID, 1)
	env.doJSON("GET", "/v1/keys/count", gina.authUser(), gina.password, nil, http.StatusForbidden, nil)

	body, _ := json.Marshal(map[string]any{"devices": []uint32{1}})
	rec := httptest.NewRecorder()
	env.api.AdminHandler(time.Now()).ServeHTTP(rec, httptest.NewRequest(http.MethodPost, "/accounts/"+gina.accountID+"/unblock-devices", bytes.NewReader(body)))
	var res DeviceUnblockResult
	_ = json.Unmarshal(rec.Body.Bytes(), &res)
	if rec.Code != http.StatusOK || res.Cleared != 1 {
		t.Fatalf("unblock = %d %+v", rec.Code, res)
	}
	if dc.banned("phone-h") {
		t.Fatal("Apple's bit wasn't cleared")
	}
	env.doJSON("GET", "/v1/keys/count", gina.authUser(), gina.password, nil, http.StatusOK, nil)
	env.header = nil
	env.doJSON("GET", "/v1/keys/count", gina.authUser(), gina.password, nil, http.StatusOK, nil)

	rec = httptest.NewRecorder()
	env.api.AdminHandler(time.Now()).ServeHTTP(rec, httptest.NewRequest(http.MethodPost, "/accounts/"+gina.accountID+"/unblock-devices", bytes.NewReader(body)))
	if rec.Code != http.StatusNotFound {
		t.Fatalf("unblocking an unblocked device = %d", rec.Code)
	}
}

func (env *testEnv) adminSuspend(accountID, rule string) (int, []byte) {
	env.t.Helper()
	body, _ := json.Marshal(map[string]string{"rule": rule})
	rec := httptest.NewRecorder()
	env.api.AdminHandler(time.Now()).ServeHTTP(rec, httptest.NewRequest(http.MethodPost, "/accounts/"+accountID+"/suspend", bytes.NewReader(body)))
	return rec.Code, rec.Body.Bytes()
}

// Suspending for child safety or terrorism also blocks the account's
// phones, so they can't make a new account while it's looked into; other
// rules leave the phones alone.
func TestChildSafetySuspensionBlocksDevices(t *testing.T) {
	env := newTestEnv(t)
	dc := &fakeDeviceCheck{bits: map[string]bool{}}
	env.api.SetDeviceCheck(dc, false)

	env.withDevice("phone-cs")
	ivan := env.registerAs(uniqueUsername("cs"), "password-ivan")
	env.doJSON("GET", "/v1/keys/count", ivan.authUser(), ivan.password, nil, http.StatusOK, nil)
	code, body := env.adminSuspend(ivan.accountID, "child_safety")
	var res DeviceBlockResult
	if code != http.StatusOK || json.Unmarshal(body, &res) != nil || res.Marked != 1 || res.Pending != 0 {
		t.Fatalf("suspend = %d %s", code, body)
	}
	if !dc.banned("phone-cs") {
		t.Fatal("the phone wasn't marked")
	}
	dev, err := env.api.store.DeviceByID(ivan.accountID, 1)
	if err != nil || !dev.Suspended || !dev.DeviceBlocked {
		t.Fatalf("device = %+v, %v", dev, err)
	}
	var e struct {
		Error string `json:"error"`
	}
	env.doJSON("POST", "/v1/accounts", "", "", map[string]string{"username": uniqueUsername("again"), "password": "password-again"},
		http.StatusForbidden, &e)
	if e.Error != errDeviceNotAllowed {
		t.Fatalf("new account on the phone: %q", e.Error)
	}
	// Unsuspending leaves the phone blocked.
	rec := httptest.NewRecorder()
	env.api.AdminHandler(time.Now()).ServeHTTP(rec, httptest.NewRequest(http.MethodPost, "/accounts/"+ivan.accountID+"/unsuspend", nil))
	if rec.Code != http.StatusNoContent {
		t.Fatalf("unsuspend = %d", rec.Code)
	}
	env.doJSON("GET", "/v1/keys/count", ivan.authUser(), ivan.password, nil, http.StatusForbidden, nil)

	// A terrorism suspension without a token: refused now, marked later.
	env.header = nil
	judy := env.registerAs(uniqueUsername("tr"), "password-judy")
	code, body = env.adminSuspend(judy.accountID, "terrorism")
	if code != http.StatusOK || json.Unmarshal(body, &res) != nil || res.Pending != 1 {
		t.Fatalf("suspend = %d %s", code, body)
	}

	// Spam: suspended, phone untouched.
	env.withDevice("phone-sp")
	kim := env.registerAs(uniqueUsername("sp"), "password-kim")
	env.doJSON("GET", "/v1/keys/count", kim.authUser(), kim.password, nil, http.StatusOK, nil)
	if code, body := env.adminSuspend(kim.accountID, "spam"); code != http.StatusNoContent {
		t.Fatalf("suspend = %d %s", code, body)
	}
	if dc.banned("phone-sp") {
		t.Fatal("a spam suspension marked the phone")
	}
	dev, err = env.api.store.DeviceByID(kim.accountID, 1)
	if err != nil || !dev.Suspended || dev.DeviceBlocked {
		t.Fatalf("device = %+v, %v", dev, err)
	}
}
