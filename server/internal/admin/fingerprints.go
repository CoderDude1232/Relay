package admin

// Known fingerprints (docs/ADMIN_PANEL.md, "Fingerprint matching"): a list
// of hashes of known child abuse and terrorist material, checked against the
// fingerprints the reporter's phone sends with each reported file. SHA-256
// and MD5 match the identical file; PDQ, a perceptual hash of a photo,
// matches within pdqMatchBits, so resized or recompressed copies are caught
// too. Matching runs in the database (the admin_report_matches view), so an
// entry added today also flags reports that came in before it. Relay never
// holds the files themselves: only these hashes.
//
// Adding, importing and removing entries needs the signed-in session and an
// audit entry, written first (no entry, no change), but no passkey tap: an
// entry changes nothing about any account, it only flags reports for a
// person to look at.

import (
	"context"
	"errors"
	"fmt"
	"math/bits"
	"net/http"
	"regexp"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/jackc/pgx/v5"
)

const (
	// pdqMatchBits mirrors the store's pdqMatchDistance (Meta's threshold).
	pdqMatchBits = 31
	// maxImportLines bounds one import; bigger lists go in several.
	maxImportLines  = 10000
	maxHashSource   = 100
	maxHashNote     = 500
	knownHashesPage = 500
)

// hashCategories are what an entry is known to be. "test" entries are for
// checking the matching itself (a harmless photo's fingerprint).
var hashCategories = map[string]string{
	"child_safety": "Child abuse material",
	"terrorism":    "Terrorist or violent extremist material",
	"test":         "Test (harmless)",
}

var hexValue = regexp.MustCompile(`^[0-9a-f]+$`)

// KnownHash is one entry on the list.
type KnownHash struct {
	ID        int64
	Kind      string // sha256, md5 or pdq
	Value     string // lowercase hex
	Crops     string // PDQ only: its centre crops' hashes, space-separated
	Category  string
	Source    string
	Note      string
	AddedBy   string
	AddedAt   int64
	RemovedAt int64
}

// CategoryLabel is the category as the panel shows it.
func (k KnownHash) CategoryLabel() string { return hashCategories[k.Category] }

// CropCount is how many centre-crop hashes the entry carries.
func (k KnownHash) CropCount() int { return len(strings.Fields(k.Crops)) }

// maxCrops matches the relay's limit on a reported photo's crop hashes.
const maxCrops = 8

// normalizeCrops checks a space-separated list of crop hashes.
func normalizeCrops(raw string) (string, bool) {
	fields := strings.Fields(strings.ToLower(raw))
	if len(fields) > maxCrops {
		return "", false
	}
	for _, f := range fields {
		if len(f) != 64 || !hexValue.MatchString(f) {
			return "", false
		}
	}
	return strings.Join(fields, " "), true
}

// HashMatch is a reported file that matches an entry.
type HashMatch struct {
	ReportID string
	Index    int // the attachment's index in the report
	KnownID  int64
	Kind     string
	Category string
	Source   string
	Note     string
	Distance int  // PDQ bits apart; 0 for exact matches
	Cropped  bool // PDQ: only a centre crop of one of them came this close
}

// CategoryLabel is the category as the panel shows it.
func (m HashMatch) CategoryLabel() string { return hashCategories[m.Category] }

// normalizeHash checks value as a hash of kind, after trimming and
// lower-casing, and drops separators people paste ("ab:cd", "ab cd").
func normalizeHash(kind, value string) (string, bool) {
	v := strings.ToLower(strings.TrimSpace(value))
	v = strings.NewReplacer(":", "", " ", "", "-", "").Replace(v)
	want := 64
	switch kind {
	case "md5":
		want = 32
	case "sha256", "pdq":
	default:
		return "", false
	}
	return v, len(v) == want && hexValue.MatchString(v)
}

// pdqDistance counts the bits two PDQ hashes differ by (-1 if malformed).
func pdqDistance(a, b string) int {
	if len(a) != 64 || len(b) != 64 {
		return -1
	}
	total := 0
	for i := 0; i < 64; i += 16 {
		x, err1 := strconv.ParseUint(a[i:i+16], 16, 64)
		y, err2 := strconv.ParseUint(b[i:i+16], 16, 64)
		if err1 != nil || err2 != nil {
			return -1
		}
		total += bits.OnesCount64(x ^ y)
	}
	return total
}

// parseImport reads one entry per line: a bare hash, or "kind,hash" /
// "kind:hash" / "kind hash". A bare 32-digit hash is MD5; a bare 64-digit
// one is defaultKind (SHA-256 and PDQ hashes look alike). Blank lines and
// lines starting with # are skipped. Returns the entries and the 1-based
// numbers of lines it couldn't read.
func parseImport(text, defaultKind string) (entries []KnownHash, bad []int) {
	seen := map[string]bool{}
	for n, line := range strings.Split(text, "\n") {
		line = strings.TrimSpace(line)
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		kind, value := "", line
		if i := strings.IndexAny(line, ",: \t"); i > 0 {
			if k := strings.ToLower(strings.TrimSpace(line[:i])); k == "sha256" || k == "md5" || k == "pdq" || k == "sha-256" {
				kind, value = strings.ReplaceAll(k, "-", ""), line[i+1:]
			}
		}
		if kind == "" {
			switch len(strings.TrimSpace(value)) {
			case 32:
				kind = "md5"
			default:
				kind = defaultKind
			}
		}
		v, ok := normalizeHash(kind, value)
		if !ok {
			bad = append(bad, n+1)
			continue
		}
		if seen[kind+v] {
			continue
		}
		seen[kind+v] = true
		entries = append(entries, KnownHash{Kind: kind, Value: v})
	}
	return entries, bad
}

// formText is a trimmed form value of at most max characters with no
// control characters.
func formText(v string, max int) (string, bool) {
	return referralText(v, max)
}

// MARK: - Database

func (d *DB) KnownHashes(ctx context.Context, query string, removed bool, limit int) ([]KnownHash, int64, error) {
	where := `removed_at = 0`
	if removed {
		where = `removed_at <> 0`
	}
	args := []any{limit}
	if query != "" {
		where += ` AND (value LIKE $2 OR note ILIKE $3 OR source ILIKE $3)`
		args = append(args, strings.ToLower(query)+"%", "%"+query+"%")
	}
	var total int64
	if err := d.pool.QueryRow(ctx, `SELECT count(*) FROM known_hashes WHERE removed_at = 0`).Scan(&total); err != nil {
		return nil, 0, err
	}
	rows, err := d.pool.Query(ctx, `SELECT id, kind, value, crops, category, source, note, added_by, added_at, removed_at
		FROM known_hashes WHERE `+where+` ORDER BY added_at DESC, id DESC LIMIT $1`, args...)
	if err != nil {
		return nil, 0, err
	}
	list, err := pgx.CollectRows(rows, func(r pgx.CollectableRow) (KnownHash, error) {
		var k KnownHash
		err := r.Scan(&k.ID, &k.Kind, &k.Value, &k.Crops, &k.Category, &k.Source, &k.Note, &k.AddedBy, &k.AddedAt, &k.RemovedAt)
		return k, err
	})
	return list, total, err
}

func (d *DB) AddKnownHashes(ctx context.Context, entries []KnownHash) (int, error) {
	tx, err := d.pool.Begin(ctx)
	if err != nil {
		return 0, err
	}
	defer tx.Rollback(ctx)
	added := 0
	now := time.Now().UnixMilli()
	for _, k := range entries {
		tag, err := tx.Exec(ctx, `INSERT INTO known_hashes (kind, value, crops, category, source, note, added_by, added_at)
			VALUES ($1, $2, $3, $4, $5, $6, $7, $8) ON CONFLICT (kind, value) WHERE removed_at = 0 DO NOTHING`,
			k.Kind, k.Value, k.Crops, k.Category, k.Source, k.Note, k.AddedBy, now)
		if err != nil {
			return 0, err
		}
		added += int(tag.RowsAffected())
	}
	return added, tx.Commit(ctx)
}

func (d *DB) KnownHash(ctx context.Context, id int64) (*KnownHash, error) {
	var k KnownHash
	err := d.pool.QueryRow(ctx, `SELECT id, kind, value, crops, category, source, note, added_by, added_at, removed_at
		FROM known_hashes WHERE id = $1`, id).Scan(&k.ID, &k.Kind, &k.Value, &k.Crops, &k.Category, &k.Source, &k.Note, &k.AddedBy, &k.AddedAt, &k.RemovedAt)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, errNotFound
	}
	return &k, err
}

func (d *DB) RemoveKnownHash(ctx context.Context, id int64) error {
	tag, err := d.pool.Exec(ctx, `UPDATE known_hashes SET removed_at = $1 WHERE id = $2 AND removed_at = 0`, time.Now().UnixMilli(), id)
	if err == nil && tag.RowsAffected() == 0 {
		return errNotFound
	}
	return err
}

func (d *DB) ReportMatches(ctx context.Context, reportID string) ([]HashMatch, error) {
	rows, err := d.pool.Query(ctx, `SELECT report_id, idx, known_id, kind, category, source, note, distance, cropped
		FROM admin_report_matches WHERE report_id = $1 ORDER BY idx, distance, known_id`, reportID)
	if err != nil {
		return nil, err
	}
	return pgx.CollectRows(rows, func(r pgx.CollectableRow) (HashMatch, error) {
		var m HashMatch
		err := r.Scan(&m.ReportID, &m.Index, &m.KnownID, &m.Kind, &m.Category, &m.Source, &m.Note, &m.Distance, &m.Cropped)
		return m, err
	})
}

// MARK: - Pages

type fingerprintsData struct {
	PageHeader
	List       []KnownHash
	Total      int64
	Query      string
	Removed    bool
	Categories map[string]string
	Limit      int
	DBErr      bool
	Error      string
	Notice     string
}

func (s *Server) handleFingerprints(w http.ResponseWriter, r *http.Request) {
	sess := s.requireSession(w, r)
	if sess == nil {
		return
	}
	s.renderFingerprints(w, r, sess, "", r.URL.Query().Get("done"))
}

func (s *Server) renderFingerprints(w http.ResponseWriter, r *http.Request, sess *session, errMsg, notice string) {
	ctx, cancel := context.WithTimeout(r.Context(), 5*time.Second)
	defer cancel()
	q := strings.TrimSpace(r.URL.Query().Get("q"))
	if utf8.RuneCountInString(q) > 100 {
		q = ""
	}
	d := fingerprintsData{PageHeader: s.header(r.Context(), sess, "fingerprints"), Query: q,
		Removed: r.URL.Query().Get("removed") == "1", Categories: hashCategories, Limit: knownHashesPage, Error: errMsg}
	switch notice {
	case "added":
		d.Notice = "Added. Reports with a matching file are flagged straight away, old ones included."
	case "exists":
		d.Notice = "That fingerprint is already on the list."
	case "removed":
		d.Notice = "Removed. Reports it flagged are no longer flagged by it."
	default:
		if n, err := strconv.Atoi(strings.TrimPrefix(notice, "imported-")); err == nil && strings.HasPrefix(notice, "imported-") {
			d.Notice = fmt.Sprintf("Imported %d new fingerprint%s.", n, plural(n))
		}
	}
	list, total, err := s.store.KnownHashes(ctx, q, d.Removed, knownHashesPage)
	if err != nil {
		d.DBErr = true
	}
	d.List, d.Total = list, total
	if errMsg != "" {
		w.WriteHeader(http.StatusBadRequest)
	}
	s.render(w, "fingerprints.html", d)
}

func plural(n int) string {
	if n == 1 {
		return ""
	}
	return "s"
}

// hashFields reads the category, source and note shared by add and import.
func hashFields(r *http.Request) (category, source, note string, ok bool) {
	category = r.PostForm.Get("category")
	source, okSource := formText(r.PostForm.Get("source"), maxHashSource)
	note, okNote := formText(r.PostForm.Get("note"), maxHashNote)
	_, known := hashCategories[category]
	return category, source, note, known && okSource && okNote
}

// handleFingerprintAdd adds one entry: POST /fingerprints/add. With report
// set it came from a report's file and goes back there.
func (s *Server) handleFingerprintAdd(w http.ResponseWriter, r *http.Request) {
	sess := s.requirePostSession(w, r)
	if sess == nil {
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 5*time.Second)
	defer cancel()
	kind := r.PostForm.Get("kind")
	raw := r.PostForm.Get("value")
	if from := r.PostForm.Get("value_" + kind); from != "" {
		raw = from // a report file's button: the hash of the kind pressed
	}
	value, okValue := normalizeHash(kind, raw)
	crops := ""
	if kind == "pdq" && r.PostForm.Get("value_pdq") != "" {
		// A reported photo's entry keeps its centre crops.
		var okCrops bool
		if crops, okCrops = normalizeCrops(r.PostForm.Get("value_pdq_crops")); !okCrops {
			okValue = false
		}
	}
	category, source, note, okFields := hashFields(r)
	report := r.PostForm.Get("report")
	if report != "" && !reportIDPattern.MatchString(report) {
		report = ""
	}
	if !okValue || !okFields {
		s.renderFingerprints(w, r, sess, "Check the fingerprint: SHA-256 and PDQ are 64 hex digits, MD5 is 32. Pick a category, and keep the source to 100 and the note to 500 characters.", "")
		return
	}
	if report != "" && source == "" {
		source = "report " + report
	}
	detail := fmt.Sprintf("%s %s · %s", kind, value, hashCategories[category])
	if n := len(strings.Fields(crops)); n > 0 {
		detail = fmt.Sprintf("%s %s (+%d crops) · %s", kind, value, n, hashCategories[category])
	}
	if source != "" {
		detail += " · " + source
	}
	if note != "" {
		detail += " · " + note
	}
	if s.audit(ctx, sess.email, ActionFingerprintAdded, report, detail) != nil {
		s.renderFingerprints(w, r, sess, "The audit log couldn't be written, so nothing was added.", "")
		return
	}
	added, err := s.store.AddKnownHashes(ctx, []KnownHash{{Kind: kind, Value: value, Crops: crops, Category: category, Source: source, Note: note, AddedBy: sess.email}})
	if err != nil {
		_ = s.audit(context.WithoutCancel(ctx), sess.email, ActionFingerprintFailed, report, "add: "+err.Error())
		s.renderFingerprints(w, r, sess, "Couldn't save it. The audit log records the attempt.", "")
		return
	}
	done := "added"
	if added == 0 {
		done = "exists"
	}
	if report != "" {
		http.Redirect(w, r, "/reports/"+report+"#matches", http.StatusSeeOther)
		return
	}
	http.Redirect(w, r, "/fingerprints?done="+done, http.StatusSeeOther)
}

// handleFingerprintImport adds many entries at once: POST /fingerprints/import.
func (s *Server) handleFingerprintImport(w http.ResponseWriter, r *http.Request) {
	sess := s.requirePostSession(w, r)
	if sess == nil {
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 60*time.Second)
	defer cancel()
	defaultKind := r.PostForm.Get("kind")
	if defaultKind != "sha256" && defaultKind != "pdq" {
		s.renderFingerprints(w, r, sess, "Say whether bare 64-digit lines are SHA-256 or PDQ.", "")
		return
	}
	category, source, note, okFields := hashFields(r)
	if !okFields {
		s.renderFingerprints(w, r, sess, "Pick a category, and keep the source to 100 and the note to 500 characters.", "")
		return
	}
	entries, bad := parseImport(r.PostForm.Get("lines"), defaultKind)
	switch {
	case len(bad) > 0:
		shown := bad
		if len(shown) > 10 {
			shown = shown[:10]
		}
		nums := make([]string, len(shown))
		for i, n := range shown {
			nums[i] = strconv.Itoa(n)
		}
		s.renderFingerprints(w, r, sess, fmt.Sprintf("Nothing was imported: %d line%s couldn't be read (line %s). Each line is a hash, or kind,hash.",
			len(bad), plural(len(bad)), strings.Join(nums, ", ")), "")
		return
	case len(entries) == 0:
		s.renderFingerprints(w, r, sess, "There's nothing to import.", "")
		return
	case len(entries) > maxImportLines:
		s.renderFingerprints(w, r, sess, fmt.Sprintf("Import at most %d at a time.", maxImportLines), "")
		return
	}
	counts := map[string]int{}
	for i := range entries {
		entries[i].Category, entries[i].Source, entries[i].Note, entries[i].AddedBy = category, source, note, sess.email
		counts[entries[i].Kind]++
	}
	detail := fmt.Sprintf("%d (sha256 %d, md5 %d, pdq %d) · %s", len(entries), counts["sha256"], counts["md5"], counts["pdq"], hashCategories[category])
	if source != "" {
		detail += " · " + source
	}
	if note != "" {
		detail += " · " + note
	}
	if s.audit(ctx, sess.email, ActionFingerprintsImported, "", detail) != nil {
		s.renderFingerprints(w, r, sess, "The audit log couldn't be written, so nothing was imported.", "")
		return
	}
	added, err := s.store.AddKnownHashes(ctx, entries)
	if err != nil {
		_ = s.audit(context.WithoutCancel(ctx), sess.email, ActionFingerprintFailed, "", "import: "+err.Error())
		s.renderFingerprints(w, r, sess, "Couldn't save them. The audit log records the attempt.", "")
		return
	}
	http.Redirect(w, r, "/fingerprints?done=imported-"+strconv.Itoa(added), http.StatusSeeOther)
}

// handleFingerprintRemove takes an entry off the list: POST /fingerprints/{id}/remove.
func (s *Server) handleFingerprintRemove(w http.ResponseWriter, r *http.Request) {
	sess := s.requirePostSession(w, r)
	if sess == nil {
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 5*time.Second)
	defer cancel()
	id, err := strconv.ParseInt(r.PathValue("id"), 10, 64)
	if err != nil || id <= 0 {
		http.NotFound(w, r)
		return
	}
	k, err := s.store.KnownHash(ctx, id)
	if errors.Is(err, errNotFound) || (err == nil && k.RemovedAt != 0) {
		http.NotFound(w, r)
		return
	}
	if err != nil {
		http.Error(w, "Couldn't read the list.", http.StatusInternalServerError)
		return
	}
	why, ok := formText(r.PostForm.Get("reason"), maxHashNote)
	if !ok || why == "" {
		s.renderFingerprints(w, r, sess, "Say why it's being removed. It goes in the audit log.", "")
		return
	}
	detail := fmt.Sprintf("#%d %s %s · %s · %s", k.ID, k.Kind, k.Value, hashCategories[k.Category], why)
	if s.audit(ctx, sess.email, ActionFingerprintRemoved, "", detail) != nil {
		s.renderFingerprints(w, r, sess, "The audit log couldn't be written, so nothing was removed.", "")
		return
	}
	if err := s.store.RemoveKnownHash(ctx, id); err != nil {
		_ = s.audit(context.WithoutCancel(ctx), sess.email, ActionFingerprintFailed, "", fmt.Sprintf("remove #%d: %v", id, err))
		s.renderFingerprints(w, r, sess, "Couldn't remove it. The audit log records the attempt.", "")
		return
	}
	http.Redirect(w, r, "/fingerprints?done=removed", http.StatusSeeOther)
}
