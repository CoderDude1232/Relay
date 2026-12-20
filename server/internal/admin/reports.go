package admin

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"regexp"
	"strconv"
	"time"
)

// Stage 2 (docs/ADMIN_PANEL.md): the abuse-report queue. Read-only apart
// from a report's status. A report's text and forwarded messages are shown
// only after a click that is audit-logged first.

const reportListLimit = 200

var reportIDPattern = regexp.MustCompile(`^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$`)

type PageHeader struct {
	Email   string
	Passkey string
	CSRF    string
	Page    string
	// For the nav badges; 0 when they can't be read.
	OpenReports int64
	OpenAppeals int64
	OpenMail    int64
}

func (s *Server) header(ctx context.Context, sess *session, page string) PageHeader {
	h := PageHeader{Email: sess.email, Passkey: sess.passkey, CSRF: sess.csrf, Page: page}
	ctx, cancel := context.WithTimeout(ctx, 2*time.Second)
	defer cancel()
	if t, err := s.store.Totals(ctx); err == nil {
		h.OpenReports, h.OpenAppeals, h.OpenMail = t.OpenReports, t.OpenAppeals, t.OpenMail
	}
	return h
}

// requireSession returns the signed-in session, or sends the browser to the
// sign-in page and returns nil.
func (s *Server) requireSession(w http.ResponseWriter, r *http.Request) *session {
	sess := s.currentSession(r, true)
	if sess == nil {
		s.clearCookie(w, "relayadmin")
		http.Redirect(w, r, "/login", http.StatusSeeOther)
	}
	return sess
}

// requirePostSession is requireSession plus the form's CSRF token.
func (s *Server) requirePostSession(w http.ResponseWriter, r *http.Request) *session {
	sess := s.currentSession(r, true)
	if sess == nil {
		http.Redirect(w, r, "/login", http.StatusSeeOther)
		return nil
	}
	if err := r.ParseForm(); err != nil || !csrfMatches(sess.csrf, r.PostForm.Get("csrf")) {
		http.Error(w, "Forbidden", http.StatusForbidden)
		return nil
	}
	return sess
}

type reportsData struct {
	PageHeader
	Filter  string
	Reports []Report
	Limit   int
	DBErr   bool
}

func (s *Server) handleReports(w http.ResponseWriter, r *http.Request) {
	sess := s.requireSession(w, r)
	if sess == nil {
		return
	}
	filter := r.URL.Query().Get("status")
	if filter == "" {
		filter = ReportOpen
	}
	status := filter
	if filter == "all" {
		status = ""
	} else if !validReportStatus(filter) {
		http.Redirect(w, r, "/reports", http.StatusSeeOther)
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 5*time.Second)
	defer cancel()
	d := reportsData{PageHeader: s.header(r.Context(), sess, "reports"), Filter: filter, Limit: reportListLimit}
	list, err := s.store.Reports(ctx, status, reportListLimit)
	if err != nil {
		d.DBErr = true
	}
	d.Reports = list
	s.render(w, "reports.html", d)
}

type reportData struct {
	PageHeader
	Report  *Report
	Content *ReportContent
	Devices []ReportDevice
	Error   string

	// The authorities section (referrals.go).
	Agencies       []Agency
	DangerAgencies []Agency
	Urgent         bool
	Summary        string
	Referrals      []AuditEntry
	ReferralsErr   bool

	// Files matching the known-fingerprints list (fingerprints.go).
	Matches    []HashMatch
	MatchesErr bool
	Categories map[string]string
}

// MatchesFor is the matches of one attachment, for its row.
func (d reportData) MatchesFor(idx int) []HashMatch {
	var out []HashMatch
	for _, m := range d.Matches {
		if m.Index == idx {
			out = append(out, m)
		}
	}
	return out
}

// loadReport reads the report named in the path, answering 404 itself.
func (s *Server) loadReport(w http.ResponseWriter, r *http.Request, ctx context.Context) *Report {
	id := r.PathValue("id")
	if !reportIDPattern.MatchString(id) {
		http.NotFound(w, r)
		return nil
	}
	rep, err := s.store.Report(ctx, id)
	if errors.Is(err, errNotFound) {
		http.NotFound(w, r)
		return nil
	}
	if err != nil {
		http.Error(w, "Couldn't read the report.", http.StatusInternalServerError)
		return nil
	}
	return rep
}

func (s *Server) handleReport(w http.ResponseWriter, r *http.Request) {
	sess := s.requireSession(w, r)
	if sess == nil {
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 5*time.Second)
	defer cancel()
	rep := s.loadReport(w, r, ctx)
	if rep == nil {
		return
	}
	d := reportData{PageHeader: s.header(r.Context(), sess, "reports"), Report: rep}
	d.Devices = s.reportDevices(ctx, rep)
	s.fillAuthorities(ctx, &d)
	s.render(w, "report.html", d)
}

// reportDevices lists the reported account's devices, nil if it's gone or
// they can't be read.
func (s *Server) reportDevices(ctx context.Context, rep *Report) []ReportDevice {
	if rep.ReportedDeleted() {
		return nil
	}
	devices, _ := s.store.ReportDevices(ctx, rep.ReportedAccount)
	return devices
}

// handleReportContent shows what the reporter wrote and forwarded. The view
// is logged before the content is read; no log, no content.
func (s *Server) handleReportContent(w http.ResponseWriter, r *http.Request) {
	sess := s.requirePostSession(w, r)
	if sess == nil {
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 5*time.Second)
	defer cancel()
	rep := s.loadReport(w, r, ctx)
	if rep == nil {
		return
	}
	d := reportData{PageHeader: s.header(r.Context(), sess, "reports"), Report: rep, Devices: s.reportDevices(ctx, rep)}
	if s.audit(ctx, sess.email, ActionReportViewed, rep.ID, "against "+accountLabel(rep.ReportedUsername, rep.ReportedAccount)) != nil {
		d.Error = "The audit log couldn't be written, so the report's content isn't shown."
		s.fillAuthorities(ctx, &d)
		s.render(w, "report.html", d)
		return
	}
	content, err := s.store.ReportContent(ctx, rep.ID)
	if err != nil {
		d.Error = "Couldn't read the report's content."
	} else {
		d.Content = content
		s.sessions.markViewed(sess, rep.ID)
	}
	s.fillAuthorities(ctx, &d)
	s.render(w, "report.html", d)
}

// handleReportAttachment serves the kept copy of a forwarded attachment, only
// to a session that opened the report's content (which was logged). Images
// and audio show inline; anything else downloads as a plain file.
func (s *Server) handleReportAttachment(w http.ResponseWriter, r *http.Request) {
	sess := s.requireSession(w, r)
	if sess == nil {
		return
	}
	id := r.PathValue("id")
	idx, err := strconv.Atoi(r.PathValue("idx"))
	if !reportIDPattern.MatchString(id) || err != nil || idx < 0 || idx > 99 || !s.sessions.hasViewed(sess, id) {
		http.NotFound(w, r)
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 10*time.Second)
	defer cancel()
	contentType, data, err := s.store.ReportAttachmentData(ctx, id, idx)
	if errors.Is(err, errNotFound) {
		http.NotFound(w, r)
		return
	}
	if err != nil {
		http.Error(w, "Couldn't read the attachment.", http.StatusInternalServerError)
		return
	}
	h := w.Header()
	a := ReportAttachment{ContentType: contentType}
	if a.Image() || a.Audio() {
		h.Set("Content-Type", contentType)
	} else {
		h.Set("Content-Type", "application/octet-stream")
		h.Set("Content-Disposition", fmt.Sprintf(`attachment; filename="report-%s-%d"`, id[:8], idx))
	}
	h.Set("Cache-Control", "no-store")
	h.Set("Content-Security-Policy", "default-src 'none'; sandbox")
	w.Write(data)
}

func (s *Server) handleReportStatus(w http.ResponseWriter, r *http.Request) {
	sess := s.requirePostSession(w, r)
	if sess == nil {
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 5*time.Second)
	defer cancel()
	rep := s.loadReport(w, r, ctx)
	if rep == nil {
		return
	}
	status := r.PostForm.Get("status")
	if !validReportStatus(status) {
		http.Error(w, "Unknown status.", http.StatusBadRequest)
		return
	}
	if status != rep.Status {
		// Logged first, like every action: no log, no change.
		if s.audit(ctx, sess.email, ActionReportStatus, rep.ID, rep.Status+" → "+status) != nil {
			s.render(w, "report.html", reportData{PageHeader: s.header(r.Context(), sess, "reports"), Report: rep,
				Error: "The audit log couldn't be written, so the status wasn't changed."})
			return
		}
		if err := s.store.SetReportStatus(ctx, rep.ID, status); err != nil {
			http.Error(w, "Couldn't change the status.", http.StatusInternalServerError)
			return
		}
	}
	http.Redirect(w, r, "/reports", http.StatusSeeOther)
}

// accountLabel is how the panel names an account: its current username and
// the start of its id, or "deleted account" once it's gone.
func accountLabel(username, id string) string {
	short := id
	if len(short) > 8 {
		short = short[:8]
	}
	if id == "" {
		return "anonymous"
	}
	if username == "" {
		return "deleted account " + short
	}
	return "@" + username + " " + short
}
