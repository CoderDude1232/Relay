package store

// Bans (docs/ADMIN_PANEL.md, stage 3b). A ban suspends the account, records
// its identifiers so they can't make a new account, and marks each of its
// iPhones with Apple DeviceCheck. The account is deleted once every device
// is marked, or when an admin says so.

import (
	"context"
	"errors"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"
)

// ErrIdentityBanned: an email, phone number or sign-in identity belongs to a
// banned account. Any write that sets one on an account can return it (a
// trigger enforces it), so the API maps it centrally.
var ErrIdentityBanned = errors.New("store: identifier belongs to a banned account")

const bannedSQLState = "RLBAN"

// IsIdentityBanned reports whether err is ErrIdentityBanned or the trigger's
// error underneath any wrapping.
func IsIdentityBanned(err error) bool {
	if errors.Is(err, ErrIdentityBanned) {
		return true
	}
	var pgErr *pgconn.PgError
	return errors.As(err, &pgErr) && pgErr.Code == bannedSQLState
}

var banMigrations = []string{
	// Which rule a suspended or banned account, or a blocked device, broke
	// (a report reason, e.g. "spam"), so the app can say why. '' = not said.
	`ALTER TABLE accounts ADD COLUMN IF NOT EXISTS restriction_rule TEXT NOT NULL DEFAULT ''`,
	`ALTER TABLE devices ADD COLUMN IF NOT EXISTS block_rule TEXT NOT NULL DEFAULT ''`,
	// Each identifier is kept only as SHA-256(kind || 0 || value); the values
	// are already keyed hashes (email, phone) or opaque ids.
	`CREATE TABLE IF NOT EXISTS banned_identifiers (
    kind      TEXT   NOT NULL,
    hash      BYTEA  NOT NULL,
    banned_at BIGINT NOT NULL,
    PRIMARY KEY (kind, hash)
)`,
	`ALTER TABLE accounts ADD COLUMN IF NOT EXISTS ban_pending_at BIGINT NOT NULL DEFAULT 0`,
	// The newest DeviceCheck token a device sent, and whether its bit0 is set.
	`ALTER TABLE devices ADD COLUMN IF NOT EXISTS device_check_token TEXT`,
	`ALTER TABLE devices ADD COLUMN IF NOT EXISTS device_check_at BIGINT NOT NULL DEFAULT 0`,
	`ALTER TABLE devices ADD COLUMN IF NOT EXISTS device_check_marked BOOLEAN NOT NULL DEFAULT FALSE`,
	// An admin blocked this device without banning its account; it's
	// marked with Apple on its next request that carries a token.
	`ALTER TABLE devices ADD COLUMN IF NOT EXISTS device_ban_pending BOOLEAN NOT NULL DEFAULT FALSE`,
	`CREATE OR REPLACE FUNCTION relay_banned_hash(kind TEXT, value BYTEA) RETURNS BYTEA
    LANGUAGE sql IMMUTABLE AS $$ SELECT sha256(convert_to(kind, 'UTF8') || '\x00'::bytea || value) $$`,
	`CREATE OR REPLACE FUNCTION relay_refuse_banned_identifiers() RETURNS trigger
    LANGUAGE plpgsql AS $$
BEGIN
    IF (NEW.email_token IS NOT NULL AND (TG_OP = 'INSERT' OR NEW.email_token IS DISTINCT FROM OLD.email_token)
          AND EXISTS (SELECT 1 FROM banned_identifiers WHERE kind = 'email' AND hash = relay_banned_hash('email', NEW.email_token)))
    OR (NEW.phone_token IS NOT NULL AND (TG_OP = 'INSERT' OR NEW.phone_token IS DISTINCT FROM OLD.phone_token)
          AND EXISTS (SELECT 1 FROM banned_identifiers WHERE kind = 'phone' AND hash = relay_banned_hash('phone', NEW.phone_token)))
    OR (NEW.identity_link IS NOT NULL AND NEW.identity_link <> '' AND (TG_OP = 'INSERT' OR NEW.identity_link IS DISTINCT FROM OLD.identity_link)
          AND EXISTS (SELECT 1 FROM banned_identifiers WHERE kind = 'link' AND hash = relay_banned_hash('link', convert_to(NEW.identity_link, 'UTF8'))))
    OR (NEW.supabase_user_id IS NOT NULL AND NEW.supabase_user_id <> '' AND (TG_OP = 'INSERT' OR NEW.supabase_user_id IS DISTINCT FROM OLD.supabase_user_id)
          AND EXISTS (SELECT 1 FROM banned_identifiers WHERE kind = 'supabase' AND hash = relay_banned_hash('supabase', convert_to(NEW.supabase_user_id, 'UTF8'))))
    THEN
        RAISE EXCEPTION 'identifier belongs to a banned account' USING ERRCODE = '` + bannedSQLState + `';
    END IF;
    RETURN NEW;
END $$`,
	// A banned iPhone's owner asking for it back (a phone sold on). The
	// secret, kept in the app's Keychain, lets that phone check and redeem
	// the appeal later with a fresh token, since tokens don't last. The
	// stored token is cleared once decided.
	`CREATE TABLE IF NOT EXISTS device_appeals (
    id          TEXT   PRIMARY KEY,
    secret_hash BYTEA  NOT NULL,
    token       TEXT,
    message     TEXT   NOT NULL DEFAULT '',
    ban_month   TEXT   NOT NULL DEFAULT '',
    status      TEXT   NOT NULL DEFAULT 'open' CHECK (status IN ('open', 'approved', 'declined', 'redeemed')),
    created_at  BIGINT NOT NULL,
    decided_at  BIGINT NOT NULL DEFAULT 0
)`,
	`CREATE INDEX IF NOT EXISTS idx_device_appeals_status ON device_appeals (status, created_at)`,
	`DROP TRIGGER IF EXISTS accounts_refuse_banned ON accounts`,
	`CREATE TRIGGER accounts_refuse_banned
    BEFORE INSERT OR UPDATE OF email_token, phone_token, identity_link, supabase_user_id ON accounts
    FOR EACH ROW EXECUTE FUNCTION relay_refuse_banned_identifiers()`,
}

func (s *Store) migrateBans(ctx context.Context) error {
	for _, stmt := range banMigrations {
		if err := s.migrationExec(ctx, stmt); err != nil {
			return err
		}
	}
	return nil
}

// BanDevice is one device of an account being banned.
type BanDevice struct {
	DeviceID uint32
	Token    string // newest DeviceCheck token, "" if it never sent one
	TokenAt  int64
	Marked   bool
}

// BeginBan suspends the account (if it isn't already), marks the ban
// pending, and records its identifiers as banned. Returns its devices.
func (s *Store) BeginBan(accountID string) ([]BanDevice, error) {
	ctx := context.Background()
	tx, err := s.db.Begin(ctx)
	if err != nil {
		return nil, err
	}
	defer tx.Rollback(ctx)
	now := time.Now().UnixMilli()
	tag, err := tx.Exec(ctx, `UPDATE accounts SET ban_pending_at = $1,
		suspended_at = CASE WHEN suspended_at = 0 THEN $1 ELSE suspended_at END WHERE id = $2`, now, accountID)
	if err != nil {
		return nil, err
	}
	if tag.RowsAffected() == 0 {
		return nil, ErrNotFound
	}
	for _, q := range []string{
		`INSERT INTO banned_identifiers SELECT 'email', relay_banned_hash('email', email_token), $2 FROM accounts WHERE id = $1 AND email_token IS NOT NULL ON CONFLICT DO NOTHING`,
		`INSERT INTO banned_identifiers SELECT 'phone', relay_banned_hash('phone', phone_token), $2 FROM accounts WHERE id = $1 AND phone_token IS NOT NULL ON CONFLICT DO NOTHING`,
		`INSERT INTO banned_identifiers SELECT 'link', relay_banned_hash('link', convert_to(identity_link, 'UTF8')), $2 FROM accounts WHERE id = $1 AND identity_link <> '' ON CONFLICT DO NOTHING`,
		`INSERT INTO banned_identifiers SELECT 'supabase', relay_banned_hash('supabase', convert_to(supabase_user_id, 'UTF8')), $2 FROM accounts WHERE id = $1 AND supabase_user_id <> '' ON CONFLICT DO NOTHING`,
	} {
		if _, err := tx.Exec(ctx, q, accountID, now); err != nil {
			return nil, err
		}
	}
	rows, err := tx.Query(ctx, `SELECT device_id, COALESCE(device_check_token, ''), device_check_at, device_check_marked
		FROM devices WHERE account_id = $1 ORDER BY device_id`, accountID)
	if err != nil {
		return nil, err
	}
	devices, err := pgx.CollectRows(rows, func(r pgx.CollectableRow) (BanDevice, error) {
		var d BanDevice
		err := r.Scan(&d.DeviceID, &d.Token, &d.TokenAt, &d.Marked)
		return d, err
	})
	if err != nil {
		return nil, err
	}
	return devices, tx.Commit(ctx)
}

// SetDeviceCheckToken stores the newest DeviceCheck token a device sent.
func (s *Store) SetDeviceCheckToken(accountID string, deviceID uint32, token string) error {
	_, err := s.db.Exec(context.Background(), `UPDATE devices SET device_check_token = $1, device_check_at = $2
		WHERE account_id = $3 AND device_id = $4`, token, time.Now().UnixMilli(), accountID, deviceID)
	return err
}

// BeginDeviceBlock blocks some of an account's devices without touching the
// account: each is refused from now on and marked with Apple when it can be.
// Returns those devices; ErrNotFound if none of them exist.
func (s *Store) BeginDeviceBlock(accountID string, deviceIDs []uint32) ([]BanDevice, error) {
	ctx := context.Background()
	ids := make([]int64, len(deviceIDs))
	for i, d := range deviceIDs {
		ids[i] = int64(d)
	}
	rows, err := s.db.Query(ctx, `UPDATE devices SET device_ban_pending = NOT device_check_marked
		WHERE account_id = $1 AND device_id = ANY($2)
		RETURNING device_id, COALESCE(device_check_token, ''), device_check_at, device_check_marked`, accountID, ids)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []BanDevice
	for rows.Next() {
		var d BanDevice
		if err := rows.Scan(&d.DeviceID, &d.Token, &d.TokenAt, &d.Marked); err != nil {
			return nil, err
		}
		out = append(out, d)
	}
	if err := rows.Err(); err != nil {
		return nil, err
	}
	if len(out) == 0 {
		return nil, ErrNotFound
	}
	return out, nil
}

// MarkDeviceBanned records that a device's bit0 is set and returns how many
// of the account's devices still aren't marked.
func (s *Store) MarkDeviceBanned(accountID string, deviceID uint32) (remaining int, err error) {
	ctx := context.Background()
	if _, err := s.db.Exec(ctx, `UPDATE devices SET device_check_marked = TRUE, device_ban_pending = FALSE WHERE account_id = $1 AND device_id = $2`,
		accountID, deviceID); err != nil {
		return 0, err
	}
	err = s.db.QueryRow(ctx, `SELECT count(*) FROM devices WHERE account_id = $1 AND NOT device_check_marked`,
		accountID).Scan(&remaining)
	return remaining, err
}

// BlockedDevices returns those of the given devices that are blocked.
func (s *Store) BlockedDevices(accountID string, deviceIDs []uint32) ([]BanDevice, error) {
	ids := make([]int64, len(deviceIDs))
	for i, d := range deviceIDs {
		ids[i] = int64(d)
	}
	rows, err := s.db.Query(context.Background(), `SELECT device_id, COALESCE(device_check_token, ''), device_check_at, device_check_marked
		FROM devices WHERE account_id = $1 AND device_id = ANY($2) AND (device_check_marked OR device_ban_pending)
		ORDER BY device_id`, accountID, ids)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []BanDevice
	for rows.Next() {
		var d BanDevice
		if err := rows.Scan(&d.DeviceID, &d.Token, &d.TokenAt, &d.Marked); err != nil {
			return nil, err
		}
		out = append(out, d)
	}
	return out, rows.Err()
}

// UnblockDevice lets a blocked device back in (its DeviceCheck bit was
// cleared by an approved review).
func (s *Store) UnblockDevice(accountID string, deviceID uint32) error {
	_, err := s.db.Exec(context.Background(), `UPDATE devices SET device_check_marked = FALSE, device_ban_pending = FALSE,
		block_rule = '' WHERE account_id = $1 AND device_id = $2`, accountID, deviceID)
	return err
}

// SetRestrictionRule records which rule a suspended or banned account broke.
func (s *Store) SetRestrictionRule(accountID, rule string) error {
	_, err := s.db.Exec(context.Background(), `UPDATE accounts SET restriction_rule = $1 WHERE id = $2`, rule, accountID)
	return err
}

// SetDeviceBlockRule records which rule got some of an account's devices blocked.
func (s *Store) SetDeviceBlockRule(accountID string, deviceIDs []uint32, rule string) error {
	ids := make([]int64, len(deviceIDs))
	for i, d := range deviceIDs {
		ids[i] = int64(d)
	}
	_, err := s.db.Exec(context.Background(), `UPDATE devices SET block_rule = $1
		WHERE account_id = $2 AND device_id = ANY($3)`, rule, accountID, ids)
	return err
}

// IdentifierBanned reports whether an identifier of kind ("email", "phone",
// "link", "supabase") is banned, for answering before any work is done.
func (s *Store) IdentifierBanned(kind string, value []byte) (bool, error) {
	if len(value) == 0 {
		return false, nil
	}
	var banned bool
	err := s.db.QueryRow(context.Background(), `SELECT EXISTS (SELECT 1 FROM banned_identifiers WHERE kind = $1 AND hash = relay_banned_hash($1, $2))`,
		kind, value).Scan(&banned)
	return banned, err
}

// Appeal statuses.
const (
	AppealOpen     = "open"
	AppealApproved = "approved"
	AppealDeclined = "declined"
	AppealRedeemed = "redeemed"
)

// DeviceAppeal is a banned iPhone's request for review.
type DeviceAppeal struct {
	ID         string
	SecretHash []byte
	Token      string // "" once decided
	Message    string
	BanMonth   string // when Apple says bit0 was set, YYYY-MM
	Status     string
	CreatedAt  int64
	DecidedAt  int64
}

// CreateAppeal records an appeal. secretHash is SHA-256 of the secret the
// app keeps.
func (s *Store) CreateAppeal(id string, secretHash []byte, token, message, banMonth string) error {
	_, err := s.db.Exec(context.Background(), `INSERT INTO device_appeals (id, secret_hash, token, message, ban_month, created_at)
		VALUES ($1, $2, $3, $4, $5, $6)`, id, secretHash, token, message, banMonth, time.Now().UnixMilli())
	return err
}

// Appeal reads one appeal. ErrNotFound if there's none.
func (s *Store) Appeal(id string) (*DeviceAppeal, error) {
	var a DeviceAppeal
	err := s.db.QueryRow(context.Background(), `SELECT id, secret_hash, COALESCE(token, ''), message, ban_month, status, created_at, decided_at
		FROM device_appeals WHERE id = $1`, id).Scan(&a.ID, &a.SecretHash, &a.Token, &a.Message, &a.BanMonth, &a.Status, &a.CreatedAt, &a.DecidedAt)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, ErrNotFound
	}
	return &a, err
}

// DecideAppeal moves an appeal from `from` to `to` and forgets its token.
// ErrNotFound if it isn't in `from` any more.
func (s *Store) DecideAppeal(id, from, to string) error {
	tag, err := s.db.Exec(context.Background(), `UPDATE device_appeals SET status = $1, token = NULL,
		decided_at = CASE WHEN decided_at = 0 THEN $2 ELSE decided_at END WHERE id = $3 AND status = $4`,
		to, time.Now().UnixMilli(), id, from)
	if err != nil {
		return err
	}
	if tag.RowsAffected() == 0 {
		return ErrNotFound
	}
	return nil
}

// OpenAppeals counts appeals waiting for a decision.
func (s *Store) OpenAppeals() (int, error) {
	var n int
	err := s.db.QueryRow(context.Background(), `SELECT count(*) FROM device_appeals WHERE status = 'open'`).Scan(&n)
	return n, err
}
