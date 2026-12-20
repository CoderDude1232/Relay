package admin

import (
	"net/http"
	"net/url"
	"strings"
	"testing"
	"time"
)

const reportID = "0f8fad5b-d9cb-469f-a165-70867728950e"

func (h *harness) addReport() {
	h.store.mu.Lock()
	defer h.store.mu.Unlock()
	h.store.reports = append(h.store.reports, Report{
		ID: reportID, Reason: "harassment", Status: ReportOpen, CreatedAt: time.Now().UnixMilli(),
		ReportedAccount: "5b1f0a9e-1111-4222-8333-944455556666", ReportedUsername: "troll",
		ReporterAccount: "7c2e1b8d-aaaa-4bbb-8ccc-dddd0000eeee", ReporterUsername: "alice",
		Reported30d: 4, DetailsChars: 12, MessageCount: 1,
	})
	h.store.content[reportID] = ReportContent{Details: "keeps saying", Messages: []string{"<b>secret message</b>"}}
}

// signedInWithReport is a signed-in browser and one open report.
func signedInWithReport(t *testing.T) (*harness, *browser) {
	h := newHarness(t)
	h.addReport()
	b := h.browser(admin1)
	key := newSoftKey(t, testOrigin, "localhost")
	b.enroll(key, h.enrollToken(admin1, "Owner key"))
	if b.signIn(key) != http.StatusOK {
		t.Fatal("sign-in failed")
	}
	return h, b
}

func (b *browser) csrf(path string) string {
	b.h.t.Helper()
	_, page := b.do(http.MethodGet, path, nil, "")
	m := csrfField.FindStringSubmatch(page)
	if m == nil {
		b.h.t.Fatalf("no csrf field on %s", path)
	}
	return m[1]
}

func (b *browser) postForm(path string, v url.Values) (*http.Response, string) {
	return b.do(http.MethodPost, path, strings.NewReader(v.Encode()), "application/x-www-form-urlencoded")
}

func TestReportsNeedASession(t *testing.T) {
	h := newHarness(t)
	h.addReport()
	b := h.browser(admin1)
	for _, path := range []string{"/reports", "/reports/" + reportID} {
		if resp, _ := b.do(http.MethodGet, path, nil, ""); resp.StatusCode != http.StatusSeeOther {
			t.Fatalf("GET %s without a session = %d, want a redirect to sign-in", path, resp.StatusCode)
		}
	}
	if resp, _ := b.postForm("/reports/"+reportID+"/content", url.Values{}); resp.StatusCode != http.StatusSeeOther {
		t.Fatalf("content without a session = %d", resp.StatusCode)
	}
	if h.store.contentReads != 0 {
		t.Fatal("content was read without a session")
	}
}

func TestReportListShowsNoContent(t *testing.T) {
	_, b := signedInWithReport(t)
	resp, body := b.do(http.MethodGet, "/reports", nil, "")
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("/reports = %d", resp.StatusCode)
	}
	if !strings.Contains(body, "@troll 5b1f0a9e") || !strings.Contains(body, "Harassment") {
		t.Fatal("the queue doesn't name the report")
	}
	if strings.Contains(body, "secret message") || strings.Contains(body, "keeps saying") {
		t.Fatal("the queue shows report content")
	}
	_, body = b.do(http.MethodGet, "/reports/"+reportID, nil, "")
	if strings.Contains(body, "secret message") {
		t.Fatal("the report page shows content before the click")
	}
}

func TestViewingContentIsLogged(t *testing.T) {
	h, b := signedInWithReport(t)
	csrf := b.csrf("/reports/" + reportID)
	if resp, _ := b.postForm("/reports/"+reportID+"/content", url.Values{"csrf": {"wrong"}}); resp.StatusCode != http.StatusForbidden {
		t.Fatalf("content with a bad csrf = %d, want 403", resp.StatusCode)
	}
	resp, body := b.postForm("/reports/"+reportID+"/content", url.Values{"csrf": {csrf}})
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("content = %d", resp.StatusCode)
	}
	// Escaped, never rendered as markup.
	if !strings.Contains(body, "&lt;b&gt;secret message&lt;/b&gt;") || strings.Contains(body, "<b>secret") {
		t.Fatal("forwarded message missing or not escaped")
	}
	actions := h.store.actions()
	if actions[len(actions)-1] != ActionReportViewed {
		t.Fatalf("last audit action = %q, want %q", actions[len(actions)-1], ActionReportViewed)
	}
}

func TestContentRefusedWithoutAudit(t *testing.T) {
	h, b := signedInWithReport(t)
	csrf := b.csrf("/reports/" + reportID)
	h.store.mu.Lock()
	h.store.failAudit = true
	h.store.mu.Unlock()
	_, body := b.postForm("/reports/"+reportID+"/content", url.Values{"csrf": {csrf}})
	if strings.Contains(body, "secret message") {
		t.Fatal("content shown although the view couldn't be logged")
	}
	if h.store.contentReads != 0 {
		t.Fatal("content read although the view couldn't be logged")
	}
}

func TestReportStatus(t *testing.T) {
	h, b := signedInWithReport(t)
	csrf := b.csrf("/reports/" + reportID)
	if resp, _ := b.postForm("/reports/"+reportID+"/status", url.Values{"csrf": {csrf}, "status": {"deleted"}}); resp.StatusCode != http.StatusBadRequest {
		t.Fatalf("unknown status = %d, want 400", resp.StatusCode)
	}
	if resp, _ := b.postForm("/reports/"+reportID+"/status", url.Values{"csrf": {"wrong"}, "status": {ReportReviewed}}); resp.StatusCode != http.StatusForbidden {
		t.Fatalf("status with a bad csrf = %d, want 403", resp.StatusCode)
	}
	if resp, _ := b.postForm("/reports/"+reportID+"/status", url.Values{"csrf": {csrf}, "status": {ReportReviewed}}); resp.StatusCode != http.StatusSeeOther {
		t.Fatalf("mark reviewed = %d", resp.StatusCode)
	}
	if r, _ := h.store.Report(t.Context(), reportID); r.Status != ReportReviewed {
		t.Fatalf("status = %q", r.Status)
	}
	last := h.store.audit[len(h.store.audit)-1]
	if last.Action != ActionReportStatus || last.Target != reportID || last.Detail != "open → reviewed" {
		t.Fatalf("audit = %+v", last)
	}
	_, body := b.do(http.MethodGet, "/reports", nil, "")
	if strings.Contains(body, reportID) {
		t.Fatal("a reviewed report is still in the open queue")
	}
	_, body = b.do(http.MethodGet, "/reports?status=reviewed", nil, "")
	if !strings.Contains(body, reportID) {
		t.Fatal("the reviewed report isn't under Reviewed")
	}
}

func TestStatusUnchangedWithoutAudit(t *testing.T) {
	h, b := signedInWithReport(t)
	csrf := b.csrf("/reports/" + reportID)
	h.store.mu.Lock()
	h.store.failAudit = true
	h.store.mu.Unlock()
	b.postForm("/reports/"+reportID+"/status", url.Values{"csrf": {csrf}, "status": {ReportDismissed}})
	if r, _ := h.store.Report(t.Context(), reportID); r.Status != ReportOpen {
		t.Fatalf("status changed to %q without an audit entry", r.Status)
	}
}

func TestUnknownReport(t *testing.T) {
	_, b := signedInWithReport(t)
	for _, path := range []string{"/reports/not-a-uuid", "/reports/11111111-2222-4333-8444-555555555555"} {
		if resp, _ := b.do(http.MethodGet, path, nil, ""); resp.StatusCode != http.StatusNotFound {
			t.Fatalf("GET %s = %d, want 404", path, resp.StatusCode)
		}
	}
}

func TestReportAttachmentsNeedShowContent(t *testing.T) {
	h, b := signedInWithReport(t)
	h.store.mu.Lock()
	c := h.store.content[reportID]
	c.Attachments = []ReportAttachment{
		{Index: 0, MessageIndex: 0, ContentType: "image/jpeg", Size: 3, SHA256: strings.Repeat("ab", 32), HasFile: true},
		{Index: 1, MessageIndex: -1, ContentType: "application/pdf", Size: 9, HasFile: true},
		{Index: 2, MessageIndex: 0, ContentType: "video/mp4", Size: 9000},
	}
	h.store.content[reportID] = c
	h.store.files[reportID+"/0"] = memFile{"image/jpeg", []byte{1, 2, 3}}
	h.store.files[reportID+"/1"] = memFile{"application/pdf", []byte("%PDF")}
	h.store.mu.Unlock()

	path := "/reports/" + reportID + "/attachments/0"
	if resp, _ := b.do(http.MethodGet, path, nil, ""); resp.StatusCode != http.StatusNotFound {
		t.Fatalf("attachment before Show content = %d, want 404", resp.StatusCode)
	}
	_, page := b.postForm("/reports/"+reportID+"/content", url.Values{"csrf": {b.csrf("/reports/" + reportID)}})
	for _, want := range []string{`src="/reports/` + reportID + `/attachments/0"`, `/attachments/1">Download file`, "No copy kept", "SHA-256 abab"} {
		if !strings.Contains(page, want) {
			t.Fatalf("content page lacks %q", want)
		}
	}
	resp, body := b.do(http.MethodGet, path, nil, "")
	if resp.StatusCode != http.StatusOK || body != "\x01\x02\x03" || resp.Header.Get("Content-Type") != "image/jpeg" {
		t.Fatalf("image = %d %q %q", resp.StatusCode, resp.Header.Get("Content-Type"), body)
	}
	resp, _ = b.do(http.MethodGet, "/reports/"+reportID+"/attachments/1", nil, "")
	if resp.Header.Get("Content-Type") != "application/octet-stream" || !strings.HasPrefix(resp.Header.Get("Content-Disposition"), "attachment") {
		t.Fatalf("file headers = %v", resp.Header)
	}
	if resp, _ := b.do(http.MethodGet, "/reports/"+reportID+"/attachments/2", nil, ""); resp.StatusCode != http.StatusNotFound {
		t.Fatalf("attachment without a copy = %d, want 404", resp.StatusCode)
	}
}
