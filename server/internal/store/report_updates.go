package store

import (
	"context"
	"errors"
	"strings"
	"time"

	"github.com/jackc/pgx/v5"
)

// Report update statuses (relaypb.ReportUpdate.status), set in the panel and
// shown to the reporter in their Relay chat.
const (
	ReportUpdateReviewing = "reviewing"
	ReportUpdateActioned  = "actioned"
	ReportUpdateNoAction  = "no_action"
)

// ReportUpdateStatuses are the statuses the panel may send.
var ReportUpdateStatuses = map[string]bool{
	ReportUpdateReviewing: true,
	ReportUpdateActioned:  true,
	ReportUpdateNoAction:  true,
}

// ErrAnonymousReport: the report has no reporter account to tell.
var ErrAnonymousReport = errors.New("anonymous report")

// ReportRef is how a report is named to its reporter: the first 8 hex digits
// of its id, upper case.
func ReportRef(reportID string) string {
	if len(reportID) < 8 {
		return strings.ToUpper(reportID)
	}
	return strings.ToUpper(reportID[:8])
}

// AddReportUpdate queues a status update for every device of the report's
// reporter (delivered like account notices) and records it on the report.
// Returns the reporter's account id. ErrNotFound for an unknown report,
// ErrAnonymousReport when it was filed anonymously.
func (s *Store) AddReportUpdate(reportID, status string) (string, error) {
	ctx := context.Background()
	tx, err := s.db.Begin(ctx)
	if err != nil {
		return "", err
	}
	defer tx.Rollback(ctx)
	var reporter, reported string
	err = tx.QueryRow(ctx,
		`SELECT r.reporter_account, coalesce(a.username, '')
		   FROM reports r LEFT JOIN accounts a ON a.id = r.reported_account
		  WHERE r.id = $1 FOR UPDATE OF r`, reportID).Scan(&reporter, &reported)
	if errors.Is(err, pgx.ErrNoRows) {
		return "", ErrNotFound
	} else if err != nil {
		return "", err
	}
	if reporter == "" {
		return "", ErrAnonymousReport
	}
	now := time.Now().UnixMilli()
	if _, err := tx.Exec(ctx,
		`INSERT INTO account_notices (account_id, device_id, kind, created_at, report_ref, detail)
		 SELECT account_id, device_id, $2, $3, $4, $5 FROM devices WHERE account_id = $1`,
		reporter, status, now, ReportRef(reportID), reported); err != nil {
		return "", err
	}
	if _, err := tx.Exec(ctx,
		`UPDATE reports SET reporter_update = $2, reporter_update_at = $3 WHERE id = $1`,
		reportID, status, now); err != nil {
		return "", err
	}
	return reporter, tx.Commit(ctx)
}
