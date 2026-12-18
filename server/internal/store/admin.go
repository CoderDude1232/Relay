package store

import "context"

// Tables and views for relayadmin (cmd/relayadmin, docs/ADMIN_PANEL.md).
// relayd itself never reads or writes them. relayadmin connects as its own
// Postgres role, granted only these (server/deploy/relayadmin.sql): the
// views run with relayd's rights and return counts, never account rows.
var adminMigrations = []string{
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
	`CREATE OR REPLACE VIEW admin_totals AS SELECT
    (SELECT count(*) FROM accounts)                       AS accounts,
    (SELECT count(*) FROM devices)                        AS devices,
    (SELECT count(*) FROM message_queue)                  AS queued,
    (SELECT coalesce(min(created_at), 0) FROM message_queue) AS oldest_queued_ms,
    (SELECT count(*) FROM reports)                        AS reports,
    pg_database_size(current_database())                  AS database_bytes`,
	// Account creation times are already rounded to the day.
	`CREATE OR REPLACE VIEW admin_signups_by_day AS
    SELECT created_at / 86400000 AS day, count(*) AS accounts
      FROM accounts
     WHERE created_at >= (extract(epoch FROM now()) * 1000)::bigint - 30::bigint * 86400000
     GROUP BY 1`,
}

func (s *Store) migrateAdmin(ctx context.Context) error {
	for _, stmt := range adminMigrations {
		if err := s.migrationExec(ctx, stmt); err != nil {
			return err
		}
	}
	return nil
}
