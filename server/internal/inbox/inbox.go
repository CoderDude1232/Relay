// Package inbox brings mail sent to the domain's addresses (support@,
// safety@, …) into the admin panel's Mail tab, and sends the panel's replies.
// Resend receives the mail; relayd pulls it every minute, keeps a plain-text
// copy in mail_messages, and deletes copies after two years. Attachments are
// only described: the files stay with Resend and are fetched on request.
package inbox

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"net/mail"
	"strings"
	"sync"
	"time"
	"unicode/utf8"

	"github.com/relayapp/relay-server/internal/store"
)

// Mailboxes are the addresses the panel sorts mail into, most urgent first.
// Mail to any other address at the domain goes in "other".
var Mailboxes = []string{"safety", "abuse", "security", "legal", "privacy", "support", "hello"}

// senderNames are the display names replies go out under.
var senderNames = map[string]string{
	"safety": "Relay Safety", "abuse": "Relay Abuse", "security": "Relay Security", "legal": "Relay Legal",
	"privacy": "Relay Privacy", "support": "Relay Support",
}

const (
	maxBody    = 256 << 10
	maxSubject = 998
	keepFor    = 2 * 365 * 24 * time.Hour
	maxPages   = 20
	// getPause keeps a first sync under Resend's request rate.
	getPause = 600 * time.Millisecond
)

var (
	ErrNotInbound = errors.New("inbox: not a received message")
	ErrNoSuchFile = errors.New("inbox: no such attachment")
)

// Store is the part of the store the inbox uses.
type Store interface {
	KnownMail(ctx context.Context, resendIDs []string) (map[string]bool, error)
	InsertMail(ctx context.Context, m store.MailMessage) (int64, error)
	Mail(ctx context.Context, id int64) (*store.MailMessage, error)
	MarkMailReplied(ctx context.Context, id, at int64) error
	DeleteMailBefore(ctx context.Context, before int64) (int64, error)
}

// Inbox syncs and replies.
type Inbox struct {
	api    Resend
	store  Store
	domain string // "relaymsg.app"
	now    func() time.Time
	pause  time.Duration
	mu     sync.Mutex
	// skipped are Resend ids checked and found not to be for the domain
	// (another domain on the same Resend team), so they aren't fetched again.
	skipped map[string]bool
}

func New(api Resend, st Store, domain string) *Inbox {
	return &Inbox{api: api, store: st, domain: strings.ToLower(domain), now: time.Now, pause: getPause, skipped: map[string]bool{}}
}

// Run syncs every interval until ctx ends.
func (ib *Inbox) Run(ctx context.Context, every time.Duration) {
	t := time.NewTicker(every)
	defer t.Stop()
	for {
		sctx, cancel := context.WithTimeout(ctx, 5*time.Minute)
		if n, err := ib.Sync(sctx); err != nil {
			slog.Warn("inbox: sync failed", "err", err.Error())
		} else if n > 0 {
			slog.Info("inbox: new mail", "count", n)
		}
		cancel()
		select {
		case <-ctx.Done():
			return
		case <-t.C:
		}
	}
}

// Sync stores mail received since the last sync and returns how many
// messages were new. Messages are stored oldest first, so a failure part
// way leaves no gap: the next sync picks up from the oldest one missing.
func (ib *Inbox) Sync(ctx context.Context) (int, error) {
	ib.mu.Lock()
	defer ib.mu.Unlock()
	var fresh []Received
	after := ""
	for page := 0; page < maxPages; page++ {
		list, more, err := ib.api.List(ctx, after)
		if err != nil {
			return 0, err
		}
		if len(list) == 0 {
			break
		}
		ids := make([]string, len(list))
		for i, e := range list {
			ids[i] = e.ID
		}
		known, err := ib.store.KnownMail(ctx, ids)
		if err != nil {
			return 0, err
		}
		reachedKnown := false
		for _, e := range list {
			if known[e.ID] || ib.skipped[e.ID] {
				reachedKnown = true
				continue
			}
			fresh = append(fresh, e)
		}
		if reachedKnown || !more {
			break
		}
		after = list[len(list)-1].ID
	}
	stored := 0
	for i := len(fresh) - 1; i >= 0; i-- {
		// The list doesn't say who a Bcc was for; the full message does.
		full, err := ib.api.Get(ctx, fresh[i].ID)
		if err != nil {
			return stored, err
		}
		if ib.ourAddress(*full) == "" {
			ib.skipped[full.ID] = true // another domain on the same Resend team
			continue
		}
		id, err := ib.store.InsertMail(ctx, ib.message(full))
		if err != nil {
			return stored, err
		}
		if id != 0 {
			stored++
		}
		if i > 0 && ib.pause > 0 {
			select {
			case <-ctx.Done():
				return stored, ctx.Err()
			case <-time.After(ib.pause):
			}
		}
	}
	if _, err := ib.store.DeleteMailBefore(ctx, ib.now().Add(-keepFor).UnixMilli()); err != nil {
		return stored, err
	}
	return stored, nil
}

// bareAddress is an address's email part, lowercase ("" if unreadable).
func bareAddress(s string) string {
	if a, err := mail.ParseAddress(s); err == nil {
		return strings.ToLower(a.Address)
	}
	s = strings.ToLower(strings.Trim(strings.TrimSpace(s), "<>"))
	if strings.Count(s, "@") == 1 && !strings.ContainsAny(s, " <>\"") {
		return s
	}
	return ""
}

// ourAddress is the first address at the domain the mail was sent to.
func (ib *Inbox) ourAddress(e Received) string {
	for _, list := range [][]string{e.ReceivedFor, e.To, e.Cc} {
		for _, s := range list {
			if a := bareAddress(s); strings.HasSuffix(a, "@"+ib.domain) {
				return a
			}
		}
	}
	return ""
}

// MailboxOf sorts an address at the domain into a mailbox. A "+tag" is
// ignored (support+ios@ is support).
func MailboxOf(address string) string {
	local, _, _ := strings.Cut(address, "@")
	local, _, _ = strings.Cut(local, "+")
	for _, m := range Mailboxes {
		if local == m {
			return m
		}
	}
	return "other"
}

func clip(s string, n int) string {
	if len(s) <= n {
		return s
	}
	s = s[:n]
	for !utf8.ValidString(s) {
		s = s[:len(s)-1]
	}
	return s
}

func headerString(h map[string]any, name string) string {
	for k, v := range h {
		if strings.EqualFold(k, name) {
			switch v := v.(type) {
			case string:
				return v
			case []any:
				if len(v) > 0 {
					s, _ := v[0].(string)
					return s
				}
			}
		}
	}
	return ""
}

func (ib *Inbox) message(e *Received) store.MailMessage {
	address := ib.ourAddress(*e)
	body := strings.TrimSpace(e.Text)
	if body == "" && e.HTML != "" {
		body = htmlToText(e.HTML)
	}
	var auth []string
	for _, k := range []string{"spf", "dkim", "dmarc"} {
		if v := e.Auth[k]; v != "" {
			auth = append(auth, k+"="+v)
		}
	}
	files := make([]Attachment, 0, len(e.Attachments))
	for _, a := range e.Attachments {
		files = append(files, Attachment{ID: a.ID, Filename: clip(a.Filename, 255), ContentType: clip(a.ContentType, 100), Size: a.Size})
	}
	filesJSON, _ := json.Marshal(files)
	at := ib.now().UnixMilli()
	if t, err := time.Parse(time.RFC3339Nano, e.CreatedAt); err == nil {
		at = t.UnixMilli()
	}
	return store.MailMessage{
		ResendID: e.ID, Direction: "in", Mailbox: MailboxOf(address), Address: address, Peer: bareAddress(e.From),
		From: clip(e.From, 500), To: clip(strings.Join(e.To, ", "), 2000), Cc: clip(strings.Join(e.Cc, ", "), 2000),
		ReplyTo: clip(strings.Join(e.ReplyTo, ", "), 500), Subject: clip(e.Subject, maxSubject), Body: clip(body, maxBody),
		MessageID: clip(e.MessageID, 500), References: clip(headerString(e.Headers, "references"), 4000),
		Auth: strings.Join(auth, " "), Attachments: string(filesJSON), At: at,
	}
}

// replySubject adds "Re: " unless it's there already.
func replySubject(s string) string {
	if strings.HasPrefix(strings.ToLower(strings.TrimSpace(s)), "re:") {
		return s
	}
	if s == "" {
		return "Re: your email"
	}
	return "Re: " + s
}

// quoted is the original message under the reply, "> " on each line.
func quoted(m *store.MailMessage) string {
	orig := clip(m.Body, 8000)
	lines := strings.Split(orig, "\n")
	for i, l := range lines {
		lines[i] = "> " + l
	}
	when := time.UnixMilli(m.At).UTC().Format("2 Jan 2006 at 15:04 UTC")
	return fmt.Sprintf("On %s, %s wrote:\n%s", when, m.From, strings.Join(lines, "\n"))
}

// Reply sends body as a reply to received message id, from the address it
// was sent to, and stores what was sent.
func (ib *Inbox) Reply(ctx context.Context, id int64, body, by string) (*store.MailMessage, error) {
	m, err := ib.store.Mail(ctx, id)
	if err != nil {
		return nil, err
	}
	if m.Direction != "in" || m.Address == "" {
		return nil, ErrNotInbound
	}
	to := m.Peer
	if r := bareAddress(strings.Split(m.ReplyTo, ",")[0]); r != "" {
		to = r
	}
	if to == "" {
		return nil, ErrNotInbound
	}
	name := senderNames[m.Mailbox]
	if name == "" {
		name = "Relay"
	}
	// From the address written to, without a "+tag".
	local, domain, _ := strings.Cut(m.Address, "@")
	local, _, _ = strings.Cut(local, "+")
	out := Outgoing{
		From: fmt.Sprintf("%s <%s@%s>", name, local, domain), To: to, Subject: replySubject(m.Subject),
		Text: strings.TrimRight(body, "\n ") + "\n\n" + quoted(m),
	}
	if m.MessageID != "" {
		out.Headers = map[string]string{
			"In-Reply-To": m.MessageID,
			"References":  strings.TrimSpace(m.References + " " + m.MessageID),
		}
	}
	rid, err := ib.api.Send(ctx, out)
	if err != nil {
		return nil, err
	}
	now := ib.now().UnixMilli()
	sent := store.MailMessage{
		ResendID: rid, Direction: "out", Mailbox: m.Mailbox, Address: m.Address, Peer: m.Peer, From: out.From, To: to,
		Subject: out.Subject, Body: out.Text, ReplyOf: m.ID, SentBy: by, Status: "done", Attachments: "[]", At: now,
	}
	// The mail has gone: a failure to record it is logged, not returned.
	if sent.ID, err = ib.store.InsertMail(context.WithoutCancel(ctx), sent); err != nil {
		slog.Error("inbox: reply sent but not stored", "mail", id, "err", err.Error())
	}
	if err := ib.store.MarkMailReplied(context.WithoutCancel(ctx), m.ID, now); err != nil {
		slog.Error("inbox: reply not marked", "mail", id, "err", err.Error())
	}
	return &sent, nil
}

// Attachment returns a received file's description with a fresh link to it
// (Resend's links last about an hour).
func (ib *Inbox) Attachment(ctx context.Context, id int64, fileID string) (*Attachment, error) {
	m, err := ib.store.Mail(ctx, id)
	if err != nil {
		return nil, err
	}
	if m.Direction != "in" || m.ResendID == "" {
		return nil, ErrNotInbound
	}
	files, err := ib.api.Attachments(ctx, m.ResendID)
	if err != nil {
		return nil, err
	}
	for _, f := range files {
		if f.ID == fileID && strings.HasPrefix(f.DownloadURL, "https://") {
			return &f, nil
		}
	}
	return nil, ErrNoSuchFile
}
