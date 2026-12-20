package admin

import (
	"net/http"
	"net/url"
	"strings"
	"testing"
	"time"
)

func (h *harness) withMail() {
	h.mail.store = h.store
	h.store.mu.Lock()
	defer h.store.mu.Unlock()
	now := time.Now().UnixMilli()
	h.store.mail = []Mail{
		{ID: 1, Direction: "in", Mailbox: "support", Address: "support@relaymsg.app", Peer: "sam@example.com",
			From: "Sam <sam@example.com>", To: "support@relaymsg.app", Subject: "Can't sign in", Status: "done",
			Body: "old one", Auth: "spf=pass dkim=pass dmarc=pass", At: now - 7200000},
		{ID: 2, Direction: "in", Mailbox: "support", Address: "support@relaymsg.app", Peer: "sam@example.com",
			From: "Sam <sam@example.com>", To: "support@relaymsg.app", Subject: "Still can't sign in", Status: "open",
			Body: "Help <script>alert(1)</script>\nthanks", Auth: "spf=softfail dkim=fail dmarc=none", At: now - 3600000,
			Files: []MailFileInfo{{ID: "file-1", Filename: "screen.png", ContentType: "image/png", Size: 2048}}},
		{ID: 3, Direction: "in", Mailbox: "safety", Address: "safety@relaymsg.app", Peer: "analyst@tat.example",
			From: "TCAP <analyst@tat.example>", To: "safety@relaymsg.app", Subject: "Verification", Status: "open",
			Body: "Please verify", Auth: "spf=pass dkim=pass dmarc=pass", At: now - 60000},
	}
}

func TestMailList(t *testing.T) {
	h, b := signedInWithReport(t)
	h.withMail()
	_, page := b.do(http.MethodGet, "/mail", nil, "")
	for _, want := range []string{"Still can&#39;t sign in", "Verification", `<span class="pill bad">Safety</span>`,
		"Unverified sender", "1 file", `Mail <span class="badge">2</span>`} {
		if !strings.Contains(page, want) {
			t.Fatalf("mail list lacks %q", want)
		}
	}
	if strings.Contains(page, "Can&#39;t sign in<") {
		t.Fatal("done mail listed as open")
	}
	_, page = b.do(http.MethodGet, "/mail?box=support&status=done", nil, "")
	if !strings.Contains(page, "Can&#39;t sign in") || strings.Contains(page, "Verification") {
		t.Fatal("box and status filters")
	}
	_, page = b.do(http.MethodGet, "/mail/2", nil, "")
	if strings.Contains(page, "<script>alert") || !strings.Contains(page, "Help &lt;script&gt;alert(1)&lt;/script&gt;") {
		t.Fatal("mail body must be escaped text")
	}
	if !strings.Contains(page, "Everything with sam@example.com") || !strings.Contains(page, "From <strong>support@relaymsg.app</strong>") {
		t.Fatal("thread or reply form missing")
	}
	_, page = b.do(http.MethodGet, "/mail/3", nil, "")
	if !strings.Contains(page, "Mail to safety@ can describe") {
		t.Fatal("no safety warning")
	}
}

func TestMailReply(t *testing.T) {
	h, b := signedInWithReport(t)
	h.withMail()
	csrf := b.csrf("/mail/2")

	resp, page := b.postForm("/mail/2/reply", url.Values{"csrf": {csrf}, "body": {"  "}})
	if resp.StatusCode != http.StatusBadRequest || len(h.mail.replies) != 0 {
		t.Fatalf("empty reply: %d", resp.StatusCode)
	}

	h.store.mu.Lock()
	h.store.failAudit = true
	h.store.mu.Unlock()
	resp, page = b.postForm("/mail/2/reply", url.Values{"csrf": {csrf}, "body": {"Try again"}})
	if resp.StatusCode != http.StatusBadRequest || len(h.mail.replies) != 0 || !strings.Contains(page, "Try again</textarea>") {
		t.Fatal("a reply was sent without an audit entry, or the draft was lost")
	}
	h.store.mu.Lock()
	h.store.failAudit = false
	h.store.mu.Unlock()

	resp, _ = b.postForm("/mail/2/reply", url.Values{"csrf": {csrf}, "body": {"Try again\r\nthanks"}, "done": {"1"}})
	if resp.StatusCode != http.StatusSeeOther || resp.Header.Get("Location") != "/mail/2?done=sent" {
		t.Fatalf("reply = %d %s", resp.StatusCode, resp.Header.Get("Location"))
	}
	if len(h.mail.replies) != 1 || h.mail.replies[0] != "2:Try again\nthanks:owner@example.com" {
		t.Fatalf("replies = %q", h.mail.replies)
	}
	var replied bool
	for _, e := range h.store.audit[:h.mail.auditLen] {
		replied = replied || (e.Action == ActionMailReplied && e.Target == "2" && strings.Contains(e.Detail, "from support@relaymsg.app to sam@example.com"))
	}
	if !replied {
		t.Fatal("the audit entry wasn't written before sending")
	}
	if m, _ := h.store.Mail(t.Context(), 2); m.Status != "done" {
		t.Fatalf("status = %s, want done", m.Status)
	}

	h.mail.fail = true
	resp, page = b.postForm("/mail/3/reply", url.Values{"csrf": {csrf}, "body": {"Hello"}})
	if resp.StatusCode != http.StatusBadRequest || !strings.Contains(page, "couldn&#39;t be sent") {
		t.Fatal("send failure not shown")
	}
	if last := h.store.audit[len(h.store.audit)-1]; last.Action != ActionMailFailed {
		t.Fatalf("last audit = %s", last.Action)
	}
}

func TestMailStatusSyncAndFiles(t *testing.T) {
	h, b := signedInWithReport(t)
	h.withMail()
	csrf := b.csrf("/mail/3")
	resp, _ := b.postForm("/mail/3/status", url.Values{"csrf": {csrf}, "status": {"spam"}})
	if resp.StatusCode != http.StatusSeeOther {
		t.Fatalf("status = %d", resp.StatusCode)
	}
	if m, _ := h.store.Mail(t.Context(), 3); m.Status != "spam" {
		t.Fatal("not marked spam")
	}
	if last := h.store.audit[len(h.store.audit)-1]; last.Action != ActionMailStatus || !strings.Contains(last.Detail, "open → spam") {
		t.Fatalf("audit = %+v", last)
	}
	resp, _ = b.postForm("/mail/3/status", url.Values{"csrf": {csrf}, "status": {"deleted"}})
	if resp.StatusCode != http.StatusBadRequest {
		t.Fatal("unknown status accepted")
	}

	resp, _ = b.postForm("/mail/sync", url.Values{"csrf": {csrf}})
	if resp.Header.Get("Location") != "/mail?done=synced-2" || h.mail.syncs != 1 {
		t.Fatalf("sync = %s", resp.Header.Get("Location"))
	}

	resp, _ = b.do(http.MethodGet, "/mail/2/files/file-1", nil, "")
	if resp.StatusCode != http.StatusSeeOther || resp.Header.Get("Location") != "https://files.example.com/file-1" {
		t.Fatalf("file = %d %s", resp.StatusCode, resp.Header.Get("Location"))
	}
	if last := h.store.audit[len(h.store.audit)-1]; last.Action != ActionMailFileOpened || !strings.Contains(last.Detail, "screen.png") {
		t.Fatalf("audit = %+v", last)
	}
	resp, _ = b.do(http.MethodGet, "/mail/2/files/other", nil, "")
	if resp.StatusCode != http.StatusNotFound {
		t.Fatal("a file not on the message was fetched")
	}
	resp, _ = b.do(http.MethodGet, "/mail/99", nil, "")
	if resp.StatusCode != http.StatusNotFound {
		t.Fatal("missing mail")
	}
}
