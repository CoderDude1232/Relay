package admin

import (
	"net/http"
	"net/url"
	"strings"
	"testing"
)

// Sending the reporter an update: audited first, carried out by relayd,
// shown on the report; refused for anonymous reports and unknown statuses,
// and a relayd failure is audited and said.
func TestReporterUpdate(t *testing.T) {
	h, b := signedInWithReport(t)
	path := "/reports/" + reportID
	csrf := b.csrf(path)
	_, page := b.do(http.MethodGet, path, nil, "")
	if !strings.Contains(page, `id="reporter"`) || !strings.Contains(page, "naming this report as "+strings.ToUpper(reportID[:8])) {
		t.Fatal("no reporter section")
	}

	resp, _ := b.postForm(path+"/reporter-update", url.Values{"csrf": {csrf}, "status": {"actioned"}})
	if resp.StatusCode != http.StatusSeeOther || !strings.HasSuffix(resp.Header.Get("Location"), "#reporter") {
		t.Fatalf("update = %d", resp.StatusCode)
	}
	if len(h.reporter.sent) != 1 || h.reporter.sent[0] != reportID+":actioned" {
		t.Fatalf("sent = %v", h.reporter.sent)
	}
	if last := h.store.audit[len(h.store.audit)-1]; last.Action != ActionReporterUpdated || last.Target != reportID ||
		!strings.Contains(last.Detail, "We've taken action · to @alice") {
		t.Fatalf("audit = %+v", last)
	}
	if _, page = b.do(http.MethodGet, path, nil, ""); !strings.Contains(page, "Told: We&#39;ve taken action") {
		t.Fatal("the last update isn't shown")
	}

	if resp, _ := b.postForm(path+"/reporter-update", url.Values{"csrf": {csrf}, "status": {"closed"}}); resp.StatusCode != http.StatusBadRequest {
		t.Fatalf("unknown status = %d", resp.StatusCode)
	}
	if resp, _ := b.postForm(path+"/reporter-update", url.Values{"csrf": {"wrong"}, "status": {"actioned"}}); resp.StatusCode != http.StatusForbidden {
		t.Fatalf("bad csrf = %d", resp.StatusCode)
	}

	h.reporter.fail = true
	_, page = b.postForm(path+"/reporter-update", url.Values{"csrf": {csrf}, "status": {"reviewing"}})
	if !strings.Contains(page, "couldn&#39;t be sent") || h.store.audit[len(h.store.audit)-1].Action != ActionReporterUpdateFailed {
		t.Fatal("a failed update isn't said and audited")
	}

	h.store.mu.Lock()
	h.store.reports[0].ReporterAccount, h.store.reports[0].ReporterUsername = "", ""
	h.store.mu.Unlock()
	h.reporter.fail = false
	before := len(h.reporter.sent)
	_, page = b.postForm(path+"/reporter-update", url.Values{"csrf": {csrf}, "status": {"reviewing"}})
	if len(h.reporter.sent) != before || !strings.Contains(page, "filed anonymously") {
		t.Fatal("an anonymous report's reporter was sent an update")
	}
}
