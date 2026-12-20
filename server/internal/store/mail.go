package store

import (
	"context"
	"errors"

	"github.com/jackc/pgx/v5"
)

// MailMessage is one email to or from the domain's addresses (the panel's
// Mail tab; see internal/inbox).
type MailMessage struct {
	ID          int64
	ResendID    string
	Direction   string // "in" or "out"
	Mailbox     string // support, safety, … or other
	Address     string // our address: the one written to, or replied from
	Peer        string // the other side's bare address, lowercase
	From        string
	To          string
	Cc          string
	ReplyTo     string
	Subject     string
	Body        string // plain text
	MessageID   string
	References  string
	Auth        string // "spf=pass dkim=pass dmarc=pass"
	Attachments string // JSON: [{id, filename, contentType, size}]
	ReplyOf     int64
	SentBy      string
	Status      string
	RepliedAt   int64
	At          int64 // unix ms
}

// KnownMail reports which Resend ids are stored already.
func (s *Store) KnownMail(ctx context.Context, resendIDs []string) (map[string]bool, error) {
	rows, err := s.db.Query(ctx, `SELECT resend_id FROM mail_messages WHERE resend_id = ANY($1)`, resendIDs)
	if err != nil {
		return nil, err
	}
	ids, err := pgx.CollectRows(rows, pgx.RowTo[string])
	if err != nil {
		return nil, err
	}
	known := make(map[string]bool, len(ids))
	for _, id := range ids {
		known[id] = true
	}
	return known, nil
}

// InsertMail stores a message; a Resend id already stored is skipped (id 0).
func (s *Store) InsertMail(ctx context.Context, m MailMessage) (int64, error) {
	status := m.Status
	if status == "" {
		status = "open"
	}
	var id int64
	err := s.db.QueryRow(ctx, `INSERT INTO mail_messages (resend_id, direction, mailbox, address, peer, from_header, to_header,
		cc_header, reply_to, subject, body, message_id, refs, auth, attachments, reply_of, sent_by, status, at)
		VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13, $14, $15, $16, $17, $18, $19)
		ON CONFLICT (resend_id) WHERE resend_id <> '' DO NOTHING RETURNING id`,
		m.ResendID, m.Direction, m.Mailbox, m.Address, m.Peer, m.From, m.To, m.Cc, m.ReplyTo, m.Subject, m.Body,
		m.MessageID, m.References, m.Auth, m.Attachments, m.ReplyOf, m.SentBy, status, m.At).Scan(&id)
	if errors.Is(err, pgx.ErrNoRows) {
		return 0, nil
	}
	return id, err
}

// Mail returns one stored message.
func (s *Store) Mail(ctx context.Context, id int64) (*MailMessage, error) {
	var m MailMessage
	err := s.db.QueryRow(ctx, `SELECT id, resend_id, direction, mailbox, address, peer, from_header, to_header, cc_header,
		reply_to, subject, body, message_id, refs, auth, attachments, reply_of, sent_by, status, replied_at, at
		FROM mail_messages WHERE id = $1`, id).Scan(&m.ID, &m.ResendID, &m.Direction, &m.Mailbox, &m.Address, &m.Peer,
		&m.From, &m.To, &m.Cc, &m.ReplyTo, &m.Subject, &m.Body, &m.MessageID, &m.References, &m.Auth, &m.Attachments,
		&m.ReplyOf, &m.SentBy, &m.Status, &m.RepliedAt, &m.At)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, ErrNotFound
	}
	return &m, err
}

// MarkMailReplied records when a message was last answered.
func (s *Store) MarkMailReplied(ctx context.Context, id, at int64) error {
	_, err := s.db.Exec(ctx, `UPDATE mail_messages SET replied_at = $1 WHERE id = $2`, at, id)
	return err
}

// DeleteMailBefore removes messages older than before (unix ms).
func (s *Store) DeleteMailBefore(ctx context.Context, before int64) (int64, error) {
	tag, err := s.db.Exec(ctx, `DELETE FROM mail_messages WHERE at < $1`, before)
	return tag.RowsAffected(), err
}
