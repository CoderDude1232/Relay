package api

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"testing"
	"time"

	"github.com/relayapp/relay-server/internal/blob"
	"github.com/relayapp/relay-server/internal/hub"
)

func TestAdminStatus(t *testing.T) {
	blobs, err := blob.Open(filepath.Join(t.TempDir(), "blobs"), 25<<20)
	if err != nil {
		t.Fatal(err)
	}
	s := New(nil, hub.New(nil), blobs, "turn:turn.example:3478", "secret")
	s.SetPhoneVerification(nil, []string{"+61"}, 30)
	s.phone.takeDailySlot(time.Now())
	s.phone.takeDailySlot(time.Now())
	h := s.AdminHandler(time.Now().Add(-time.Hour))

	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/status", nil))
	if rec.Code != http.StatusOK {
		t.Fatalf("GET /status = %d", rec.Code)
	}
	var st AdminStatus
	if err := json.Unmarshal(rec.Body.Bytes(), &st); err != nil {
		t.Fatal(err)
	}
	if !st.TURNConfigured || st.TURNFailover || !st.TURNHealthy {
		t.Errorf("turn = configured %v failover %v healthy %v", st.TURNConfigured, st.TURNFailover, st.TURNHealthy)
	}
	if !st.PhoneConfigured || st.PhoneSentToday != 2 || st.PhoneDailyCap != 30 {
		t.Errorf("phone = %v %d/%d", st.PhoneConfigured, st.PhoneSentToday, st.PhoneDailyCap)
	}
	if st.EmailConfigured {
		t.Error("email reported configured without a mailer")
	}
	if st.Now-st.StartedAt < 3500 {
		t.Errorf("uptime %ds, want about an hour", st.Now-st.StartedAt)
	}

	for _, req := range []*http.Request{
		httptest.NewRequest(http.MethodPost, "/status", nil),
		httptest.NewRequest(http.MethodGet, "/v1/accounts", nil),
	} {
		rec := httptest.NewRecorder()
		h.ServeHTTP(rec, req)
		if rec.Code == http.StatusOK {
			t.Errorf("%s %s answered on the admin socket", req.Method, req.URL.Path)
		}
	}
}
