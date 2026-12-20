package admin

import (
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// With ADMIN_PREVIEW_DIR set, writes the pages (CSS inlined) there to look at.
func TestWritePreview(t *testing.T) {
	dir := os.Getenv("ADMIN_PREVIEW_DIR")
	if dir == "" {
		t.Skip("set ADMIN_PREVIEW_DIR to write page previews")
	}
	css, _ := webFS.ReadFile("web/static/admin.css")
	wa, _ := webFS.ReadFile("web/static/webauthn.js")
	actions, _ := webFS.ReadFile("web/static/actions.js")
	inline := func(page string) string {
		page = strings.Replace(page, `<link rel="stylesheet" href="/static/admin.css">`, "<style>"+string(css)+"</style>", 1)
		page = strings.Replace(page, `<script src="/static/webauthn.js" defer></script>`, "<script>"+string(wa)+"</script>", 1)
		return strings.Replace(page, `<script src="/static/actions.js" defer></script>`, "<script defer>window.addEventListener('DOMContentLoaded',()=>{"+string(actions)+"})</script>", 1)
	}
	h := newHarness(t)
	b := h.browser(admin1)
	key := newSoftKey(t, testOrigin, "localhost")
	b.enroll(key, h.enrollToken(admin1, "YubiKey 5C"))
	_, login := b.do(http.MethodGet, "/login", nil, "")
	b.signIn(key)
	_, dash := b.do(http.MethodGet, "/", nil, "")
	_, enroll := b.do(http.MethodGet, "/enroll", nil, "")
	h.addReport()
	_, reports := b.do(http.MethodGet, "/reports", nil, "")
	_, report := b.do(http.MethodGet, "/reports/"+reportID, nil, "")
	h.store.mu.Lock()
	h.store.devices = map[string][]ReportDevice{reportedID: {
		{DeviceID: 1, AddedAt: 1765000000000, TokenAt: 1797590000000},
		{DeviceID: 2, AddedAt: 1790000000000},
		{DeviceID: 3, AddedAt: 1796000000000, TokenAt: 1797590000000, Marked: true},
	}}
	h.store.appeals = []Appeal{
		{ID: appealID, Status: AppealOpen, CreatedAt: 1797590000000, Message: "I bought this iPhone second-hand last week and Relay says it can't be used.", BanMonth: "2026-06"},
		{ID: "9a7b5c3d-1e2f-4a5b-8c6d-7e8f90a1b2c4", Status: AppealRedeemed, CreatedAt: 1797500000000, DecidedAt: 1797510000000, BanMonth: "2026-12"},
	}
	// A child-safety report, with a described file and one referral recorded.
	h.store.reports[0].Reason = "child_safety"
	h.store.content[reportID] = ReportContent{Details: "keeps saying", Messages: []string{"<b>secret message</b>", "(photo)"},
		Attachments: []ReportAttachment{{Index: 0, MessageIndex: 1, ContentType: "image/jpeg", Size: 284113,
			SHA256: strings.Repeat("3f", 32), MD5: roseMD5, PDQ: flipBits(rosePDQ, 9)}}}
	h.store.reports[0].AttachmentCount = 1
	h.store.known = []KnownHash{
		{ID: 1, Kind: "pdq", Value: rosePDQ, Category: "test", Source: "manual", Note: "Flower photo", AddedBy: admin1, AddedAt: 1797590000000},
		{ID: 2, Kind: "md5", Value: strings.Repeat("9c", 16), Category: "child_safety", Source: "NCMEC", AddedBy: admin1, AddedAt: 1797500000000},
	}
	h.store.mu.Unlock()
	b.postForm("/reports/"+reportID+"/referral", url.Values{"csrf": {b.csrf("/reports/" + reportID)},
		"kind": {"refer"}, "agency": {"ncmec"}, "reference": {"CT-0001"}})
	_, report = b.do(http.MethodGet, "/reports/"+reportID, nil, "")
	_, appeals := b.do(http.MethodGet, "/appeals?status=all", nil, "")
	_, fingerprints := b.do(http.MethodGet, "/fingerprints", nil, "")
	_, reports = b.do(http.MethodGet, "/reports", nil, "")
	_, content := b.postForm("/reports/"+reportID+"/content", url.Values{"csrf": {b.csrf("/reports/" + reportID)}})
	for name, page := range map[string]string{"dashboard.html": dash, "login.html": login, "enroll.html": enroll,
		"reports.html": reports, "report.html": report, "report-content.html": content, "appeals.html": appeals,
		"fingerprints.html": fingerprints} {
		if err := os.WriteFile(filepath.Join(dir, name), []byte(inline(page)), 0o644); err != nil {
			t.Fatal(err)
		}
	}
}
