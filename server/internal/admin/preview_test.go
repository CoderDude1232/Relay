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
	inline := func(page string) string {
		return strings.Replace(page, `<link rel="stylesheet" href="/static/admin.css">`, "<style>"+string(css)+"</style>", 1)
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
	_, content := b.postForm("/reports/"+reportID+"/content", url.Values{"csrf": {b.csrf("/reports/" + reportID)}})
	for name, page := range map[string]string{"dashboard.html": dash, "login.html": login, "enroll.html": enroll,
		"reports.html": reports, "report.html": report, "report-content.html": content} {
		if err := os.WriteFile(filepath.Join(dir, name), []byte(inline(page)), 0o644); err != nil {
			t.Fatal(err)
		}
	}
}
