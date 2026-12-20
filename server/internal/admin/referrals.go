package admin

import (
	"context"
	"fmt"
	"net/http"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"
)

// Referring a report to the authorities (the online safety standard's s 16,
// docs/ADMIN_PANEL.md). The panel says where to report and what to give
// them; the admin reports by phone or on the agency's own form, then records
// it here. A record is an audit-log entry, which is never deleted, so it
// outlasts the report's 180 days.

// Agency is somewhere a report can be referred.
type Agency struct {
	Key   string
	Name  string
	Phone string
	URL   string
	Note  string
}

var (
	agencyNCMEC = Agency{Key: "ncmec", Name: "NCMEC CyberTipline", URL: "https://report.cybertip.org/",
		Note: "Child abuse material, anywhere in the world. NCMEC passes it to police in the right country."}
	agencyACCCE = Agency{Key: "accce", Name: "ACCCE (Australian Federal Police)", URL: "https://www.accce.gov.au/report",
		Note: "Child exploitation with any link to Australia."}
	agencyTAT = Agency{Key: "tat", Name: "Tech Against Terrorism", URL: "https://techagainstterrorism.org/",
		Note: "Verifies terrorist and violent extremist material for platforms."}
	agencyNSH = Agency{Key: "nsh", Name: "National Security Hotline (Australia)", Phone: "1800 123 400",
		Note: "Possible terrorism in Australia that isn't an emergency."}
	agencyESafety = Agency{Key: "esafety", Name: "eSafety Commissioner", URL: "https://www.esafety.gov.au/report",
		Note: "Illegal or harmful online content affecting Australians."}
	agencyPolice = Agency{Key: "police", Name: "Police", Note: "Any other crime."}
	agencyOther  = Agency{Key: "other", Name: "Other", Note: "Name it in the note."}

	dangerTripleZero = Agency{Key: "000", Name: "Triple Zero (000)", Phone: "000",
		Note: "Someone in Australia is in immediate danger."}
	dangerPAL = Agency{Key: "131444", Name: "Police Assistance Line", Phone: "131 444",
		Note: "Australian police, when it isn't happening right now."}
	dangerAbroad = Agency{Key: "abroad", Name: "Police outside Australia",
		Note: "Their emergency number: 911 in the US and Canada, 999 in the UK, 112 in Europe."}
	dangerNCMEC = Agency{Key: "ncmec", Name: "NCMEC CyberTipline", URL: "https://report.cybertip.org/",
		Note: "A child in danger outside Australia, when you can't tell which country."}
)

// referralAgencies is where a report with this reason should go, most
// relevant first.
func referralAgencies(reason string) []Agency {
	switch reason {
	case "child_safety":
		return []Agency{agencyNCMEC, agencyACCCE, agencyESafety, agencyPolice, agencyOther}
	case "terrorism":
		return []Agency{agencyTAT, agencyNSH, agencyESafety, agencyPolice, agencyOther}
	default:
		return []Agency{agencyPolice, agencyESafety, agencyNCMEC, agencyACCCE, agencyTAT, agencyNSH, agencyOther}
	}
}

var dangerAgencies = []Agency{dangerTripleZero, dangerPAL, dangerAbroad, dangerNCMEC, agencyOther}

func findAgency(list []Agency, key string) (Agency, bool) {
	for _, a := range list {
		if a.Key == key {
			return a, true
		}
	}
	return Agency{}, false
}

// urgentReason is whether a report opens with the authorities section
// expanded.
func urgentReason(reason string) bool {
	return reason == "child_safety" || reason == "terrorism" || reason == "violence"
}

const (
	maxReferralReference = 100
	maxReferralNote      = 500
)

// referralText cleans a typed field for the audit log: one line, no control
// characters, at most max characters.
func referralText(s string, max int) (string, bool) {
	s = strings.TrimSpace(strings.Map(func(r rune) rune {
		if unicode.IsControl(r) {
			return ' '
		}
		return r
	}, s))
	return s, utf8.RuneCountInString(s) <= max && utf8.ValidString(s)
}

// handleReportReferral records that a report was referred to an agency, or
// that a danger to someone's life was reported to police.
func (s *Server) handleReportReferral(w http.ResponseWriter, r *http.Request) {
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
	action, list := ActionReportReferred, referralAgencies(rep.Reason)
	if r.PostForm.Get("kind") == "danger" {
		action, list = ActionDangerReported, dangerAgencies
	} else if r.PostForm.Get("kind") != "refer" {
		http.Error(w, "Unknown kind.", http.StatusBadRequest)
		return
	}
	agency, ok := findAgency(list, r.PostForm.Get("agency"))
	reference, refOK := referralText(r.PostForm.Get("reference"), maxReferralReference)
	note, noteOK := referralText(r.PostForm.Get("note"), maxReferralNote)
	if !ok || !refOK || !noteOK || (agency.Key == "other" && note == "") {
		http.Error(w, "Choose who it went to, and keep the reference to 100 and the note to 500 characters (a note is needed for Other).", http.StatusBadRequest)
		return
	}
	detail := agency.Name
	if reference != "" {
		detail += " · ref " + reference
	}
	if note != "" {
		detail += " · " + note
	}
	detail += " · against " + accountLabel(rep.ReportedUsername, rep.ReportedAccount)
	if s.audit(ctx, sess.email, action, rep.ID, detail) != nil {
		d := reportData{PageHeader: s.header(r.Context(), sess, "reports"), Report: rep, Devices: s.reportDevices(ctx, rep),
			Error: "The audit log couldn't be written, so the referral wasn't recorded. Try again."}
		s.fillAuthorities(ctx, &d)
		s.render(w, "report.html", d)
		return
	}
	http.Redirect(w, r, "/reports/"+rep.ID+"#authorities", http.StatusSeeOther)
}

// fillAuthorities adds the authorities section: agencies, the summary to
// give them, and what has been recorded so far.
func (s *Server) fillAuthorities(ctx context.Context, d *reportData) {
	d.Agencies = referralAgencies(d.Report.Reason)
	d.DangerAgencies = dangerAgencies
	d.Urgent = urgentReason(d.Report.Reason) || d.Report.KnownMatch
	d.Categories = hashCategories
	if matches, err := s.store.ReportMatches(ctx, d.Report.ID); err == nil {
		d.Matches = matches
	} else {
		d.MatchesErr = true
	}
	d.Summary = referralSummary(d.Report, d.Content, len(d.Devices))
	if entries, err := s.store.ReportReferrals(ctx, d.Report.ID); err == nil {
		d.Referrals = entries
	} else {
		d.ReferralsErr = true
	}
}

// referralSummary is the text to give an agency. Message text and
// fingerprints are in it only once the report's content has been opened
// (and that was logged).
func referralSummary(rep *Report, content *ReportContent, devices int) string {
	var b strings.Builder
	fmt.Fprintf(&b, "Relay (end-to-end encrypted messenger, relaymsg.app) abuse report %s\n", rep.ID)
	fmt.Fprintf(&b, "Reason given by the reporter: %s\n", reasonLabel(rep.Reason))
	fmt.Fprintf(&b, "Reported to Relay: %s\n", time.UnixMilli(rep.CreatedAt).UTC().Format("2006-01-02 15:04:05")+" UTC")
	if rep.ReportedDeleted() {
		fmt.Fprintf(&b, "Reported account: deleted (account id %s)\n", rep.ReportedAccount)
	} else {
		fmt.Fprintf(&b, "Reported account: username @%s, account id %s, %d device(s)\n", rep.ReportedUsername, rep.ReportedAccount, devices)
	}
	b.WriteString("Relay can't read messages. The messages below were decrypted on the reporter's phone and sent to Relay by the reporter.\n")
	if content == nil {
		b.WriteString("\n(Open the report's content to add the messages and file fingerprints here.)\n")
		return b.String()
	}
	if content.Details != "" {
		fmt.Fprintf(&b, "\nReporter's note: %s\n", content.Details)
	}
	for i, m := range content.Messages {
		fmt.Fprintf(&b, "\nMessage %d: %s\n", i+1, m)
		for _, a := range content.ForMessage(i) {
			b.WriteString(attachmentLine(a))
		}
	}
	for _, a := range content.Unattached() {
		b.WriteString(attachmentLine(a))
	}
	return b.String()
}

func attachmentLine(a ReportAttachment) string {
	line := "  File: " + a.ContentType
	if a.Filename != "" {
		line += ", " + a.Filename
	}
	line += ", " + formatBytes(a.Size)
	if a.SHA256 != "" {
		line += ", SHA-256 " + a.SHA256
	}
	if a.MD5 != "" {
		line += ", MD5 " + a.MD5
	}
	if a.PDQ != "" {
		line += ", PDQ " + a.PDQ
	}
	if !a.HasFile {
		line += " (Relay holds no copy)"
	}
	return line + "\n"
}
