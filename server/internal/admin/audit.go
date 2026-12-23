package admin

import (
	"bytes"
	"crypto/sha256"
	"encoding/binary"
)

// AuditEntry is one row of admin_audit.
type AuditEntry struct {
	ID       int64
	At       int64 // unix ms
	Actor    string
	Action   string
	Target   string
	Detail   string
	PrevHash []byte
	Hash     []byte
}

// Audit actions.
const (
	ActionSignIn       = "signin"
	ActionSignInFailed = "signin_failed"
	ActionSignInLocked = "signin_locked"
	ActionSignOut      = "signout"
	ActionEnrollLink   = "enroll_link_created"
	ActionEnrolled     = "passkey_enrolled"
	ActionEnrollFailed = "enroll_failed"
	ActionPanelStarted = "panel_started"
	ActionReportViewed = "report_viewed"
	ActionReportStatus = "report_status"
	// An update sent to the reporter's Relay chat (reporter_updates.go); a
	// failure afterwards adds a reporter_update_failed.
	ActionReporterUpdated      = "reporter_updated"
	ActionReporterUpdateFailed = "reporter_update_failed"
	// A chat link to a reporter or reported account shown (contact.go).
	ActionContactOpened = "conversation_opened"
	// A report referred to an agency, or a danger to life reported to
	// police (referrals.go). These entries are the lasting record.
	ActionReportReferred = "report_referred"
	ActionDangerReported = "danger_to_life_reported"
	// The known-fingerprints list (fingerprints.go): written before the
	// change; a failure afterwards adds a fingerprint_change_failed.
	ActionFingerprintAdded     = "fingerprint_added"
	ActionFingerprintsImported = "fingerprints_imported"
	ActionFingerprintRemoved   = "fingerprint_removed"
	ActionFingerprintFailed    = "fingerprint_change_failed"
	ActionMailReplied          = "mail_replied"
	ActionMailStatus           = "mail_status"
	ActionMailFileOpened       = "mail_file_opened"
	ActionMailFailed           = "mail_reply_failed"
	// Account actions (stage 3): written after the passkey tap and before
	// relayd is asked; a failure afterwards adds an account_action_failed.
	ActionAccountSuspended   = "account_suspended"
	ActionAccountUnsuspended = "account_unsuspended"
	ActionAccountDeleted     = "account_deleted"
	ActionAccountBanned      = "account_banned"
	ActionAccountBanResult   = "account_ban_result"
	ActionAccountFailed      = "account_action_failed"
	ActionDevicesBlocked     = "devices_blocked"
	ActionDevicesUnblocked   = "devices_unblocked"
	ActionAppealApproved     = "appeal_approved"
	ActionAppealDeclined     = "appeal_declined"
	ActionAppealResult       = "appeal_result"
	ActionAppealFailed       = "appeal_action_failed"
	auditHashSize            = sha256.Size
)

// genesisHash is the prev_hash of the first row.
var genesisHash = make([]byte, auditHashSize)

// auditHash covers the previous hash and every field of the row, each
// length-prefixed so no two different rows hash alike.
func auditHash(prev []byte, at int64, actor, action, target, detail string) []byte {
	h := sha256.New()
	h.Write([]byte("relay-admin-audit-v1"))
	h.Write(prev)
	var n [8]byte
	binary.BigEndian.PutUint64(n[:], uint64(at))
	h.Write(n[:])
	for _, f := range []string{actor, action, target, detail} {
		binary.BigEndian.PutUint64(n[:], uint64(len(f)))
		h.Write(n[:])
		h.Write([]byte(f))
	}
	return h.Sum(nil)
}

// VerifyChain checks entries (oldest first). It returns the id of the first
// row that doesn't fit the chain, or 0 if all do.
func VerifyChain(entries []AuditEntry) int64 {
	prev := genesisHash
	for _, e := range entries {
		if !bytes.Equal(e.PrevHash, prev) ||
			!bytes.Equal(e.Hash, auditHash(prev, e.At, e.Actor, e.Action, e.Target, e.Detail)) {
			return e.ID
		}
		prev = e.Hash
	}
	return 0
}
