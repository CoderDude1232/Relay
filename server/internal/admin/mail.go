package admin

// The Mail tab (docs/ADMIN_PANEL.md, "Mail"): email to the domain's
// addresses, pulled from Resend by relayd (internal/inbox), sorted by the
// address it was sent to, with replies sent from that address. Mail is shown
// as plain text only (email HTML is never rendered here), and attachments
// stay with Resend until opened.
//
// Replying and changing a message's status need the signed-in session and an
// audit entry, written first (no entry, no change), but no passkey tap.

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/jackc/pgx/v5"

	"github.com/relayapp/relay-server/internal/api"
	"github.com/relayapp/relay-server/internal/inbox"
)

const (
	mailPage      = 200
	mailThreadMax = 50
	maxMailReply  = 20000
)

// MailActions asks relayd to fetch new mail, send a reply, or link to a
// received file. nil in Config turns these off (the tab still lists mail).
type MailActions interface {
	SyncMail(ctx context.Context) (int, error)
	ReplyMail(ctx context.Context, id int64, body, by string) (to string, err error)
	MailFile(ctx context.Context, id int64, file string) (*api.MailFile, error)
}

// mailboxInfo is how the panel names each mailbox.
var mailboxInfo = map[string][2]string{
	"safety":   {"Safety", "Child safety, terrorism and law enforcement. NCMEC and Tech Against Terrorism write here."},
	"abuse":    {"Abuse", "Abuse reported by email."},
	"security": {"Security", "Vulnerability reports."},
	"legal":    {"Legal", "Legal process and notices."},
	"privacy":  {"Privacy", "Privacy and data requests."},
	"support":  {"Support", "Help with the app."},
	"hello":    {"Hello", "General contact."},
	"other":    {"Other", "Any other address at the domain."},
}

// urgentMailboxes are listed first and flagged.
var urgentMailboxes = map[string]bool{"safety": true, "abuse": true, "security": true}

func mailboxNames() []string { return append(append([]string{}, inbox.Mailboxes...), "other") }

// MailFileInfo describes a received file (the file stays with Resend).
type MailFileInfo struct {
	ID          string `json:"id"`
	Filename    string `json:"filename"`
	ContentType string `json:"contentType"`
	Size        int64  `json:"size"`
}

// Mail is one message, received or sent.
type Mail struct {
	ID        int64
	Direction string
	Mailbox   string
	Address   string
	Peer      string
	From      string
	To        string
	Cc        string
	ReplyTo   string
	Subject   string
	Body      string
	Auth      string
	Files     []MailFileInfo
	ReplyOf   int64
	SentBy    string
	Status    string
	RepliedAt int64
	At        int64
}

func (m Mail) MailboxLabel() string { return mailboxInfo[m.Mailbox][0] }
func (m Mail) Urgent() bool         { return urgentMailboxes[m.Mailbox] }

// authResult is spf, dkim or dmarc's result ("" if not given).
func (m Mail) authResult(kind string) string {
	for _, f := range strings.Fields(m.Auth) {
		if k, v, ok := strings.Cut(f, "="); ok && k == kind {
			return v
		}
	}
	return ""
}

// Verified: the sender's domain vouched for it (DMARC, or DKIM, passed).
func (m Mail) Verified() bool {
	return m.authResult("dmarc") == "pass" || m.authResult("dkim") == "pass"
}

// Forged: the sender's domain says it didn't send this (DMARC failed).
func (m Mail) Forged() bool { return m.authResult("dmarc") == "fail" }

// Snippet is the start of the body on one line.
func (m Mail) Snippet() string {
	s := strings.Join(strings.Fields(m.Body), " ")
	if utf8.RuneCountInString(s) > 140 {
		s = string([]rune(s)[:140]) + "…"
	}
	return s
}

// MARK: - Database

const mailColumns = `id, direction, mailbox, address, peer, from_header, to_header, cc_header, reply_to, subject, body,
	auth, attachments, reply_of, sent_by, status, replied_at, at`

func scanMail(row pgx.Row) (Mail, error) {
	var m Mail
	var files string
	err := row.Scan(&m.ID, &m.Direction, &m.Mailbox, &m.Address, &m.Peer, &m.From, &m.To, &m.Cc, &m.ReplyTo,
		&m.Subject, &m.Body, &m.Auth, &files, &m.ReplyOf, &m.SentBy, &m.Status, &m.RepliedAt, &m.At)
	if err == nil {
		_ = json.Unmarshal([]byte(files), &m.Files)
	}
	return m, err
}

// MailList lists received mail newest first; box "" is every mailbox.
func (d *DB) MailList(ctx context.Context, box, status string, limit int) ([]Mail, error) {
	rows, err := d.pool.Query(ctx, `SELECT `+mailColumns+` FROM mail_messages
		WHERE direction = 'in' AND status = $1 AND ($2 = '' OR mailbox = $2) ORDER BY at DESC LIMIT $3`, status, box, limit)
	if err != nil {
		return nil, err
	}
	return pgx.CollectRows(rows, func(r pgx.CollectableRow) (Mail, error) { return scanMail(r) })
}

// MailCounts counts received mail of a status in each mailbox.
func (d *DB) MailCounts(ctx context.Context, status string) (map[string]int64, error) {
	rows, err := d.pool.Query(ctx, `SELECT mailbox, count(*) FROM mail_messages WHERE direction = 'in' AND status = $1 GROUP BY 1`, status)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	counts := map[string]int64{}
	for rows.Next() {
		var box string
		var n int64
		if err := rows.Scan(&box, &n); err != nil {
			return nil, err
		}
		counts[box] = n
	}
	return counts, rows.Err()
}

func (d *DB) Mail(ctx context.Context, id int64) (*Mail, error) {
	m, err := scanMail(d.pool.QueryRow(ctx, `SELECT `+mailColumns+` FROM mail_messages WHERE id = $1`, id))
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, errNotFound
	}
	return &m, err
}

// MailThread is everything to and from one address, oldest first.
func (d *DB) MailThread(ctx context.Context, peer string, limit int) ([]Mail, error) {
	rows, err := d.pool.Query(ctx, `SELECT * FROM (SELECT `+mailColumns+` FROM mail_messages WHERE peer = $1
		ORDER BY at DESC LIMIT $2) t ORDER BY at`, peer, limit)
	if err != nil {
		return nil, err
	}
	return pgx.CollectRows(rows, func(r pgx.CollectableRow) (Mail, error) { return scanMail(r) })
}

func (d *DB) SetMailStatus(ctx context.Context, id int64, status string) error {
	tag, err := d.pool.Exec(ctx, `UPDATE mail_messages SET status = $1 WHERE id = $2 AND direction = 'in'`, status, id)
	if err == nil && tag.RowsAffected() == 0 {
		return errNotFound
	}
	return err
}

// MARK: - Pages

type mailboxTab struct {
	Name, Label, About string
	Count              int64
	Urgent             bool
}

type mailListData struct {
	PageHeader
	Box       string
	BoxLabel  string
	BoxAbout  string
	Status    string
	Tabs      []mailboxTab
	OpenTotal int64
	List      []Mail
	Limit     int
	DBErr     bool
	CanSync   bool
	Notice    string
	Error     string
}

var mailStatuses = map[string]string{"open": "Open", "done": "Done", "spam": "Spam"}

func (s *Server) handleMailList(w http.ResponseWriter, r *http.Request) {
	sess := s.requireSession(w, r)
	if sess == nil {
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 5*time.Second)
	defer cancel()
	q := r.URL.Query()
	box := q.Get("box")
	if _, ok := mailboxInfo[box]; !ok {
		box = ""
	}
	status := q.Get("status")
	if _, ok := mailStatuses[status]; !ok {
		status = "open"
	}
	d := mailListData{PageHeader: s.header(r.Context(), sess, "mail"), Box: box, Status: status, Limit: mailPage, CanSync: s.mail != nil}
	if box != "" {
		d.BoxLabel, d.BoxAbout = mailboxInfo[box][0], mailboxInfo[box][1]
	}
	switch done := q.Get("done"); {
	case strings.HasPrefix(done, "synced-"):
		if n, err := strconv.Atoi(strings.TrimPrefix(done, "synced-")); err == nil {
			d.Notice = fmt.Sprintf("Checked Resend: %d new message%s.", n, plural(n))
		}
	case done == "syncfailed":
		d.Error = "Couldn't reach Resend. relayd checks again every minute."
	}
	counts, err := s.store.MailCounts(ctx, "open")
	if err != nil {
		d.DBErr = true
	}
	for _, name := range mailboxNames() {
		info := mailboxInfo[name]
		d.Tabs = append(d.Tabs, mailboxTab{Name: name, Label: info[0], About: info[1], Count: counts[name], Urgent: urgentMailboxes[name]})
		d.OpenTotal += counts[name]
	}
	if list, err := s.store.MailList(ctx, box, status, mailPage); err == nil {
		d.List = list
	} else {
		d.DBErr = true
	}
	s.render(w, "mail.html", d)
}

type mailData struct {
	PageHeader
	Mail     *Mail
	Thread   []Mail
	CanReply bool
	Statuses map[string]string
	Notice   string
	Error    string
	Draft    string
}

func (s *Server) mailFromPath(w http.ResponseWriter, r *http.Request, ctx context.Context) (*Mail, bool) {
	id, err := strconv.ParseInt(r.PathValue("id"), 10, 64)
	if err != nil || id <= 0 {
		http.NotFound(w, r)
		return nil, false
	}
	m, err := s.store.Mail(ctx, id)
	if errors.Is(err, errNotFound) {
		http.NotFound(w, r)
		return nil, false
	}
	if err != nil {
		http.Error(w, "Couldn't read the database", http.StatusInternalServerError)
		return nil, false
	}
	return m, true
}

func (s *Server) handleMail(w http.ResponseWriter, r *http.Request) {
	sess := s.requireSession(w, r)
	if sess == nil {
		return
	}
	notice := ""
	switch r.URL.Query().Get("done") {
	case "sent":
		notice = "Reply sent."
	case "status":
		notice = "Saved."
	}
	s.renderMail(w, r, sess, notice, "", "")
}

func (s *Server) renderMail(w http.ResponseWriter, r *http.Request, sess *session, notice, errMsg, draft string) {
	ctx, cancel := context.WithTimeout(r.Context(), 5*time.Second)
	defer cancel()
	m, ok := s.mailFromPath(w, r, ctx)
	if !ok {
		return
	}
	d := mailData{PageHeader: s.header(r.Context(), sess, "mail"), Mail: m, Statuses: mailStatuses,
		CanReply: s.mail != nil && m.Direction == "in", Notice: notice, Error: errMsg, Draft: draft}
	if m.Peer != "" {
		d.Thread, _ = s.store.MailThread(ctx, m.Peer, mailThreadMax)
	}
	if errMsg != "" {
		w.WriteHeader(http.StatusBadRequest)
	}
	s.render(w, "mail-message.html", d)
}

// handleMailStatus marks a received message open, done or spam.
func (s *Server) handleMailStatus(w http.ResponseWriter, r *http.Request) {
	sess := s.requirePostSession(w, r)
	if sess == nil {
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 5*time.Second)
	defer cancel()
	m, ok := s.mailFromPath(w, r, ctx)
	if !ok {
		return
	}
	status := r.PostForm.Get("status")
	if _, ok := mailStatuses[status]; !ok || m.Direction != "in" {
		s.renderMail(w, r, sess, "", "Pick open, done or spam.", "")
		return
	}
	target := strconv.FormatInt(m.ID, 10)
	if s.audit(ctx, sess.email, ActionMailStatus, target, fmt.Sprintf("%s → %s · %s@ from %s", m.Status, status, m.Mailbox, m.Peer)) != nil {
		s.renderMail(w, r, sess, "", "The audit log couldn't be written, so nothing changed.", "")
		return
	}
	if err := s.store.SetMailStatus(ctx, m.ID, status); err != nil {
		s.renderMail(w, r, sess, "", "Couldn't save it.", "")
		return
	}
	if r.PostForm.Get("next") == "list" {
		http.Redirect(w, r, "/mail?box="+m.Mailbox, http.StatusSeeOther)
		return
	}
	http.Redirect(w, r, "/mail/"+target+"?done=status", http.StatusSeeOther)
}

// handleMailReply sends a reply from the address the mail was sent to.
func (s *Server) handleMailReply(w http.ResponseWriter, r *http.Request) {
	sess := s.requirePostSession(w, r)
	if sess == nil {
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 30*time.Second)
	defer cancel()
	m, ok := s.mailFromPath(w, r, ctx)
	if !ok {
		return
	}
	body := strings.ReplaceAll(r.PostForm.Get("body"), "\r\n", "\n")
	if s.mail == nil || m.Direction != "in" {
		s.renderMail(w, r, sess, "", "Replies are off: relayadmin can't reach relayd.", body)
		return
	}
	if strings.TrimSpace(body) == "" || utf8.RuneCountInString(body) > maxMailReply || !utf8.ValidString(body) {
		s.renderMail(w, r, sess, "", "Write a reply of up to 20,000 characters.", body)
		return
	}
	target := strconv.FormatInt(m.ID, 10)
	detail := fmt.Sprintf("from %s to %s · %q · %d characters", m.Address, m.Peer, m.Subject, utf8.RuneCountInString(body))
	if s.audit(ctx, sess.email, ActionMailReplied, target, detail) != nil {
		s.renderMail(w, r, sess, "", "The audit log couldn't be written, so nothing was sent.", body)
		return
	}
	if _, err := s.mail.ReplyMail(ctx, m.ID, body, sess.email); err != nil {
		_ = s.audit(context.WithoutCancel(ctx), sess.email, ActionMailFailed, target, "reply: "+err.Error())
		s.renderMail(w, r, sess, "", "The reply couldn't be sent. Nothing went out; your text is below.", body)
		return
	}
	if r.PostForm.Get("done") == "1" && m.Status == "open" {
		if s.audit(ctx, sess.email, ActionMailStatus, target, fmt.Sprintf("open → done · %s@ from %s (replied)", m.Mailbox, m.Peer)) == nil {
			_ = s.store.SetMailStatus(ctx, m.ID, "done")
		}
	}
	http.Redirect(w, r, "/mail/"+target+"?done=sent", http.StatusSeeOther)
}

// handleMailSync asks relayd to check Resend now.
func (s *Server) handleMailSync(w http.ResponseWriter, r *http.Request) {
	sess := s.requirePostSession(w, r)
	if sess == nil {
		return
	}
	if s.mail == nil {
		http.Redirect(w, r, "/mail?done=syncfailed", http.StatusSeeOther)
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 2*time.Minute)
	defer cancel()
	n, err := s.mail.SyncMail(ctx)
	if err != nil {
		http.Redirect(w, r, "/mail?done=syncfailed", http.StatusSeeOther)
		return
	}
	http.Redirect(w, r, fmt.Sprintf("/mail?done=synced-%d", n), http.StatusSeeOther)
}

// handleMailFile sends the browser to a fresh Resend link for a received
// file, and records that it was opened.
// A link, not a form: the CSP's form-action would stop a form's redirect to
// another site.
func (s *Server) handleMailFile(w http.ResponseWriter, r *http.Request) {
	sess := s.requireSession(w, r)
	if sess == nil {
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 30*time.Second)
	defer cancel()
	m, ok := s.mailFromPath(w, r, ctx)
	if !ok {
		return
	}
	file := r.PathValue("file")
	var info *MailFileInfo
	for i := range m.Files {
		if m.Files[i].ID == file {
			info = &m.Files[i]
		}
	}
	if info == nil || s.mail == nil {
		http.NotFound(w, r)
		return
	}
	target := strconv.FormatInt(m.ID, 10)
	if s.audit(ctx, sess.email, ActionMailFileOpened, target, fmt.Sprintf("%s (%s, %s) · %s@ from %s", info.Filename, info.ContentType, formatBytes(info.Size), m.Mailbox, m.Peer)) != nil {
		s.renderMail(w, r, sess, "", "The audit log couldn't be written, so the file wasn't opened.", "")
		return
	}
	f, err := s.mail.MailFile(ctx, m.ID, file)
	if err != nil || !strings.HasPrefix(f.URL, "https://") {
		s.renderMail(w, r, sess, "", "Couldn't get the file from Resend.", "")
		return
	}
	http.Redirect(w, r, f.URL, http.StatusSeeOther)
}
