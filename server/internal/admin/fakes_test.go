package admin

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"net/http"
	"strings"
	"sync"
	"time"

	"github.com/go-webauthn/webauthn/webauthn"
	"github.com/relayapp/relay-server/internal/api"
)

type memFile struct {
	contentType string
	data        []byte
}

type memStore struct {
	mu        sync.Mutex
	audit     []AuditEntry
	passkeys  []Passkey
	tokens    map[string]EnrollToken
	failAudit bool
	reports   []Report
	appeals   []Appeal
	devices   map[string][]ReportDevice
	content   map[string]ReportContent
	// files are kept attachment copies, keyed "reportID/idx".
	files map[string]memFile
	// contentReads counts ReportContent calls.
	contentReads int
	known        []KnownHash
	mail         []Mail
}

func newMemStore() *memStore {
	return &memStore{tokens: map[string]EnrollToken{}, content: map[string]ReportContent{}, files: map[string]memFile{}}
}

func (m *memStore) Audit(_ context.Context, actor, action, target, detail string) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.failAudit {
		return errors.New("audit unavailable")
	}
	prev := genesisHash
	if n := len(m.audit); n > 0 {
		prev = m.audit[n-1].Hash
	}
	at := time.Now().UnixMilli()
	m.audit = append(m.audit, AuditEntry{
		ID: int64(len(m.audit) + 1), At: at, Actor: actor, Action: action, Target: target, Detail: detail,
		PrevHash: prev, Hash: auditHash(prev, at, actor, action, target, detail),
	})
	return nil
}

func (m *memStore) actions() []string {
	m.mu.Lock()
	defer m.mu.Unlock()
	var out []string
	for _, e := range m.audit {
		out = append(out, e.Action)
	}
	return out
}

func (m *memStore) ReportReferrals(_ context.Context, reportID string) ([]AuditEntry, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	var out []AuditEntry
	for _, e := range m.audit {
		if e.Target == reportID && (e.Action == ActionReportReferred || e.Action == ActionDangerReported) {
			out = append(out, e)
		}
	}
	return out, nil
}

func (m *memStore) AllAudit(context.Context) ([]AuditEntry, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	return append([]AuditEntry(nil), m.audit...), nil
}

func (m *memStore) Passkey(_ context.Context, id []byte) (*Passkey, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	for _, p := range m.passkeys {
		if bytes.Equal(p.CredentialID, id) {
			c := p
			return &c, nil
		}
	}
	return nil, errNotFound
}

func (m *memStore) Passkeys(_ context.Context, email string) ([]Passkey, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	var out []Passkey
	for _, p := range m.passkeys {
		if p.Email == email {
			out = append(out, p)
		}
	}
	return out, nil
}

func (m *memStore) PasskeyUsed(_ context.Context, id []byte, cred webauthn.Credential) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	for i := range m.passkeys {
		if bytes.Equal(m.passkeys[i].CredentialID, id) {
			m.passkeys[i].Credential = cred
			m.passkeys[i].LastUsedAt = time.Now().UnixMilli()
		}
	}
	return nil
}

func (m *memStore) CreateEnrollToken(_ context.Context, token []byte, email, name string, expires time.Time) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.tokens[string(tokenHash(token))] = EnrollToken{Email: email, Name: name, ExpiresAt: expires.UnixMilli()}
	return nil
}

func (m *memStore) EnrollToken(_ context.Context, token []byte) (*EnrollToken, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	t, ok := m.tokens[string(tokenHash(token))]
	if !ok {
		return nil, errNotFound
	}
	return &t, nil
}

func (m *memStore) Enroll(_ context.Context, token []byte, p Passkey) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	k := string(tokenHash(token))
	t, ok := m.tokens[k]
	if !ok || t.ExpiresAt <= time.Now().UnixMilli() {
		return errNotFound
	}
	delete(m.tokens, k)
	m.passkeys = append(m.passkeys, p)
	return nil
}

func (m *memStore) Totals(context.Context) (Totals, error) {
	return Totals{Accounts: 12, Devices: 20, Queued: 3, OldestQueuedMs: time.Now().Add(-2 * time.Hour).UnixMilli(),
		Reports: 1, OpenReports: 1, OpenAppeals: 2, DatabaseBytes: 50 << 20, OpenMail: m.openMail()}, nil
}

func (m *memStore) openMail() int64 {
	m.mu.Lock()
	defer m.mu.Unlock()
	var n int64
	for _, x := range m.mail {
		if x.Direction == "in" && x.Status == "open" {
			n++
		}
	}
	return n
}

func (m *memStore) MailList(_ context.Context, box, status string, limit int) ([]Mail, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	var out []Mail
	for i := len(m.mail) - 1; i >= 0; i-- {
		x := m.mail[i]
		if x.Direction == "in" && x.Status == status && (box == "" || x.Mailbox == box) && len(out) < limit {
			out = append(out, x)
		}
	}
	return out, nil
}

func (m *memStore) MailCounts(_ context.Context, status string) (map[string]int64, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	counts := map[string]int64{}
	for _, x := range m.mail {
		if x.Direction == "in" && x.Status == status {
			counts[x.Mailbox]++
		}
	}
	return counts, nil
}

func (m *memStore) Mail(_ context.Context, id int64) (*Mail, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	for _, x := range m.mail {
		if x.ID == id {
			return &x, nil
		}
	}
	return nil, errNotFound
}

func (m *memStore) MailThread(_ context.Context, peer string, limit int) ([]Mail, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	var out []Mail
	for _, x := range m.mail {
		if x.Peer == peer && len(out) < limit {
			out = append(out, x)
		}
	}
	return out, nil
}

func (m *memStore) SetMailStatus(_ context.Context, id int64, status string) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	for i := range m.mail {
		if m.mail[i].ID == id && m.mail[i].Direction == "in" {
			m.mail[i].Status = status
			return nil
		}
	}
	return errNotFound
}

// fakeMail stands in for relayd's mail routes.
type fakeMail struct {
	mu      sync.Mutex
	replies []string // "id:body:by"
	syncs   int
	fail    bool
	// auditLen is the audit log's length when a reply arrived.
	store    *memStore
	auditLen int
}

func (f *fakeMail) SyncMail(context.Context) (int, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.fail {
		return 0, errors.New("resend down")
	}
	f.syncs++
	return 2, nil
}

func (f *fakeMail) ReplyMail(_ context.Context, id int64, body, by string) (string, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.fail {
		return "", errors.New("resend down")
	}
	if f.store != nil {
		f.store.mu.Lock()
		f.auditLen = len(f.store.audit)
		f.store.mu.Unlock()
	}
	f.replies = append(f.replies, fmt.Sprintf("%d:%s:%s", id, body, by))
	return "them@example.com", nil
}

func (f *fakeMail) MailFile(_ context.Context, id int64, file string) (*api.MailFile, error) {
	if f.fail {
		return nil, errors.New("resend down")
	}
	return &api.MailFile{URL: "https://files.example.com/" + file, Filename: "a.pdf", ContentType: "application/pdf"}, nil
}

func (m *memStore) SignupsByDay(context.Context) (map[int64]int64, error) {
	today := time.Now().UTC().Unix() / 86400
	return map[int64]int64{today: 2, today - 3: 5}, nil
}

type fakeStatus struct{ down bool }

func (f fakeStatus) Status(context.Context) (*api.AdminStatus, error) {
	if f.down {
		return nil, errors.New("down")
	}
	agent := &api.TURNAgentStatus{MonthUsedGB: 120, MonthLimitGB: 2000}
	return &api.AdminStatus{
		Version: "abc123", StartedAt: time.Now().Add(-3 * time.Hour).Unix(), Now: time.Now().Unix(),
		Connections: 4, AttachmentUsed: 1 << 30, AttachmentCap: 8 << 30,
		PhoneConfigured: true, PhoneSentToday: 3, PhoneDailyCap: 30,
		EmailConfigured: true, EmailSentToday: 7, EmailDailyCap: 90,
		TURNConfigured: true, TURNFailover: true, TURNHealthy: true, TURNAgent: agent,
	}, nil
}

// headerIdentity takes the email from a test header; empty means no Access.
type headerIdentity struct{}

func (headerIdentity) Email(r *http.Request) (string, error) {
	if e := r.Header.Get("X-Test-Email"); e != "" {
		return e, nil
	}
	return "", errNoAccess
}

func (m *memStore) Reports(_ context.Context, status string, limit int) ([]Report, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	var out []Report
	for i := len(m.reports) - 1; i >= 0 && len(out) < limit; i-- {
		if status == "" || m.reports[i].Status == status {
			r := m.reports[i]
			r.KnownMatch = len(m.matchesLocked(r.ID)) > 0
			out = append(out, r)
		}
	}
	return out, nil
}

func (m *memStore) Report(_ context.Context, id string) (*Report, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	for _, r := range m.reports {
		if r.ID == id {
			r.KnownMatch = len(m.matchesLocked(r.ID)) > 0
			return &r, nil
		}
	}
	return nil, errNotFound
}

func (m *memStore) ReportContent(_ context.Context, id string) (*ReportContent, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.contentReads++
	c, ok := m.content[id]
	if !ok {
		return nil, errNotFound
	}
	return &c, nil
}

func (m *memStore) ReportAttachmentData(_ context.Context, id string, idx int) (string, []byte, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	f, ok := m.files[fmt.Sprintf("%s/%d", id, idx)]
	if !ok {
		return "", nil, errNotFound
	}
	return f.contentType, f.data, nil
}

func (m *memStore) SetReportStatus(_ context.Context, id, status string) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	for i := range m.reports {
		if m.reports[i].ID == id {
			m.reports[i].Status = status
			return nil
		}
	}
	return errNotFound
}

// fakeAccounts records account actions and mirrors them into the reports,
// as relayd's database would.
type fakeAccounts struct {
	store *memStore
	calls []string
	// rules are the rules sent with suspend, ban and block_devices.
	rules []string
	fail  bool
}

func (f *fakeAccounts) AccountAction(_ context.Context, id, action, rule string) (string, error) {
	if f.fail {
		return "", errors.New("relayd down")
	}
	f.rules = append(f.rules, rule)
	f.calls = append(f.calls, action+" "+id)
	m := f.store
	m.mu.Lock()
	defer m.mu.Unlock()
	for i := range m.reports {
		if m.reports[i].ReportedAccount != id {
			continue
		}
		switch action {
		case "suspend":
			m.reports[i].ReportedSuspendedAt = time.Now().UnixMilli()
		case "unsuspend":
			m.reports[i].ReportedSuspendedAt = 0
		case "delete":
			m.reports[i].ReportedUsername = ""
		case "ban":
			m.reports[i].ReportedSuspendedAt = time.Now().UnixMilli()
			m.reports[i].ReportedBanPendingAt = time.Now().UnixMilli()
			m.reports[i].ReportedUnmarkedDevices = 1
		}
	}
	if action == "ban" {
		return "1 device not marked yet; deleted once it is", nil
	}
	return "", nil
}

func (m *memStore) Appeals(_ context.Context, status string, limit int) ([]Appeal, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	var out []Appeal
	for i := len(m.appeals) - 1; i >= 0 && len(out) < limit; i-- {
		if status == "" || m.appeals[i].Status == status {
			out = append(out, m.appeals[i])
		}
	}
	return out, nil
}

func (m *memStore) Appeal(_ context.Context, id string) (*Appeal, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	for _, a := range m.appeals {
		if a.ID == id {
			return &a, nil
		}
	}
	return nil, errNotFound
}

func (f *fakeAccounts) AppealAction(_ context.Context, id, action string) (string, error) {
	if f.fail {
		return "", errors.New("relayd down")
	}
	f.calls = append(f.calls, action+" "+id)
	m := f.store
	m.mu.Lock()
	defer m.mu.Unlock()
	for i := range m.appeals {
		if m.appeals[i].ID == id {
			if action == "approve" {
				m.appeals[i].Status = AppealApproved
			} else {
				m.appeals[i].Status = AppealDeclined
			}
		}
	}
	return "approved; the phone is unblocked", nil
}

func (m *memStore) ReportDevices(_ context.Context, accountID string) ([]ReportDevice, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	return append([]ReportDevice(nil), m.devices[accountID]...), nil
}

func (f *fakeAccounts) BlockDevices(_ context.Context, accountID string, devices []uint32, rule string) (string, error) {
	if f.fail {
		return "", errors.New("relayd down")
	}
	f.rules = append(f.rules, rule)
	f.calls = append(f.calls, fmt.Sprintf("block_devices %s %v", accountID, devices))
	m := f.store
	m.mu.Lock()
	defer m.mu.Unlock()
	for i, d := range m.devices[accountID] {
		for _, id := range devices {
			if d.DeviceID == id {
				m.devices[accountID][i].Marked = true
			}
		}
	}
	return fmt.Sprintf("%d marked with Apple", len(devices)), nil
}

func (f *fakeAccounts) UnblockDevices(_ context.Context, accountID string, devices []uint32) (string, error) {
	if f.fail {
		return "", errors.New("relayd down")
	}
	f.calls = append(f.calls, fmt.Sprintf("unblock_devices %s %v", accountID, devices))
	m := f.store
	m.mu.Lock()
	defer m.mu.Unlock()
	for i, d := range m.devices[accountID] {
		for _, id := range devices {
			if d.DeviceID == id {
				m.devices[accountID][i].Marked = false
				m.devices[accountID][i].BlockPending = false
			}
		}
	}
	return fmt.Sprintf("%d unblocked", len(devices)), nil
}

// matchesLocked is admin_report_matches over the fake's reports.
func (m *memStore) matchesLocked(reportID string) []HashMatch {
	var out []HashMatch
	for _, a := range m.content[reportID].Attachments {
		for _, k := range m.known {
			if k.RemovedAt != 0 {
				continue
			}
			d, ok := 0, false
			switch k.Kind {
			case "sha256":
				ok = a.SHA256 == k.Value
			case "md5":
				ok = a.MD5 == k.Value
			case "pdq":
				d = -1
				for _, x := range append([]string{k.Value}, strings.Fields(k.Crops)...) {
					for _, y := range append([]string{a.PDQ}, strings.Fields(a.PDQCrops)...) {
						if e := pdqDistance(x, y); e >= 0 && (d < 0 || e < d) {
							d = e
						}
					}
				}
				ok = d >= 0 && d <= pdqMatchBits
			}
			if ok {
				full := pdqDistance(a.PDQ, k.Value)
				out = append(out, HashMatch{ReportID: reportID, Index: a.Index, KnownID: k.ID, Kind: k.Kind,
					Category: k.Category, Source: k.Source, Note: k.Note, Distance: d,
					Cropped: k.Kind == "pdq" && full > pdqMatchBits})
			}
		}
	}
	return out
}

func (m *memStore) ReportMatches(_ context.Context, reportID string) ([]HashMatch, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.matchesLocked(reportID), nil
}

func (m *memStore) KnownHashes(_ context.Context, query string, removed bool, limit int) ([]KnownHash, int64, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	var out []KnownHash
	var total int64
	for i := len(m.known) - 1; i >= 0; i-- {
		k := m.known[i]
		if k.RemovedAt == 0 {
			total++
		}
		if (k.RemovedAt != 0) == removed && len(out) < limit && (query == "" || strings.HasPrefix(k.Value, query) || strings.Contains(k.Note, query)) {
			out = append(out, k)
		}
	}
	return out, total, nil
}

func (m *memStore) KnownHash(_ context.Context, id int64) (*KnownHash, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	for _, k := range m.known {
		if k.ID == id {
			return &k, nil
		}
	}
	return nil, errNotFound
}

func (m *memStore) AddKnownHashes(_ context.Context, entries []KnownHash) (int, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	added := 0
next:
	for _, e := range entries {
		for _, k := range m.known {
			if k.RemovedAt == 0 && k.Kind == e.Kind && k.Value == e.Value {
				continue next
			}
		}
		e.ID, e.AddedAt = int64(len(m.known)+1), time.Now().UnixMilli()
		m.known = append(m.known, e)
		added++
	}
	return added, nil
}

func (m *memStore) RemoveKnownHash(_ context.Context, id int64) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	for i := range m.known {
		if m.known[i].ID == id && m.known[i].RemovedAt == 0 {
			m.known[i].RemovedAt = time.Now().UnixMilli()
			return nil
		}
	}
	return errNotFound
}

// fakeReporter stands in for relayd's report updates, recording them on the
// fake store's report like relayd does.
type fakeReporter struct {
	mu    sync.Mutex
	sent  []string // "reportID:status"
	fail  bool
	store *memStore
}

func (f *fakeReporter) UpdateReporter(_ context.Context, reportID, status string) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.fail {
		return errors.New("relayd down")
	}
	f.sent = append(f.sent, reportID+":"+status)
	f.store.mu.Lock()
	defer f.store.mu.Unlock()
	for i := range f.store.reports {
		if f.store.reports[i].ID == reportID {
			f.store.reports[i].ReporterUpdate, f.store.reports[i].ReporterUpdateAt = status, 1
		}
	}
	return nil
}
