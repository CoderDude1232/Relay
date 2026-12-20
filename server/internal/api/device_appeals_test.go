package api

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"
)

func (env *testEnv) adminAppeal(id, action string) (int, AppealResult) {
	env.t.Helper()
	rec := httptest.NewRecorder()
	env.api.AdminHandler(time.Now()).ServeHTTP(rec, httptest.NewRequest(http.MethodPost, "/appeals/"+id+"/"+action, nil))
	var res AppealResult
	_ = json.Unmarshal(rec.Body.Bytes(), &res)
	return rec.Code, res
}

func TestDeviceAppeal(t *testing.T) {
	env := newTestEnv(t)
	dc := &fakeDeviceCheck{bits: map[string]bool{"sold-phone": true, "other-phone": true}}
	env.api.SetDeviceCheck(dc, false)
	appealCreateLimiter.reset()

	// Only a blocked phone can ask.
	env.withDevice("clean-phone")
	env.doJSON("POST", "/v1/device-check/appeals", "", "", map[string]string{"message": "hi"}, http.StatusConflict, nil)

	env.withDevice("sold-phone")
	var created struct{ ID, Secret string }
	env.doJSON("POST", "/v1/device-check/appeals", "", "", map[string]string{"message": "bought it second-hand"}, http.StatusCreated, &created)
	if created.ID == "" || created.Secret == "" {
		t.Fatalf("created = %+v", created)
	}
	var st struct{ Status string }
	env.doJSON("POST", "/v1/device-check/appeals/"+created.ID+"/status", "", "", map[string]string{"secret": created.Secret}, http.StatusOK, &st)
	if st.Status != "open" {
		t.Fatalf("status = %q", st.Status)
	}
	env.doJSON("POST", "/v1/device-check/appeals/"+created.ID+"/status", "", "", map[string]string{"secret": "wrong"}, http.StatusNotFound, nil)
	env.doJSON("POST", "/v1/device-check/appeals/"+created.ID+"/redeem", "", "", map[string]string{"secret": created.Secret}, http.StatusConflict, nil)

	if code, res := env.adminAppeal(created.ID, "approve"); code != http.StatusOK || !res.Cleared {
		t.Fatalf("approve = %d %+v", code, res)
	}
	if dc.banned("sold-phone") {
		t.Fatal("bit0 still set after approval")
	}
	if code, _ := env.adminAppeal(created.ID, "decline"); code != http.StatusConflict {
		t.Fatalf("deciding twice = %d", code)
	}
	// Redeemed with a fresh token (here the same phone).
	env.doJSON("POST", "/v1/device-check/appeals/"+created.ID+"/redeem", "", "", map[string]string{"secret": created.Secret}, http.StatusNoContent, nil)
	env.doJSON("POST", "/v1/device-check/appeals/"+created.ID+"/status", "", "", map[string]string{"secret": created.Secret}, http.StatusOK, &st)
	if st.Status != "redeemed" {
		t.Fatalf("status after redeem = %q", st.Status)
	}
	env.registerAs(uniqueUsername("unban"), "password-unban")

	// Declined: stays blocked.
	env.withDevice("other-phone")
	env.doJSON("POST", "/v1/device-check/appeals", "", "", map[string]string{"message": "please"}, http.StatusCreated, &created)
	if code, res := env.adminAppeal(created.ID, "decline"); code != http.StatusOK || res.Cleared {
		t.Fatalf("decline = %d %+v", code, res)
	}
	env.doJSON("POST", "/v1/device-check/appeals/"+created.ID+"/redeem", "", "", map[string]string{"secret": created.Secret}, http.StatusConflict, nil)
	if !dc.banned("other-phone") {
		t.Fatal("a declined appeal unblocked the phone")
	}
}
