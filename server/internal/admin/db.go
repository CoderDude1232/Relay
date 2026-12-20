package admin

import (
	"context"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"time"

	"github.com/go-webauthn/webauthn/webauthn"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
)

// Store is what the panel reads and writes. DB is the real one; tests use a
// fake.
type Store interface {
	Audit(ctx context.Context, actor, action, target, detail string) error
	AllAudit(ctx context.Context) ([]AuditEntry, error)

	Passkey(ctx context.Context, credentialID []byte) (*Passkey, error)
	Passkeys(ctx context.Context, email string) ([]Passkey, error)
	PasskeyUsed(ctx context.Context, credentialID []byte, cred webauthn.Credential) error
	CreateEnrollToken(ctx context.Context, token []byte, email, name string, expires time.Time) error
	EnrollToken(ctx context.Context, token []byte) (*EnrollToken, error)
	// Enroll stores the passkey and spends the token in one transaction; it
	// fails if the token is already gone.
	Enroll(ctx context.Context, token []byte, p Passkey) error

	Totals(ctx context.Context) (Totals, error)
	SignupsByDay(ctx context.Context) (map[int64]int64, error)

	// Reports lists reports newest first; status "" means all of them.
	Reports(ctx context.Context, status string, limit int) ([]Report, error)
	Report(ctx context.Context, id string) (*Report, error)
	// ReportContent is what the reporter wrote and chose to forward.
	ReportContent(ctx context.Context, id string) (*ReportContent, error)
	// ReportAttachmentData is the kept copy of one forwarded attachment.
	ReportAttachmentData(ctx context.Context, reportID string, idx int) (contentType string, data []byte, err error)
	SetReportStatus(ctx context.Context, id, status string) error
	// ReportDevices lists a reported account's devices.
	ReportDevices(ctx context.Context, accountID string) ([]ReportDevice, error)
	// ReportReferrals lists the audit entries recording a report's referrals
	// and danger-to-life calls, oldest first.
	ReportReferrals(ctx context.Context, reportID string) ([]AuditEntry, error)
	// ReportMatches lists the report's files that match the known list.
	ReportMatches(ctx context.Context, reportID string) ([]HashMatch, error)

	// The known-fingerprints list (fingerprints.go). KnownHashes lists
	// entries newest first (removed ones instead with removed) and counts
	// the active ones; AddKnownHashes skips ones already on it and returns
	// how many it added.
	KnownHashes(ctx context.Context, query string, removed bool, limit int) ([]KnownHash, int64, error)
	KnownHash(ctx context.Context, id int64) (*KnownHash, error)
	AddKnownHashes(ctx context.Context, entries []KnownHash) (int, error)
	RemoveKnownHash(ctx context.Context, id int64) error

	// Mail (the Mail tab): received mail by mailbox and status, one
	// message, everything to and from one address, and a status change.
	MailList(ctx context.Context, box, status string, limit int) ([]Mail, error)
	MailCounts(ctx context.Context, status string) (map[string]int64, error)
	Mail(ctx context.Context, id int64) (*Mail, error)
	MailThread(ctx context.Context, peer string, limit int) ([]Mail, error)
	SetMailStatus(ctx context.Context, id int64, status string) error

	// Appeals lists banned iPhones' review requests newest first; status ""
	// means all of them.
	Appeals(ctx context.Context, status string, limit int) ([]Appeal, error)
	Appeal(ctx context.Context, id string) (*Appeal, error)
}

// ReportDevice is one device of a reported account (no tokens).
type ReportDevice struct {
	DeviceID uint32
	AddedAt  int64
	// TokenAt is when it last sent a DeviceCheck token, 0 if never: a
	// device without one can't be marked with Apple until it sends one.
	TokenAt      int64
	Marked       bool
	BlockPending bool
}

// Blocked is whether the device is refused already.
func (d ReportDevice) Blocked() bool { return d.Marked || d.BlockPending }

// Appeal statuses (relayd's store.Appeal*).
const (
	AppealOpen     = "open"
	AppealApproved = "approved"
	AppealDeclined = "declined"
	AppealRedeemed = "redeemed"
)

// Appeal is a banned iPhone's request for review: no token, no secret.
type Appeal struct {
	ID        string
	Status    string
	CreatedAt int64
	DecidedAt int64
	Message   string
	// BanMonth is when Apple says the phone was marked, YYYY-MM.
	BanMonth string
}

// Report statuses.
const (
	ReportOpen      = "open"
	ReportReviewed  = "reviewed"
	ReportDismissed = "dismissed"
)

func validReportStatus(s string) bool {
	return s == ReportOpen || s == ReportReviewed || s == ReportDismissed
}

// Report is one row of the admin_reports view: no report text.
type Report struct {
	ID               string
	Reason           string
	Status           string
	CreatedAt        int64
	ReportedAccount  string
	ReportedUsername string
	ReporterAccount  string
	ReporterUsername string
	// Reported30d counts reports against the reported account in 30 days.
	Reported30d  int64
	DetailsChars int64
	MessageCount int64
	// AttachmentCount counts forwarded attachments, kept or described.
	AttachmentCount int64
	// ReportedSuspendedAt is when the reported account was suspended (unix
	// ms), 0 if it isn't.
	ReportedSuspendedAt int64
	// ReportedBanPendingAt is when a ban of the reported account began (0 if
	// none); ReportedUnmarkedDevices counts its devices not yet marked.
	ReportedBanPendingAt    int64
	ReportedUnmarkedDevices int64
	// KnownMatch: a reported file matches the known-fingerprints list.
	KnownMatch bool
	// ReporterUpdate is the last update sent to the reporter (reviewing,
	// actioned, no_action; "" for none), at ReporterUpdateAt (unix ms).
	ReporterUpdate   string
	ReporterUpdateAt int64
}

// ReportedDeleted is whether the reported account no longer exists.
func (r *Report) ReportedDeleted() bool { return r.ReportedUsername == "" }

// ReportContent is the plaintext a reporter sent.
type ReportContent struct {
	Details     string
	Messages    []string
	Attachments []ReportAttachment
}

// ReportAttachment describes one forwarded attachment. HasFile is whether
// a copy was kept (never for child-safety reports).
type ReportAttachment struct {
	Index        int
	MessageIndex int
	ContentType  string
	Size         int64
	SHA256       string
	MD5          string
	PDQ          string
	PDQCrops     string // its centre crops' PDQ hashes, space-separated
	Filename     string
	HasFile      bool
}

// Image is whether the panel shows the kept copy inline.
func (a ReportAttachment) Image() bool { return inlineImageTypes[a.ContentType] }

// Audio is whether the panel plays the kept copy inline.
func (a ReportAttachment) Audio() bool { return inlineAudioTypes[a.ContentType] }

var (
	inlineImageTypes = map[string]bool{"image/jpeg": true, "image/png": true, "image/gif": true, "image/webp": true}
	inlineAudioTypes = map[string]bool{"audio/mp4": true, "audio/m4a": true, "audio/x-m4a": true, "audio/aac": true, "audio/mpeg": true}
)

// ForMessage lists the attachments that belong to message i.
func (c *ReportContent) ForMessage(i int) []ReportAttachment {
	var out []ReportAttachment
	for _, a := range c.Attachments {
		if a.MessageIndex == i {
			out = append(out, a)
		}
	}
	return out
}

// Unattached lists attachments that belong to no forwarded message.
func (c *ReportContent) Unattached() []ReportAttachment {
	var out []ReportAttachment
	for _, a := range c.Attachments {
		if a.MessageIndex < 0 || a.MessageIndex >= len(c.Messages) {
			out = append(out, a)
		}
	}
	return out
}

// Passkey is one admin passkey.
type Passkey struct {
	CredentialID []byte
	Email        string
	UserHandle   []byte
	Credential   webauthn.Credential
	Name         string
	CreatedAt    int64
	LastUsedAt   int64
}

// EnrollToken is an unspent enrolment link.
type EnrollToken struct {
	Email     string
	Name      string
	ExpiresAt int64
}

// Totals are the counts from the admin_totals view.
type Totals struct {
	Accounts       int64
	Devices        int64
	Queued         int64
	OldestQueuedMs int64
	Reports        int64
	OpenReports    int64
	OpenMail       int64
	OpenAppeals    int64
	DatabaseBytes  int64
}

var errNotFound = errors.New("not found")

// DB is the Postgres store, connected as the relayadmin role.
type DB struct{ pool *pgxpool.Pool }

// OpenDB connects to dsn.
func OpenDB(ctx context.Context, dsn string) (*DB, error) {
	cfg, err := pgxpool.ParseConfig(dsn)
	if err != nil {
		return nil, err
	}
	cfg.MaxConns = 4
	pool, err := pgxpool.NewWithConfig(ctx, cfg)
	if err != nil {
		return nil, err
	}
	if err := pool.Ping(ctx); err != nil {
		pool.Close()
		return nil, err
	}
	return &DB{pool: pool}, nil
}

func (d *DB) Close() { d.pool.Close() }

// auditLockKey serializes appends so each row chains onto the one before.
const auditLockKey = 0x52454c4159 // "RELAY"

func (d *DB) Audit(ctx context.Context, actor, action, target, detail string) error {
	return pgx.BeginFunc(ctx, d.pool, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, `SELECT pg_advisory_xact_lock($1)`, int64(auditLockKey)); err != nil {
			return err
		}
		prev := genesisHash
		err := tx.QueryRow(ctx, `SELECT hash FROM admin_audit ORDER BY id DESC LIMIT 1`).Scan(&prev)
		if err != nil && !errors.Is(err, pgx.ErrNoRows) {
			return err
		}
		at := time.Now().UnixMilli()
		_, err = tx.Exec(ctx,
			`INSERT INTO admin_audit (at, actor, action, target, detail, prev_hash, hash) VALUES ($1, $2, $3, $4, $5, $6, $7)`,
			at, actor, action, target, detail, prev, auditHash(prev, at, actor, action, target, detail))
		return err
	})
}

func (d *DB) queryAudit(ctx context.Context, sql string, args ...any) ([]AuditEntry, error) {
	rows, err := d.pool.Query(ctx, sql, args...)
	if err != nil {
		return nil, err
	}
	return pgx.CollectRows(rows, func(row pgx.CollectableRow) (AuditEntry, error) {
		var e AuditEntry
		err := row.Scan(&e.ID, &e.At, &e.Actor, &e.Action, &e.Target, &e.Detail, &e.PrevHash, &e.Hash)
		return e, err
	})
}

func (d *DB) AllAudit(ctx context.Context) ([]AuditEntry, error) {
	return d.queryAudit(ctx, `SELECT id, at, actor, action, target, detail, prev_hash, hash
		FROM admin_audit ORDER BY id`)
}

func (d *DB) ReportReferrals(ctx context.Context, reportID string) ([]AuditEntry, error) {
	return d.queryAudit(ctx, `SELECT id, at, actor, action, target, detail, prev_hash, hash
		FROM admin_audit WHERE target = $1 AND action IN ($2, $3) ORDER BY id`,
		reportID, ActionReportReferred, ActionDangerReported)
}

func scanPasskey(row pgx.Row) (*Passkey, error) {
	var p Passkey
	var cred []byte
	if err := row.Scan(&p.CredentialID, &p.Email, &p.UserHandle, &cred, &p.Name, &p.CreatedAt, &p.LastUsedAt); err != nil {
		if errors.Is(err, pgx.ErrNoRows) {
			return nil, errNotFound
		}
		return nil, err
	}
	if err := json.Unmarshal(cred, &p.Credential); err != nil {
		return nil, err
	}
	return &p, nil
}

const passkeyColumns = `credential_id, admin_email, user_handle, credential, name, created_at, last_used_at`

func (d *DB) Passkey(ctx context.Context, credentialID []byte) (*Passkey, error) {
	return scanPasskey(d.pool.QueryRow(ctx, `SELECT `+passkeyColumns+` FROM admin_passkeys WHERE credential_id = $1`, credentialID))
}

func (d *DB) Passkeys(ctx context.Context, email string) ([]Passkey, error) {
	rows, err := d.pool.Query(ctx, `SELECT `+passkeyColumns+` FROM admin_passkeys WHERE admin_email = $1 ORDER BY created_at`, email)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []Passkey
	for rows.Next() {
		p, err := scanPasskey(rows)
		if err != nil {
			return nil, err
		}
		out = append(out, *p)
	}
	return out, rows.Err()
}

func (d *DB) PasskeyUsed(ctx context.Context, credentialID []byte, cred webauthn.Credential) error {
	data, err := json.Marshal(cred)
	if err != nil {
		return err
	}
	_, err = d.pool.Exec(ctx, `UPDATE admin_passkeys SET credential = $2, last_used_at = $3 WHERE credential_id = $1`,
		credentialID, data, time.Now().UnixMilli())
	return err
}

func tokenHash(token []byte) []byte {
	h := sha256.Sum256(token)
	return h[:]
}

func (d *DB) CreateEnrollToken(ctx context.Context, token []byte, email, name string, expires time.Time) error {
	_, err := d.pool.Exec(ctx, `INSERT INTO admin_enroll_tokens (token_hash, admin_email, name, expires_at) VALUES ($1, $2, $3, $4)`,
		tokenHash(token), email, name, expires.UnixMilli())
	return err
}

func (d *DB) EnrollToken(ctx context.Context, token []byte) (*EnrollToken, error) {
	var t EnrollToken
	err := d.pool.QueryRow(ctx, `SELECT admin_email, name, expires_at FROM admin_enroll_tokens WHERE token_hash = $1`,
		tokenHash(token)).Scan(&t.Email, &t.Name, &t.ExpiresAt)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, errNotFound
	}
	if err != nil {
		return nil, err
	}
	return &t, nil
}

func (d *DB) Enroll(ctx context.Context, token []byte, p Passkey) error {
	data, err := json.Marshal(p.Credential)
	if err != nil {
		return err
	}
	return pgx.BeginFunc(ctx, d.pool, func(tx pgx.Tx) error {
		tag, err := tx.Exec(ctx, `DELETE FROM admin_enroll_tokens WHERE token_hash = $1 AND expires_at > $2`,
			tokenHash(token), time.Now().UnixMilli())
		if err != nil {
			return err
		}
		if tag.RowsAffected() != 1 {
			return errNotFound
		}
		_, err = tx.Exec(ctx, `INSERT INTO admin_passkeys (`+passkeyColumns+`) VALUES ($1, $2, $3, $4, $5, $6, 0)`,
			p.CredentialID, p.Email, p.UserHandle, data, p.Name, p.CreatedAt)
		return err
	})
}

func (d *DB) Totals(ctx context.Context) (Totals, error) {
	var t Totals
	err := d.pool.QueryRow(ctx, `SELECT accounts, devices, queued, oldest_queued_ms, reports, open_reports, open_appeals, database_bytes, open_mail FROM admin_totals`).
		Scan(&t.Accounts, &t.Devices, &t.Queued, &t.OldestQueuedMs, &t.Reports, &t.OpenReports, &t.OpenAppeals, &t.DatabaseBytes, &t.OpenMail)
	return t, err
}

func (d *DB) SignupsByDay(ctx context.Context) (map[int64]int64, error) {
	rows, err := d.pool.Query(ctx, `SELECT day, accounts FROM admin_signups_by_day`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := map[int64]int64{}
	for rows.Next() {
		var day, n int64
		if err := rows.Scan(&day, &n); err != nil {
			return nil, err
		}
		out[day] = n
	}
	return out, rows.Err()
}

const reportColumns = `id, reason, status, created_at, reported_account, reported_username,
	reporter_account, reporter_username, reported_30d, details_chars, message_count, reported_suspended_at,
	reported_ban_pending_at, reported_unmarked_devices, attachment_count, known_match, reporter_update, reporter_update_at`

func scanReport(row pgx.Row) (*Report, error) {
	var r Report
	err := row.Scan(&r.ID, &r.Reason, &r.Status, &r.CreatedAt, &r.ReportedAccount, &r.ReportedUsername,
		&r.ReporterAccount, &r.ReporterUsername, &r.Reported30d, &r.DetailsChars, &r.MessageCount, &r.ReportedSuspendedAt,
		&r.ReportedBanPendingAt, &r.ReportedUnmarkedDevices, &r.AttachmentCount, &r.KnownMatch, &r.ReporterUpdate, &r.ReporterUpdateAt)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, errNotFound
	}
	if err != nil {
		return nil, err
	}
	return &r, nil
}

func (d *DB) Reports(ctx context.Context, status string, limit int) ([]Report, error) {
	rows, err := d.pool.Query(ctx, `SELECT `+reportColumns+` FROM admin_reports
		WHERE $1 = '' OR status = $1 ORDER BY known_match DESC, created_at DESC, id LIMIT $2`, status, limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []Report
	for rows.Next() {
		r, err := scanReport(rows)
		if err != nil {
			return nil, err
		}
		out = append(out, *r)
	}
	return out, rows.Err()
}

func (d *DB) Report(ctx context.Context, id string) (*Report, error) {
	return scanReport(d.pool.QueryRow(ctx, `SELECT `+reportColumns+` FROM admin_reports WHERE id = $1`, id))
}

func (d *DB) ReportContent(ctx context.Context, id string) (*ReportContent, error) {
	var c ReportContent
	var messages string
	err := d.pool.QueryRow(ctx, `SELECT details, messages FROM admin_report_content WHERE id = $1`, id).Scan(&c.Details, &messages)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, errNotFound
	}
	if err != nil {
		return nil, err
	}
	if err := json.Unmarshal([]byte(messages), &c.Messages); err != nil {
		return nil, err
	}
	rows, err := d.pool.Query(ctx, `SELECT idx, message_index, content_type, size, sha256, md5, pdq, pdq_crops, filename, has_file
		FROM admin_report_attachments WHERE report_id = $1 ORDER BY idx`, id)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	for rows.Next() {
		var a ReportAttachment
		if err := rows.Scan(&a.Index, &a.MessageIndex, &a.ContentType, &a.Size, &a.SHA256, &a.MD5, &a.PDQ, &a.PDQCrops, &a.Filename, &a.HasFile); err != nil {
			return nil, err
		}
		c.Attachments = append(c.Attachments, a)
	}
	if err := rows.Err(); err != nil {
		return nil, err
	}
	return &c, nil
}

func (d *DB) ReportAttachmentData(ctx context.Context, reportID string, idx int) (string, []byte, error) {
	var contentType string
	var data []byte
	err := d.pool.QueryRow(ctx, `SELECT content_type, data FROM admin_report_attachment_data
		WHERE report_id = $1 AND idx = $2`, reportID, idx).Scan(&contentType, &data)
	if errors.Is(err, pgx.ErrNoRows) {
		return "", nil, errNotFound
	}
	return contentType, data, err
}

func (d *DB) SetReportStatus(ctx context.Context, id, status string) error {
	tag, err := d.pool.Exec(ctx, `UPDATE reports SET status = $2 WHERE id = $1`, id, status)
	if err != nil {
		return err
	}
	if tag.RowsAffected() != 1 {
		return errNotFound
	}
	return nil
}

func scanAppeal(row pgx.Row) (*Appeal, error) {
	var a Appeal
	err := row.Scan(&a.ID, &a.Status, &a.CreatedAt, &a.DecidedAt, &a.Message, &a.BanMonth)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, errNotFound
	}
	if err != nil {
		return nil, err
	}
	return &a, nil
}

const appealColumns = `id, status, created_at, decided_at, message, ban_month`

func (d *DB) Appeals(ctx context.Context, status string, limit int) ([]Appeal, error) {
	rows, err := d.pool.Query(ctx, `SELECT `+appealColumns+` FROM admin_appeals
		WHERE $1 = '' OR status = $1 ORDER BY created_at DESC, id LIMIT $2`, status, limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []Appeal
	for rows.Next() {
		a, err := scanAppeal(rows)
		if err != nil {
			return nil, err
		}
		out = append(out, *a)
	}
	return out, rows.Err()
}

func (d *DB) Appeal(ctx context.Context, id string) (*Appeal, error) {
	return scanAppeal(d.pool.QueryRow(ctx, `SELECT `+appealColumns+` FROM admin_appeals WHERE id = $1`, id))
}

func (d *DB) ReportDevices(ctx context.Context, accountID string) ([]ReportDevice, error) {
	rows, err := d.pool.Query(ctx, `SELECT device_id, created_at, device_check_at, marked, block_pending
		FROM admin_report_devices WHERE account_id = $1 ORDER BY device_id`, accountID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []ReportDevice
	for rows.Next() {
		var r ReportDevice
		if err := rows.Scan(&r.DeviceID, &r.AddedAt, &r.TokenAt, &r.Marked, &r.BlockPending); err != nil {
			return nil, err
		}
		out = append(out, r)
	}
	return out, rows.Err()
}
