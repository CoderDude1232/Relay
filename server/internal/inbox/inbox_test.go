package inbox

import (
	"context"
	"errors"
	"strings"
	"testing"
	"time"

	"github.com/relayapp/relay-server/internal/store"
)

type fakeResend struct {
	mail    []Received // newest first
	failGet map[string]bool
	sent    []Outgoing
	gets    int
}

func (f *fakeResend) List(_ context.Context, after string) ([]Received, bool, error) {
	start := 0
	if after != "" {
		for i, m := range f.mail {
			if m.ID == after {
				start = i + 1
			}
		}
	}
	end := min(start+2, len(f.mail)) // pages of two
	var page []Received
	for _, m := range f.mail[start:end] {
		page = append(page, Received{ID: m.ID, To: m.To}) // the list has no received_for
	}
	return page, end < len(f.mail), nil
}

func (f *fakeResend) Get(_ context.Context, id string) (*Received, error) {
	f.gets++
	if f.failGet[id] {
		return nil, errors.New("HTTP 500")
	}
	for _, m := range f.mail {
		if m.ID == id {
			return &m, nil
		}
	}
	return nil, errors.New("HTTP 404")
}

func (f *fakeResend) Attachments(_ context.Context, id string) ([]Attachment, error) {
	return []Attachment{{ID: "att-1", Filename: "a.pdf", DownloadURL: "https://cdn.example.com/a.pdf"}}, nil
}

func (f *fakeResend) Send(_ context.Context, m Outgoing) (string, error) {
	f.sent = append(f.sent, m)
	return "sent-1", nil
}

type memStore struct {
	rows    []store.MailMessage
	replied map[int64]int64
}

func (s *memStore) KnownMail(_ context.Context, ids []string) (map[string]bool, error) {
	known := map[string]bool{}
	for _, r := range s.rows {
		for _, id := range ids {
			if r.ResendID == id {
				known[id] = true
			}
		}
	}
	return known, nil
}

func (s *memStore) InsertMail(_ context.Context, m store.MailMessage) (int64, error) {
	for _, r := range s.rows {
		if m.ResendID != "" && r.ResendID == m.ResendID {
			return 0, nil
		}
	}
	m.ID = int64(len(s.rows) + 1)
	s.rows = append(s.rows, m)
	return m.ID, nil
}

func (s *memStore) Mail(_ context.Context, id int64) (*store.MailMessage, error) {
	for _, r := range s.rows {
		if r.ID == id {
			return &r, nil
		}
	}
	return nil, store.ErrNotFound
}

func (s *memStore) MarkMailReplied(_ context.Context, id, at int64) error {
	if s.replied == nil {
		s.replied = map[int64]int64{}
	}
	s.replied[id] = at
	return nil
}

func (s *memStore) DeleteMailBefore(context.Context, int64) (int64, error) { return 0, nil }

func testInbox() (*Inbox, *fakeResend, *memStore) {
	api := &fakeResend{failGet: map[string]bool{}, mail: []Received{
		{ID: "e4", From: "Other <x@example.com>", To: strList{"me@lualock.dev"}, Subject: "not ours"},
		{ID: "e3", From: "TCAP <analyst@tat.example>", To: strList{"Relay Safety <Safety@relaymsg.app>"}, Subject: "Verify",
			HTML:      `<html><head><style>p{}</style></head><body><p>Hello&nbsp;there</p><script>bad()</script><p>Click <a href="https://tat.example/v">here</a></p></body></html>`,
			MessageID: "<m3@tat.example>", Headers: map[string]any{"References": "<m1@tat.example>"},
			Auth: map[string]string{"spf": "pass", "dkim": "pass", "dmarc": "pass"}, CreatedAt: "2026-12-20T01:30:48.293Z",
			Attachments: []Attachment{{ID: "att-1", Filename: "form.pdf", ContentType: "application/pdf", Size: 1234}}},
		{ID: "e2", From: "sam@example.com", To: strList{"support+ios@relaymsg.app"}, ReplyTo: strList{"Sam <sam.reply@example.com>"},
			Subject: "Help", Text: "My app won't open", MessageID: "<m2@example.com>", CreatedAt: "2026-12-19T10:00:00Z"},
		{ID: "e1", From: "a@b.example", To: strList{"x@elsewhere.example"}, ReceivedFor: strList{"press@relaymsg.app"},
			Subject: "Bcc'd", Text: "hi", CreatedAt: "2026-12-18T10:00:00Z"},
	}}
	st := &memStore{}
	ib := New(api, st, "relaymsg.app")
	ib.pause = 0
	ib.now = func() time.Time { return time.Date(2026, 12, 20, 12, 0, 0, 0, time.UTC) }
	return ib, api, st
}

func TestSync(t *testing.T) {
	ib, api, st := testInbox()
	api.failGet["e3"] = true
	n, err := ib.Sync(t.Context())
	if err == nil || n != 2 {
		t.Fatalf("first sync = %d, %v; want 2 stored then the failure", n, err)
	}
	if st.rows[0].ResendID != "e1" || st.rows[1].ResendID != "e2" {
		t.Fatal("not stored oldest first")
	}
	delete(api.failGet, "e3")
	n, err = ib.Sync(t.Context())
	if err != nil || n != 1 {
		t.Fatalf("second sync = %d, %v; want the one left behind", n, err)
	}
	if n, _ := ib.Sync(t.Context()); n != 0 || len(st.rows) != 3 {
		t.Fatalf("third sync stored %d", n)
	}
	if api.gets != 5 {
		t.Fatalf("%d fetches; want 5 (the failed one twice, the other domain's once)", api.gets)
	}
	for _, r := range st.rows {
		if r.ResendID == "e4" {
			t.Fatal("another domain's mail was stored")
		}
	}
	bcc, support, safety := st.rows[0], st.rows[1], st.rows[2]
	if bcc.Mailbox != "other" || bcc.Address != "press@relaymsg.app" {
		t.Fatalf("bcc = %s %s", bcc.Mailbox, bcc.Address)
	}
	if support.Mailbox != "support" || support.Peer != "sam@example.com" || support.Body != "My app won't open" {
		t.Fatalf("support = %+v", support)
	}
	if safety.Mailbox != "safety" || safety.Address != "safety@relaymsg.app" || safety.Auth != "spf=pass dkim=pass dmarc=pass" ||
		safety.References != "<m1@tat.example>" || safety.At != time.Date(2026, 12, 20, 1, 30, 48, 293e6, time.UTC).UnixMilli() {
		t.Fatalf("safety = %+v", safety)
	}
	if safety.Body != "Hello there\n\nClick here <https://tat.example/v>" {
		t.Fatalf("html as text = %q", safety.Body)
	}
	if !strings.Contains(safety.Attachments, `"filename":"form.pdf"`) || strings.Contains(safety.Attachments, "download") {
		t.Fatalf("attachments = %s", safety.Attachments)
	}
}

func TestReply(t *testing.T) {
	ib, api, st := testInbox()
	if _, err := ib.Sync(t.Context()); err != nil {
		t.Fatal(err)
	}
	support := st.rows[1]
	sent, err := ib.Reply(t.Context(), support.ID, "Try reinstalling.\n", "owner@example.com")
	if err != nil {
		t.Fatal(err)
	}
	m := api.sent[0]
	if m.From != "Relay Support <support@relaymsg.app>" || m.To != "sam.reply@example.com" || m.Subject != "Re: Help" {
		t.Fatalf("sent = %+v", m)
	}
	if m.Headers["In-Reply-To"] != "<m2@example.com>" || m.Headers["References"] != "<m2@example.com>" {
		t.Fatalf("headers = %v", m.Headers)
	}
	if !strings.HasPrefix(m.Text, "Try reinstalling.\n\nOn 19 Dec 2026 at 10:00 UTC, sam@example.com wrote:\n> My app won't open") {
		t.Fatalf("text = %q", m.Text)
	}
	if sent.Direction != "out" || sent.Peer != "sam@example.com" || sent.ReplyOf != support.ID || sent.SentBy != "owner@example.com" || st.replied[support.ID] == 0 {
		t.Fatalf("stored = %+v", sent)
	}
	safety := st.rows[2]
	if _, err := ib.Reply(t.Context(), safety.ID, "Thanks", "o"); err != nil {
		t.Fatal(err)
	}
	if h := api.sent[1].Headers["References"]; h != "<m1@tat.example> <m3@tat.example>" {
		t.Fatalf("references = %q", h)
	}
	if _, err := ib.Reply(t.Context(), sent.ID, "again", "o"); !errors.Is(err, ErrNotInbound) {
		t.Fatalf("replying to a sent message: %v", err)
	}
	f, err := ib.Attachment(t.Context(), safety.ID, "att-1")
	if err != nil || f.DownloadURL != "https://cdn.example.com/a.pdf" {
		t.Fatalf("attachment = %v, %v", f, err)
	}
	if _, err := ib.Attachment(t.Context(), safety.ID, "nope"); !errors.Is(err, ErrNoSuchFile) {
		t.Fatal("unknown attachment")
	}
}

func TestMailboxOf(t *testing.T) {
	for in, want := range map[string]string{"support@relaymsg.app": "support", "support+ios@relaymsg.app": "support",
		"safety@relaymsg.app": "safety", "ceo@relaymsg.app": "other", "": "other"} {
		if got := MailboxOf(in); got != want {
			t.Errorf("MailboxOf(%q) = %q, want %q", in, got, want)
		}
	}
	if replySubject("RE: x") != "RE: x" || replySubject("") != "Re: your email" {
		t.Fatal("replySubject")
	}
}
