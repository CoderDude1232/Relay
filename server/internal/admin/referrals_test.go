package admin

import (
	"net/http"
	"net/url"
	"strings"
	"testing"
)

func TestReportReferral(t *testing.T) {
	h, b := signedInWithReport(t)
	path := "/reports/" + reportID
	csrf := b.csrf(path)
	post := func(v url.Values) int {
		resp, _ := b.postForm(path+"/referral", v)
		return resp.StatusCode
	}
	for name, v := range map[string]url.Values{
		"unknown kind":       {"csrf": {csrf}, "kind": {"email"}, "agency": {"police"}},
		"unknown agency":     {"csrf": {csrf}, "kind": {"refer"}, "agency": {"fbi"}},
		"danger agency":      {"csrf": {csrf}, "kind": {"refer"}, "agency": {"000"}},
		"other with no note": {"csrf": {csrf}, "kind": {"refer"}, "agency": {"other"}},
		"long reference":     {"csrf": {csrf}, "kind": {"refer"}, "agency": {"police"}, "reference": {strings.Repeat("x", 101)}},
	} {
		if got := post(v); got != http.StatusBadRequest {
			t.Fatalf("%s = %d, want 400", name, got)
		}
	}
	if got := post(url.Values{"csrf": {"wrong"}, "kind": {"refer"}, "agency": {"police"}}); got != http.StatusForbidden {
		t.Fatalf("bad csrf = %d, want 403", got)
	}
	if n := len(h.store.actions()); n == 0 || h.store.actions()[n-1] == ActionReportReferred {
		t.Fatal("a refused referral was recorded")
	}

	if got := post(url.Values{"csrf": {csrf}, "kind": {"danger"}, "agency": {"000"}, "reference": {"E123"},
		"note": {"line one\nline two"}}); got != http.StatusSeeOther {
		t.Fatalf("danger call = %d", got)
	}
	last := h.store.audit[len(h.store.audit)-1]
	if last.Action != ActionDangerReported || last.Target != reportID ||
		last.Detail != "Triple Zero (000) · ref E123 · line one line two · against @troll 5b1f0a9e" {
		t.Fatalf("audit = %+v", last)
	}
	if got := post(url.Values{"csrf": {csrf}, "kind": {"refer"}, "agency": {"esafety"}}); got != http.StatusSeeOther {
		t.Fatalf("referral = %d", got)
	}
	if last := h.store.audit[len(h.store.audit)-1]; last.Action != ActionReportReferred || last.Detail != "eSafety Commissioner · against @troll 5b1f0a9e" {
		t.Fatalf("audit = %+v", last)
	}

	_, page := b.do(http.MethodGet, path, nil, "")
	if !strings.Contains(page, "2 recorded") || !strings.Contains(page, "Triple Zero (000) · ref E123") {
		t.Fatal("recorded referrals not shown on the report")
	}
	// The summary leaves messages out until the content is opened.
	if strings.Contains(page, "secret message") || !strings.Contains(page, "username @troll, account id 5b1f0a9e-1111") {
		t.Fatal("summary wrong before the content was opened")
	}
	_, page = b.postForm(path+"/content", url.Values{"csrf": {csrf}})
	if !strings.Contains(page, "Message 1: &lt;b&gt;secret message&lt;/b&gt;") {
		t.Fatal("summary missing the forwarded message once opened")
	}
}

func TestReferralNotRecordedWithoutAudit(t *testing.T) {
	h, b := signedInWithReport(t)
	csrf := b.csrf("/reports/" + reportID)
	h.store.mu.Lock()
	h.store.failAudit = true
	before := len(h.store.audit)
	h.store.mu.Unlock()
	_, page := b.postForm("/reports/"+reportID+"/referral", url.Values{"csrf": {csrf}, "kind": {"refer"}, "agency": {"police"}})
	if !strings.Contains(page, "referral wasn&#39;t recorded") {
		t.Fatal("no error shown when the referral couldn't be logged")
	}
	if len(h.store.audit) != before {
		t.Fatal("referral recorded although the audit write failed")
	}
}

func TestReferralAgenciesByReason(t *testing.T) {
	if a := referralAgencies("child_safety"); a[0].Key != "ncmec" || a[1].Key != "accce" {
		t.Fatalf("child safety agencies = %+v", a)
	}
	if a := referralAgencies("terrorism"); a[0].Key != "tat" {
		t.Fatalf("terrorism agencies = %+v", a)
	}
	if !urgentReason("violence") || urgentReason("spam") {
		t.Fatal("urgent reasons wrong")
	}
}
