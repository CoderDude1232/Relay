package api

import (
	"bytes"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"

	"github.com/relayapp/relay-server/internal/store"
)

func (env *testEnv) adminReportUpdate(reportID, body string) int {
	env.t.Helper()
	rec := httptest.NewRecorder()
	env.api.AdminHandler(time.Now()).ServeHTTP(rec, httptest.NewRequest(http.MethodPost, "/reports/"+reportID+"/update", bytes.NewReader([]byte(body))))
	return rec.Code
}

// TestReportUpdates: the panel's update reaches the reporter's connected
// device at once, as a ReportUpdate naming the report and the reported
// username, and waits for the others; anonymous reports have nobody to tell.
func TestReportUpdates(t *testing.T) {
	env := newTestEnv(t)
	ida := env.registerAs(uniqueUsername("upd-ida"), "password-ida")
	jon := env.registerAs(uniqueUsername("upd-jon"), "password-jon")
	ida.uploadKeys(5)
	env.doJSON("POST", "/v1/reports", ida.authUser(), ida.password, map[string]any{
		"reportedAccount": jon.accountID, "reason": "spam"}, http.StatusNoContent, nil)
	env.doJSON("POST", "/v1/reports", ida.authUser(), ida.password, map[string]any{
		"reportedAccount": jon.accountID, "reason": "spam", "anonymous": true}, http.StatusNoContent, nil)
	reports, err := env.api.store.ReportsAgainst(jon.accountID)
	if err != nil || len(reports) != 2 {
		t.Fatalf("reports = %+v, %v", reports, err)
	}
	named, anonymous := reports[0], reports[1]
	if named.ReporterAccount == "" {
		named, anonymous = anonymous, named
	}

	ws := ida.connectWS()
	if code := env.adminReportUpdate(named.ID, `{"status":"actioned"}`); code != http.StatusNoContent {
		t.Fatalf("update = %d", code)
	}
	var got bool
	for i := 0; i < 5 && !got; i++ {
		f := ws.readFrame()
		if u := f.GetReportUpdate(); u != nil {
			got = true
			if u.Status != "actioned" || u.ReportRef != store.ReportRef(named.ID) || u.ReportedUsername == "" || u.TimeMs == 0 {
				t.Fatalf("update frame = %+v", u)
			}
		}
	}
	if !got {
		t.Fatal("no report update frame")
	}
	if left, _ := env.api.store.TakeAccountNotices(ida.accountID, 1); len(left) != 0 {
		t.Fatalf("delivered update still queued: %+v", left)
	}

	for body, want := range map[string]int{
		`{"status":"closed"}`: http.StatusBadRequest,
		`not json`:            http.StatusBadRequest,
	} {
		if code := env.adminReportUpdate(named.ID, body); code != want {
			t.Fatalf("%s = %d, want %d", body, code, want)
		}
	}
	if code := env.adminReportUpdate(anonymous.ID, `{"status":"reviewing"}`); code != http.StatusConflict {
		t.Fatalf("anonymous = %d", code)
	}
	if code := env.adminReportUpdate("00000000-0000-4000-8000-000000000000", `{"status":"reviewing"}`); code != http.StatusNotFound {
		t.Fatalf("unknown = %d", code)
	}
}
