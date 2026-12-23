package admin

import (
	"net/http"
	"net/url"
	"strings"
	"testing"
)

// Opening a chat link: audited first, shows the relay://add link and a QR
// code; refused for anonymous reporters and for unknown recipients.
func TestReportContact(t *testing.T) {
	h, b := signedInWithReport(t)
	path := "/reports/" + reportID
	csrf := b.csrf(path)
	if _, page := b.do(http.MethodGet, path, nil, ""); !strings.Contains(page, "Message reporter") || !strings.Contains(page, "Message reported account") {
		t.Fatal("no message buttons")
	}

	resp, page := b.postForm(path+"/contact", url.Values{"csrf": {csrf}, "who": {"reported"}})
	if resp.StatusCode != http.StatusOK || !strings.Contains(page, `href="relay://add/troll"`) || !strings.Contains(page, "<svg") {
		t.Fatalf("contact page = %d", resp.StatusCode)
	}
	if last := h.store.audit[len(h.store.audit)-1]; last.Action != ActionContactOpened || last.Target != reportID ||
		!strings.Contains(last.Detail, "@troll") || !strings.Contains(last.Detail, "reported account") {
		t.Fatalf("audit = %+v", last)
	}
	if _, page = b.postForm(path+"/contact", url.Values{"csrf": {csrf}, "who": {"reporter"}}); !strings.Contains(page, `href="relay://add/alice"`) {
		t.Fatal("no reporter link")
	}
	if resp, _ := b.postForm(path+"/contact", url.Values{"csrf": {csrf}, "who": {"someone"}}); resp.StatusCode != http.StatusBadRequest {
		t.Fatalf("unknown recipient = %d", resp.StatusCode)
	}
	if resp, _ := b.postForm(path+"/contact", url.Values{"csrf": {"wrong"}, "who": {"reporter"}}); resp.StatusCode != http.StatusForbidden {
		t.Fatalf("bad csrf = %d", resp.StatusCode)
	}

	h.store.mu.Lock()
	h.store.reports[0].ReporterAccount, h.store.reports[0].ReporterUsername = "", ""
	h.store.mu.Unlock()
	n := len(h.store.audit)
	if _, page = b.postForm(path+"/contact", url.Values{"csrf": {csrf}, "who": {"reporter"}}); !strings.Contains(page, "filed anonymously") || len(h.store.audit) != n {
		t.Fatal("an anonymous reporter got a chat link")
	}
}
