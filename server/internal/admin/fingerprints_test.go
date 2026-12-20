package admin

import (
	"fmt"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"testing"
)

// The PDQ hash of a photo of a red rose, and the same photo after resizing
// and recompressing (as the app computes it), 10 bits apart.
const (
	rosePDQ = "f139a533c5a674b35484d3c31732cb277a3128bda8f1aa9507d66f4cf5621097"
	roseMD5 = "0123456789abcdef0123456789abcdef"
)

// flipBits changes the first n bits of a hex PDQ hash.
func flipBits(hash string, n int) string {
	b := []byte(hash)
	for i := 0; i < n; i++ {
		d, _ := strconv.ParseUint(string(b[i/4]), 16, 8)
		d ^= 1 << (i % 4)
		b[i/4] = fmt.Sprintf("%x", d)[0]
	}
	return string(b)
}

// withPhoto gives the fixture report a photo described by its fingerprints.
func (h *harness) withPhoto(pdq string) {
	h.store.mu.Lock()
	defer h.store.mu.Unlock()
	h.store.reports[0].AttachmentCount = 1
	c := h.store.content[reportID]
	c.Attachments = []ReportAttachment{{Index: 0, MessageIndex: 0, ContentType: "image/jpeg", Size: 1234,
		SHA256: strings.Repeat("ab", 32), MD5: roseMD5, PDQ: pdq}}
	h.store.content[reportID] = c
}

// The flower test: a report's photo isn't flagged until its fingerprint is
// on the list; then it is, old report included, the queue puts it first and
// the summary carries the fingerprints.
func TestKnownFingerprintFlagsReport(t *testing.T) {
	h, b := signedInWithReport(t)
	h.withPhoto(flipBits(rosePDQ, 10))
	path := "/reports/" + reportID
	_, page := b.do(http.MethodGet, path, nil, "")
	if strings.Contains(page, "Known match") {
		t.Fatal("flagged before anything is on the list")
	}

	csrf := b.csrf("/fingerprints")
	resp, _ := b.postForm("/fingerprints/add", url.Values{"csrf": {csrf}, "kind": {"pdq"}, "value": {strings.ToUpper(rosePDQ)},
		"category": {"test"}, "source": {"manual"}, "note": {"flower"}})
	if resp.StatusCode != http.StatusSeeOther {
		t.Fatalf("add = %d", resp.StatusCode)
	}
	last := h.store.audit[len(h.store.audit)-1]
	if last.Action != ActionFingerprintAdded || !strings.Contains(last.Detail, "pdq "+rosePDQ+" · Test (harmless) · manual · flower") {
		t.Fatalf("audit = %+v", last)
	}

	_, page = b.do(http.MethodGet, path, nil, "")
	if !strings.Contains(page, "Known match") || !strings.Contains(page, "PDQ, 10 of 256 bits apart") {
		t.Fatal("the report isn't flagged once its photo's fingerprint is on the list")
	}
	if !strings.Contains(page, `id="authorities"`) {
		t.Fatal("no authorities section")
	}
	_, page = b.do(http.MethodGet, "/reports", nil, "")
	if !strings.Contains(page, `<span class="pill bad">Known match</span>`) {
		t.Fatal("the queue doesn't flag it")
	}
	_, page = b.postForm(path+"/content", url.Values{"csrf": {b.csrf(path)}})
	if !strings.Contains(page, "PDQ "+flipBits(rosePDQ, 10)) || !strings.Contains(page, "MD5 "+roseMD5) {
		t.Fatal("the file's fingerprints aren't shown")
	}

	// Too different: no match.
	h.withPhoto(flipBits(rosePDQ, 40))
	if _, page = b.do(http.MethodGet, path, nil, ""); strings.Contains(page, "Known match") {
		t.Fatal("40 bits apart still matched")
	}

	// The identical file by MD5, added from the report's button.
	resp, _ = b.postForm("/fingerprints/add", url.Values{"csrf": {csrf}, "kind": {"md5"}, "value_md5": {roseMD5},
		"value_pdq": {rosePDQ}, "category": {"test"}, "report": {reportID}})
	if resp.StatusCode != http.StatusSeeOther || !strings.HasSuffix(resp.Header.Get("Location"), path+"#matches") {
		t.Fatalf("add from report = %d %s", resp.StatusCode, resp.Header.Get("Location"))
	}
	if last := h.store.audit[len(h.store.audit)-1]; last.Target != reportID || !strings.Contains(last.Detail, "md5 "+roseMD5+" · Test (harmless) · report "+reportID) {
		t.Fatalf("audit = %+v", last)
	}
	if _, page = b.do(http.MethodGet, path, nil, ""); !strings.Contains(page, "MD5, identical file") {
		t.Fatal("MD5 match not shown")
	}

	// Removing both entries unflags it.
	for _, id := range []string{"1", "2"} {
		if resp, _ := b.postForm("/fingerprints/"+id+"/remove", url.Values{"csrf": {csrf}, "reason": {"test over"}}); resp.StatusCode != http.StatusSeeOther {
			t.Fatalf("remove %s = %d", id, resp.StatusCode)
		}
	}
	if last := h.store.audit[len(h.store.audit)-1]; last.Action != ActionFingerprintRemoved || !strings.Contains(last.Detail, "test over") {
		t.Fatalf("audit = %+v", last)
	}
	if _, page = b.do(http.MethodGet, path, nil, ""); strings.Contains(page, "Known match") {
		t.Fatal("still flagged after the entries were removed")
	}
	if resp, _ := b.postForm("/fingerprints/1/remove", url.Values{"csrf": {csrf}, "reason": {"again"}}); resp.StatusCode != http.StatusNotFound {
		t.Fatalf("removing twice = %d", resp.StatusCode)
	}
}

func TestFingerprintAddRefusals(t *testing.T) {
	h, b := signedInWithReport(t)
	csrf := b.csrf("/fingerprints")
	for name, v := range map[string]url.Values{
		"short":        {"csrf": {csrf}, "kind": {"pdq"}, "value": {"abcd"}, "category": {"test"}},
		"not hex":      {"csrf": {csrf}, "kind": {"sha256"}, "value": {strings.Repeat("g", 64)}, "category": {"test"}},
		"md5 length":   {"csrf": {csrf}, "kind": {"md5"}, "value": {rosePDQ}, "category": {"test"}},
		"bad kind":     {"csrf": {csrf}, "kind": {"sha1"}, "value": {rosePDQ}, "category": {"test"}},
		"bad category": {"csrf": {csrf}, "kind": {"pdq"}, "value": {rosePDQ}, "category": {"spam"}},
	} {
		if resp, _ := b.postForm("/fingerprints/add", v); resp.StatusCode != http.StatusBadRequest {
			t.Fatalf("%s = %d", name, resp.StatusCode)
		}
	}
	if resp, _ := b.postForm("/fingerprints/add", url.Values{"csrf": {"wrong"}, "kind": {"pdq"}, "value": {rosePDQ}, "category": {"test"}}); resp.StatusCode != http.StatusForbidden {
		t.Fatalf("bad csrf = %d", resp.StatusCode)
	}
	if len(h.store.known) != 0 {
		t.Fatal("a refused entry was added")
	}
	// No audit entry, no change.
	h.store.mu.Lock()
	h.store.failAudit = true
	h.store.mu.Unlock()
	_, page := b.postForm("/fingerprints/add", url.Values{"csrf": {csrf}, "kind": {"pdq"}, "value": {rosePDQ}, "category": {"test"}})
	if !strings.Contains(page, "nothing was added") || len(h.store.known) != 0 {
		t.Fatal("added although the audit write failed")
	}
}

func TestFingerprintImport(t *testing.T) {
	h, b := signedInWithReport(t)
	csrf := b.csrf("/fingerprints")
	sha := strings.Repeat("cd", 32)
	lines := "# from a test\n" + rosePDQ + "\n" + roseMD5 + "\nsha256," + sha + "\n\nPDQ: " + rosePDQ + "\n"
	resp, _ := b.postForm("/fingerprints/import", url.Values{"csrf": {csrf}, "lines": {lines}, "kind": {"pdq"},
		"category": {"child_safety"}, "source": {"NCMEC test"}})
	if resp.StatusCode != http.StatusSeeOther || resp.Header.Get("Location") != "/fingerprints?done=imported-3" {
		t.Fatalf("import = %d %s", resp.StatusCode, resp.Header.Get("Location"))
	}
	if last := h.store.audit[len(h.store.audit)-1]; last.Action != ActionFingerprintsImported || last.Detail != "3 (sha256 1, md5 1, pdq 1) · Child abuse material · NCMEC test" {
		t.Fatalf("audit = %+v", last)
	}
	// Again: already there.
	resp, _ = b.postForm("/fingerprints/import", url.Values{"csrf": {csrf}, "lines": {lines}, "kind": {"pdq"}, "category": {"child_safety"}})
	if resp.Header.Get("Location") != "/fingerprints?done=imported-0" {
		t.Fatalf("reimport = %s", resp.Header.Get("Location"))
	}
	// One bad line: nothing imported.
	_, page := b.postForm("/fingerprints/import", url.Values{"csrf": {csrf}, "lines": {strings.Repeat("ef", 32) + "\nnot a hash\n"}, "kind": {"sha256"}, "category": {"terrorism"}})
	if !strings.Contains(page, "1 line couldn&#39;t be read (line 2)") || len(h.store.known) != 3 {
		t.Fatalf("bad import: %d entries", len(h.store.known))
	}
	_, page = b.do(http.MethodGet, "/fingerprints", nil, "")
	if !strings.Contains(page, "3 active") || !strings.Contains(page, sha) {
		t.Fatal("list not shown")
	}
}

func TestPDQDistance(t *testing.T) {
	if d := pdqDistance(rosePDQ, rosePDQ); d != 0 {
		t.Fatal(d)
	}
	if d := pdqDistance(rosePDQ, flipBits(rosePDQ, 31)); d != 31 {
		t.Fatal(d)
	}
	if d := pdqDistance(rosePDQ, "xyz"); d != -1 {
		t.Fatal(d)
	}
}

// A cropped copy: the photo on the list and the reported copy are far apart,
// but a centre crop of the listed photo (kept when it was added from a
// report) is close to the copy, so it matches and says it's cropped.
func TestCroppedCopyMatches(t *testing.T) {
	h, b := signedInWithReport(t)
	path := "/reports/" + reportID
	crop := flipBits(rosePDQ, 120)
	h.withPhoto(rosePDQ)
	h.store.mu.Lock()
	c := h.store.content[reportID]
	c.Attachments[0].PDQCrops = crop + " " + flipBits(rosePDQ, 100)
	h.store.content[reportID] = c
	h.store.mu.Unlock()

	csrf := b.csrf(path)
	_, page := b.postForm(path+"/content", url.Values{"csrf": {csrf}})
	if !strings.Contains(page, `name="value_pdq_crops" value="`+crop) {
		t.Fatal("the add form doesn't carry the photo's crops")
	}
	resp, _ := b.postForm("/fingerprints/add", url.Values{"csrf": {csrf}, "kind": {"pdq"}, "value_pdq": {rosePDQ},
		"value_pdq_crops": {crop + " " + flipBits(rosePDQ, 100)}, "category": {"test"}, "report": {reportID}})
	if resp.StatusCode != http.StatusSeeOther {
		t.Fatalf("add = %d", resp.StatusCode)
	}
	if last := h.store.audit[len(h.store.audit)-1]; !strings.Contains(last.Detail, "pdq "+rosePDQ+" (+2 crops)") {
		t.Fatalf("audit = %+v", last)
	}
	if _, page := b.do(http.MethodGet, "/fingerprints", nil, ""); !strings.Contains(page, "PDQ + 2 crops") {
		t.Fatal("the list doesn't show the crops")
	}

	// A later report of a cropped copy: its own hash is near the listed crop.
	h.withPhoto(flipBits(crop, 6))
	_, page = b.do(http.MethodGet, path, nil, "")
	if !strings.Contains(page, "Known match") || !strings.Contains(page, "PDQ, 6 of 256 bits apart, a cropped copy") {
		t.Fatal("the cropped copy isn't matched")
	}

	// Malformed crops are refused.
	resp, _ = b.postForm("/fingerprints/add", url.Values{"csrf": {csrf}, "kind": {"pdq"}, "value_pdq": {rosePDQ},
		"value_pdq_crops": {"abc"}, "category": {"test"}, "report": {reportID}})
	if resp.StatusCode == http.StatusSeeOther {
		t.Fatal("malformed crops accepted")
	}
}
