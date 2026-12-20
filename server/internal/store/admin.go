package store

import "context"

// pdqMatchDistance is the most bits two PDQ hashes may differ by and still
// match: the threshold Meta recommends (31 of 256).
const pdqMatchDistance = "31"

// Tables and views for relayadmin (cmd/relayadmin, docs/ADMIN_PANEL.md).
// relayd itself never reads or writes them. relayadmin connects as its own
// Postgres role, granted only these (server/deploy/relayadmin.sql). The
// views run with relayd's rights: admin_totals and admin_signups_by_day
// return counts; admin_reports and admin_report_content return abuse reports
// and, for each, the usernames of the two accounts involved. No other
// account data is reachable.
var adminMigrations = []string{
	// A report's place in the queue (stage 2). First, so admin_totals can
	// count open reports. relayadmin may change status only (column grant).
	`ALTER TABLE reports ADD COLUMN IF NOT EXISTS status TEXT NOT NULL DEFAULT 'open'`,
	`DO $$ BEGIN
    IF NOT EXISTS (SELECT FROM pg_constraint WHERE conname = 'reports_status_check') THEN
        ALTER TABLE reports ADD CONSTRAINT reports_status_check CHECK (status IN ('open', 'reviewed', 'dismissed'));
    END IF;
END $$`,
	`CREATE INDEX IF NOT EXISTS idx_reports_status ON reports (status, created_at)`,
	// Every sign-in, failure and action. Each row's hash covers the row and
	// the previous hash, so an edited or removed row breaks the chain.
	// relayadmin may only INSERT and SELECT.
	`CREATE TABLE IF NOT EXISTS admin_audit (
    id        BIGSERIAL PRIMARY KEY,
    at        BIGINT NOT NULL,
    actor     TEXT   NOT NULL,
    action    TEXT   NOT NULL,
    target    TEXT   NOT NULL DEFAULT '',
    detail    TEXT   NOT NULL DEFAULT '',
    prev_hash BYTEA  NOT NULL,
    hash      BYTEA  NOT NULL UNIQUE
)`,
	// Admin passkeys (WebAuthn, RP id admin.relaymsg.app), separate from
	// users' passkeys. admin_email is the Cloudflare Access identity the
	// passkey belongs to; both must match to sign in.
	`CREATE TABLE IF NOT EXISTS admin_passkeys (
    credential_id BYTEA  PRIMARY KEY,
    admin_email   TEXT   NOT NULL,
    user_handle   BYTEA  NOT NULL,
    credential    JSONB  NOT NULL,
    name          TEXT   NOT NULL,
    created_at    BIGINT NOT NULL,
    last_used_at  BIGINT NOT NULL DEFAULT 0
)`,
	// One-time enrolment links made by "relayadmin enroll" over SSH.
	`CREATE TABLE IF NOT EXISTS admin_enroll_tokens (
    token_hash  BYTEA  PRIMARY KEY,
    admin_email TEXT   NOT NULL,
    name        TEXT   NOT NULL,
    expires_at  BIGINT NOT NULL
)`,
	// Mail to the domain's addresses (support@, safety@, …), pulled from
	// Resend by relayd (internal/inbox) for the panel's Mail tab, and the
	// replies sent from it. The one admin table relayd writes. relayadmin
	// may read it and change status only.
	`CREATE TABLE IF NOT EXISTS mail_messages (
    id          BIGSERIAL PRIMARY KEY,
    resend_id   TEXT   NOT NULL DEFAULT '',
    direction   TEXT   NOT NULL CHECK (direction IN ('in', 'out')),
    mailbox     TEXT   NOT NULL,
    address     TEXT   NOT NULL,
    peer        TEXT   NOT NULL,
    from_header TEXT   NOT NULL DEFAULT '',
    to_header   TEXT   NOT NULL DEFAULT '',
    cc_header   TEXT   NOT NULL DEFAULT '',
    reply_to    TEXT   NOT NULL DEFAULT '',
    subject     TEXT   NOT NULL DEFAULT '',
    body        TEXT   NOT NULL DEFAULT '',
    message_id  TEXT   NOT NULL DEFAULT '',
    refs        TEXT   NOT NULL DEFAULT '',
    auth        TEXT   NOT NULL DEFAULT '',
    attachments TEXT   NOT NULL DEFAULT '[]',
    reply_of    BIGINT NOT NULL DEFAULT 0,
    sent_by     TEXT   NOT NULL DEFAULT '',
    status      TEXT   NOT NULL DEFAULT 'open' CHECK (status IN ('open', 'done', 'spam')),
    replied_at  BIGINT NOT NULL DEFAULT 0,
    at          BIGINT NOT NULL
)`,
	`CREATE UNIQUE INDEX IF NOT EXISTS idx_mail_resend ON mail_messages (resend_id) WHERE resend_id <> ''`,
	`CREATE INDEX IF NOT EXISTS idx_mail_box ON mail_messages (mailbox, status, at)`,
	`CREATE INDEX IF NOT EXISTS idx_mail_peer ON mail_messages (peer, at)`,
	`CREATE OR REPLACE VIEW admin_totals AS SELECT
    (SELECT count(*) FROM accounts)                       AS accounts,
    (SELECT count(*) FROM devices)                        AS devices,
    (SELECT count(*) FROM message_queue)                  AS queued,
    (SELECT coalesce(min(created_at), 0) FROM message_queue) AS oldest_queued_ms,
    (SELECT count(*) FROM reports)                        AS reports,
    pg_database_size(current_database())                  AS database_bytes,
    (SELECT count(*) FROM reports WHERE status = 'open')  AS open_reports,
    (SELECT count(*) FROM device_appeals WHERE status = 'open') AS open_appeals,
    (SELECT count(*) FROM mail_messages WHERE direction = 'in' AND status = 'open') AS open_mail`,
	// Account creation times are already rounded to the day.
	`CREATE OR REPLACE VIEW admin_signups_by_day AS
    SELECT created_at / 86400000 AS day, count(*) AS accounts
      FROM accounts
     WHERE created_at >= (extract(epoch FROM now()) * 1000)::bigint - 30::bigint * 86400000
     GROUP BY 1`,
	// Fingerprints of known child abuse or terrorist material (and test
	// entries), matched against reported files' fingerprints: SHA-256 and
	// MD5 exactly, PDQ (a perceptual hash of a photo) within
	// pdqMatchDistance bits. A removed entry keeps its row (removed_at) so
	// the list's history stays readable. relayadmin may insert and set
	// removed_at only; every change is also in the audit log.
	`ALTER TABLE report_attachments ADD COLUMN IF NOT EXISTS md5 TEXT NOT NULL DEFAULT ''`,
	`ALTER TABLE report_attachments ADD COLUMN IF NOT EXISTS pdq TEXT NOT NULL DEFAULT ''`,
	`CREATE TABLE IF NOT EXISTS known_hashes (
    id         BIGSERIAL PRIMARY KEY,
    kind       TEXT   NOT NULL CHECK (kind IN ('sha256', 'md5', 'pdq')),
    value      TEXT   NOT NULL CHECK (value ~ '^[0-9a-f]+$' AND char_length(value) = CASE kind WHEN 'md5' THEN 32 ELSE 64 END),
    category   TEXT   NOT NULL CHECK (category IN ('child_safety', 'terrorism', 'test')),
    source     TEXT   NOT NULL DEFAULT '',
    note       TEXT   NOT NULL DEFAULT '',
    added_by   TEXT   NOT NULL,
    added_at   BIGINT NOT NULL,
    removed_at BIGINT NOT NULL DEFAULT 0
)`,
	`CREATE UNIQUE INDEX IF NOT EXISTS idx_known_hashes_active ON known_hashes (kind, value) WHERE removed_at = 0`,
	// Centre crops: PDQ hashes of a photo's middle 95%, 90%, … 70% (each
	// side), space-separated. The reporter's phone sends them with each
	// photo, and an entry added from a reported photo keeps them, so a copy
	// cropped evenly around the edges still lands close to one of them,
	// whichever of the two was cropped.
	`ALTER TABLE report_attachments ADD COLUMN IF NOT EXISTS pdq_crops TEXT NOT NULL DEFAULT ''`,
	`ALTER TABLE known_hashes ADD COLUMN IF NOT EXISTS crops TEXT NOT NULL DEFAULT ''`,
	`DO $$ BEGIN
    ALTER TABLE known_hashes ADD CONSTRAINT known_hashes_crops_check
        CHECK (crops ~ '^([0-9a-f]{64}( [0-9a-f]{64}){0,7})?$' AND (crops = '' OR kind = 'pdq'));
EXCEPTION WHEN duplicate_object THEN NULL; END $$`,
	// Which reported files match an entry on the list, and how closely: for
	// PDQ the closest of the entry's hashes (the photo and its crops) to the
	// file's; cropped when only a crop brought them within range.
	`CREATE OR REPLACE VIEW admin_report_matches AS
    SELECT x.report_id, x.idx, k.id AS known_id, k.kind, k.category, k.source, k.note,
           coalesce(p.best, 0) AS distance,
           coalesce(p.full > ` + pdqMatchDistance + `, false) AS cropped
      FROM report_attachments x
      JOIN known_hashes k ON k.removed_at = 0
      LEFT JOIN LATERAL (
           SELECT min(bit_count(('x' || a)::bit(256) # ('x' || b)::bit(256)))::int AS best,
                  bit_count(('x' || k.value)::bit(256) # ('x' || x.pdq)::bit(256))::int AS full
             FROM unnest(array_prepend(k.value, string_to_array(nullif(k.crops, ''), ' '))) a,
                  unnest(array_prepend(x.pdq, string_to_array(nullif(x.pdq_crops, ''), ' '))) b
            WHERE k.kind = 'pdq' AND char_length(x.pdq) = 64) p ON true
     WHERE (k.kind = 'sha256' AND x.sha256 = k.value)
        OR (k.kind = 'md5' AND x.md5 = k.value)
        OR (k.kind = 'pdq' AND p.best <= ` + pdqMatchDistance + `)`,
	// The report queue: no report text or messages, only sizes. Usernames are the
	// accounts' current ones ('' once an account is deleted); the reported
	// account's suspension and ban times are 0 when it isn't suspended or
	// being banned; unmarked devices are those a ban hasn't marked yet.
	`CREATE OR REPLACE VIEW admin_reports AS
    SELECT r.id, r.reason, r.status, r.created_at,
           r.reported_account, coalesce(a.username, '') AS reported_username,
           r.reporter_account, coalesce(b.username, '') AS reporter_username,
           (SELECT count(*) FROM reports x
             WHERE x.reported_account = r.reported_account
               AND x.created_at >= (extract(epoch FROM now()) * 1000)::bigint - 30::bigint * 86400000) AS reported_30d,
           char_length(r.details) AS details_chars,
           jsonb_array_length(r.messages::jsonb) AS message_count,
           coalesce(a.suspended_at, 0) AS reported_suspended_at,
           coalesce(a.ban_pending_at, 0) AS reported_ban_pending_at,
           (SELECT count(*) FROM devices d
             WHERE d.account_id = r.reported_account AND NOT d.device_check_marked) AS reported_unmarked_devices,
           (SELECT count(*) FROM report_attachments x WHERE x.report_id = r.id) AS attachment_count,
           EXISTS (SELECT 1 FROM admin_report_matches m WHERE m.report_id = r.id) AS known_match,
           r.reporter_update, r.reporter_update_at
      FROM reports r
      LEFT JOIN accounts a ON a.id = r.reported_account
      LEFT JOIN accounts b ON b.id = r.reporter_account`,
	// The devices of reported accounts, for blocking one (no tokens).
	`CREATE OR REPLACE VIEW admin_report_devices AS
    SELECT d.account_id, d.device_id, d.created_at, d.device_check_at,
           d.device_check_marked AS marked, d.device_ban_pending AS block_pending
      FROM devices d
     WHERE d.account_id IN (SELECT reported_account FROM reports)`,
	// Banned iPhones asking for review (stage 3b): no token or secret.
	`CREATE OR REPLACE VIEW admin_appeals AS
    SELECT id, status, created_at, decided_at, message, ban_month FROM device_appeals`,
	// What the reporter wrote and chose to forward. The panel reads it only
	// after an audit-logged click.
	`CREATE OR REPLACE VIEW admin_report_content AS
    SELECT id, details, messages FROM reports`,
	// Forwarded attachments: what each is, and whether a copy was kept.
	`CREATE OR REPLACE VIEW admin_report_attachments AS
    SELECT report_id, idx, message_index, content_type, size, sha256, filename, data IS NOT NULL AS has_file, md5, pdq, pdq_crops
      FROM report_attachments`,
	// The copies themselves, read one at a time after Show content.
	`CREATE OR REPLACE VIEW admin_report_attachment_data AS
    SELECT report_id, idx, content_type, data FROM report_attachments WHERE data IS NOT NULL`,
}

func (s *Store) migrateAdmin(ctx context.Context) error {
	for _, stmt := range adminMigrations {
		if err := s.migrationExec(ctx, stmt); err != nil {
			return err
		}
	}
	return nil
}
