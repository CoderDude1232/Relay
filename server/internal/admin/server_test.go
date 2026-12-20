package admin

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/cookiejar"
	"net/http/httptest"
	"net/url"
	"regexp"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/relayapp/relay-server/internal/api"
)

const testOrigin = "http://localhost:8090"

type clock struct {
	mu sync.Mutex
	t  time.Time
}

func (c *clock) now() time.Time      { c.mu.Lock(); defer c.mu.Unlock(); return c.t }
func (c *clock) add(d time.Duration) { c.mu.Lock(); c.t = c.t.Add(d); c.mu.Unlock() }

type harness struct {
	t        *testing.T
	srv      *httptest.Server
	store    *memStore
	clock    *clock
	status   *fakeStatus
	accounts *fakeAccounts
	mail     *fakeMail
	reporter *fakeReporter
}

func newHarness(t *testing.T) *harness {
	t.Helper()
	h := &harness{t: t, store: newMemStore(), clock: &clock{t: time.Now()}, status: &fakeStatus{}, accounts: &fakeAccounts{}, mail: &fakeMail{}, reporter: &fakeReporter{}}
	h.reporter.store = h.store
	h.accounts.store = h.store
	panel, err := New(Config{
		Origin: testOrigin, Identity: headerIdentity{}, Store: h.store, Accounts: h.accounts, Mail: h.mail, Reporter: h.reporter,
		Status: statusFunc(func() StatusSource { return *h.status }), Now: h.clock.now,
	})
	if err != nil {
		t.Fatal(err)
	}
	h.srv = httptest.NewServer(panel.Handler())
	t.Cleanup(h.srv.Close)
	return h
}

// statusFunc lets a test change fakeStatus after the panel is built.
type statusFunc func() StatusSource

func (f statusFunc) Status(ctx context.Context) (*api.AdminStatus, error) { return f().Status(ctx) }

type browser struct {
	h      *harness
	email  string
	client *http.Client
}

func (h *harness) browser(email string) *browser {
	jar, _ := cookiejar.New(nil)
	return &browser{h: h, email: email, client: &http.Client{
		Jar:           jar,
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}}
}

func (b *browser) do(method, path string, body io.Reader, contentType string) (*http.Response, string) {
	b.h.t.Helper()
	req, err := http.NewRequest(method, b.h.srv.URL+path, body)
	if err != nil {
		b.h.t.Fatal(err)
	}
	if b.email != "" {
		req.Header.Set("X-Test-Email", b.email)
	}
	if method == http.MethodPost {
		req.Header.Set("Origin", testOrigin)
		req.Header.Set("Content-Type", contentType)
	}
	resp, err := b.client.Do(req)
	if err != nil {
		b.h.t.Fatal(err)
	}
	defer resp.Body.Close()
	data, _ := io.ReadAll(resp.Body)
	return resp, string(data)
}

func (b *browser) postJSON(path string, v any) (int, map[string]any) {
	b.h.t.Helper()
	data, _ := json.Marshal(v)
	resp, body := b.do(http.MethodPost, path, bytes.NewReader(data), "application/json")
	var out map[string]any
	_ = json.Unmarshal([]byte(body), &out)
	return resp.StatusCode, out
}

func (h *harness) enrollToken(email, name string) string {
	token := randomToken()
	if err := h.store.CreateEnrollToken(context.Background(), []byte(token), email, name, time.Now().Add(10*time.Minute)); err != nil {
		h.t.Fatal(err)
	}
	return token
}

func (b *browser) enroll(key *softKey, token string) int {
	b.h.t.Helper()
	status, options := b.postJSON("/enroll/begin", map[string]string{"token": token})
	if status != http.StatusOK {
		return status
	}
	status, _ = b.postJSON("/enroll/finish", key.create(options))
	return status
}

func (b *browser) signIn(key *softKey) int {
	b.h.t.Helper()
	status, options := b.postJSON("/login/begin", map[string]any{})
	if status != http.StatusOK {
		return status
	}
	status, _ = b.postJSON("/login/finish", key.get(options))
	return status
}

const admin1 = "owner@example.com"

func TestEveryRequestNeedsAccess(t *testing.T) {
	h := newHarness(t)
	b := h.browser("")
	for _, path := range []string{"/", "/login", "/enroll", "/static/admin.css"} {
		if resp, _ := b.do(http.MethodGet, path, nil, ""); resp.StatusCode != http.StatusForbidden {
			t.Errorf("GET %s without Access = %d, want 403", path, resp.StatusCode)
		}
	}
}

func TestPostsNeedThePanelsOrigin(t *testing.T) {
	h := newHarness(t)
	req, _ := http.NewRequest(http.MethodPost, h.srv.URL+"/login/begin", strings.NewReader("{}"))
	req.Header.Set("X-Test-Email", admin1)
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Origin", "https://evil.example")
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusForbidden {
		t.Fatalf("cross-origin POST = %d, want 403", resp.StatusCode)
	}
}

func TestSecurityHeaders(t *testing.T) {
	h := newHarness(t)
	resp, _ := h.browser(admin1).do(http.MethodGet, "/login", nil, "")
	for k, want := range map[string]string{
		"Content-Security-Policy": "script-src 'self'",
		"X-Content-Type-Options":  "nosniff",
		"Cache-Control":           "no-store",
		"Referrer-Policy":         "same-origin",
	} {
		if got := resp.Header.Get(k); !strings.Contains(got, want) {
			t.Errorf("%s = %q, want it to contain %q", k, got, want)
		}
	}
}

func TestEnrollThenSignIn(t *testing.T) {
	h := newHarness(t)
	b := h.browser(admin1)
	key := newSoftKey(t, testOrigin, "localhost")

	if resp, _ := b.do(http.MethodGet, "/", nil, ""); resp.StatusCode != http.StatusSeeOther {
		t.Fatalf("dashboard before sign-in = %d, want a redirect", resp.StatusCode)
	}
	token := h.enrollToken(admin1, "Test key")
	if status := b.enroll(key, token); status != http.StatusOK {
		t.Fatalf("enroll = %d", status)
	}
	if status := b.enroll(newSoftKey(t, testOrigin, "localhost"), token); status == http.StatusOK {
		t.Fatal("an enrolment link worked twice")
	}
	if status := b.signIn(key); status != http.StatusOK {
		t.Fatalf("sign in = %d", status)
	}
	resp, body := b.do(http.MethodGet, "/", nil, "")
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("dashboard = %d", resp.StatusCode)
	}
	for _, want := range []string{"Connected devices", "Chain intact", "3 of 30", "our coturn", admin1, "Test key"} {
		if !strings.Contains(body, want) {
			t.Errorf("dashboard is missing %q", want)
		}
	}
	got := strings.Join(h.store.actions(), ",")
	if !strings.Contains(got, ActionEnrolled) || !strings.Contains(got, ActionSignIn) {
		t.Fatalf("audit = %s", got)
	}
	all, _ := h.store.AllAudit(context.Background())
	if bad := VerifyChain(all); bad != 0 {
		t.Fatalf("chain broken at %d", bad)
	}
}

func TestEnrollLinkIsForOneAdmin(t *testing.T) {
	h := newHarness(t)
	token := h.enrollToken(admin1, "Owner key")
	status, _ := h.browser("someone@example.com").postJSON("/enroll/begin", map[string]string{"token": token})
	if status != http.StatusForbidden {
		t.Fatalf("another admin's link = %d, want 403", status)
	}
}

func TestExpiredEnrollLink(t *testing.T) {
	h := newHarness(t)
	token := randomToken()
	_ = h.store.CreateEnrollToken(context.Background(), []byte(token), admin1, "Old", time.Now().Add(-time.Minute))
	if status := h.browser(admin1).enroll(newSoftKey(t, testOrigin, "localhost"), token); status == http.StatusOK {
		t.Fatal("an expired link worked")
	}
}

func TestPasskeyMustMatchTheAccessIdentity(t *testing.T) {
	h := newHarness(t)
	key := newSoftKey(t, testOrigin, "localhost")
	if status := h.browser(admin1).enroll(key, h.enrollToken(admin1, "Owner key")); status != http.StatusOK {
		t.Fatalf("enroll = %d", status)
	}
	if status := h.browser("other@example.com").signIn(key); status != http.StatusUnauthorized {
		t.Fatalf("someone else's passkey = %d, want 401", status)
	}
}

func TestPasskeyFromAnotherSiteIsRejected(t *testing.T) {
	h := newHarness(t)
	b := h.browser(admin1)
	key := newSoftKey(t, testOrigin, "localhost")
	if status := b.enroll(key, h.enrollToken(admin1, "Owner key")); status != http.StatusOK {
		t.Fatalf("enroll = %d", status)
	}
	phished := *key
	phished.origin = "https://admin-relaymsg.example"
	if status := b.signIn(&phished); status != http.StatusUnauthorized {
		t.Fatalf("assertion for another origin = %d, want 401", status)
	}
}

func TestLockoutAfterFailures(t *testing.T) {
	h := newHarness(t)
	b := h.browser(admin1)
	key := newSoftKey(t, testOrigin, "localhost")
	if status := b.enroll(key, h.enrollToken(admin1, "Owner key")); status != http.StatusOK {
		t.Fatalf("enroll = %d", status)
	}
	stranger := newSoftKey(t, testOrigin, "localhost")
	stranger.handle = []byte("nobody")
	for i := 0; i < maxFailures; i++ {
		if status := b.signIn(stranger); status != http.StatusUnauthorized {
			t.Fatalf("attempt %d = %d, want 401", i, status)
		}
	}
	if status := b.signIn(key); status != http.StatusTooManyRequests {
		t.Fatalf("after %d failures the right key got %d, want 429", maxFailures, status)
	}
	if !strings.Contains(strings.Join(h.store.actions(), ","), ActionSignInLocked) {
		t.Fatal("lockout wasn't audited")
	}
	h.clock.add(lockoutDuration + time.Second)
	if status := b.signIn(key); status != http.StatusOK {
		t.Fatalf("after the lockout = %d", status)
	}
}

func TestSignInRefusedWithoutAudit(t *testing.T) {
	h := newHarness(t)
	b := h.browser(admin1)
	key := newSoftKey(t, testOrigin, "localhost")
	if status := b.enroll(key, h.enrollToken(admin1, "Owner key")); status != http.StatusOK {
		t.Fatalf("enroll = %d", status)
	}
	h.store.mu.Lock()
	h.store.failAudit = true
	h.store.mu.Unlock()
	if status := b.signIn(key); status == http.StatusOK {
		t.Fatal("signed in although the audit log couldn't be written")
	}
	if resp, _ := b.do(http.MethodGet, "/", nil, ""); resp.StatusCode == http.StatusOK {
		t.Fatal("got a session anyway")
	}
}

func TestIdleTimeoutIgnoresAutoRefresh(t *testing.T) {
	h := newHarness(t)
	b := h.browser(admin1)
	key := newSoftKey(t, testOrigin, "localhost")
	b.enroll(key, h.enrollToken(admin1, "Owner key"))
	if status := b.signIn(key); status != http.StatusOK {
		t.Fatalf("sign in = %d", status)
	}
	for i := 0; i < 14; i++ {
		h.clock.add(time.Minute)
		if resp, _ := b.do(http.MethodGet, "/?auto=1", nil, ""); resp.StatusCode != http.StatusOK {
			t.Fatalf("refresh %d = %d", i, resp.StatusCode)
		}
	}
	h.clock.add(2 * time.Minute)
	if resp, _ := b.do(http.MethodGet, "/?auto=1", nil, ""); resp.StatusCode != http.StatusSeeOther {
		t.Fatalf("an idle session survived on auto-refresh alone (%d)", resp.StatusCode)
	}
}

func TestSessionMaxAge(t *testing.T) {
	h := newHarness(t)
	b := h.browser(admin1)
	key := newSoftKey(t, testOrigin, "localhost")
	b.enroll(key, h.enrollToken(admin1, "Owner key"))
	b.signIn(key)
	for elapsed := time.Duration(0); elapsed < sessionMaxAge; elapsed += 10 * time.Minute {
		h.clock.add(10 * time.Minute)
		b.do(http.MethodGet, "/", nil, "")
	}
	h.clock.add(time.Minute)
	if resp, _ := b.do(http.MethodGet, "/", nil, ""); resp.StatusCode != http.StatusSeeOther {
		t.Fatalf("session outlived %v (%d)", sessionMaxAge, resp.StatusCode)
	}
}

func TestSessionIsTiedToTheAccessIdentity(t *testing.T) {
	h := newHarness(t)
	b := h.browser(admin1)
	key := newSoftKey(t, testOrigin, "localhost")
	b.enroll(key, h.enrollToken(admin1, "Owner key"))
	b.signIn(key)
	b.email = "other@example.com"
	if resp, _ := b.do(http.MethodGet, "/", nil, ""); resp.StatusCode != http.StatusSeeOther {
		t.Fatalf("session cookie worked for another Access identity (%d)", resp.StatusCode)
	}
}

var csrfField = regexp.MustCompile(`name="csrf" value="([^"]+)"`)

func TestLogoutNeedsCSRF(t *testing.T) {
	h := newHarness(t)
	b := h.browser(admin1)
	key := newSoftKey(t, testOrigin, "localhost")
	b.enroll(key, h.enrollToken(admin1, "Owner key"))
	b.signIn(key)
	if resp, _ := b.do(http.MethodPost, "/logout", strings.NewReader("csrf=wrong"), "application/x-www-form-urlencoded"); resp.StatusCode != http.StatusForbidden {
		t.Fatalf("logout with a bad token = %d, want 403", resp.StatusCode)
	}
	_, page := b.do(http.MethodGet, "/", nil, "")
	m := csrfField.FindStringSubmatch(page)
	if m == nil {
		t.Fatal("no csrf field on the dashboard")
	}
	form := url.Values{"csrf": {m[1]}}.Encode()
	if resp, _ := b.do(http.MethodPost, "/logout", strings.NewReader(form), "application/x-www-form-urlencoded"); resp.StatusCode != http.StatusSeeOther {
		t.Fatalf("logout = %d", resp.StatusCode)
	}
	if resp, _ := b.do(http.MethodGet, "/", nil, ""); resp.StatusCode != http.StatusSeeOther {
		t.Fatal("still signed in after logout")
	}
}

func TestDashboardWhenRelaydIsDown(t *testing.T) {
	h := newHarness(t)
	b := h.browser(admin1)
	key := newSoftKey(t, testOrigin, "localhost")
	b.enroll(key, h.enrollToken(admin1, "Owner key"))
	b.signIn(key)
	h.status.down = true
	resp, body := b.do(http.MethodGet, "/", nil, "")
	if resp.StatusCode != http.StatusOK || !strings.Contains(body, "isn't answering") {
		t.Fatalf("dashboard with relayd down = %d", resp.StatusCode)
	}
}

func TestAuditChainDetectsTampering(t *testing.T) {
	m := newMemStore()
	ctx := context.Background()
	for _, a := range []string{"one", "two", "three"} {
		_ = m.Audit(ctx, "x", a, "", "")
	}
	entries, _ := m.AllAudit(ctx)
	if VerifyChain(entries) != 0 {
		t.Fatal("intact chain reported broken")
	}
	edited := append([]AuditEntry(nil), entries...)
	edited[1].Detail = "changed"
	if VerifyChain(edited) != 2 {
		t.Fatal("edit not detected")
	}
	if VerifyChain(append(entries[:1:1], entries[2])) != 3 {
		t.Fatal("removal not detected")
	}
	if VerifyChain(entries[1:]) != 2 {
		t.Fatal("removing the first row not detected")
	}
}
