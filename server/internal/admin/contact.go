package admin

// Messaging a reporter or a reported account from the Relay Team account.
// Chats are end-to-end encrypted, so the panel can't send them: it gives a
// relay://add link (and its QR code, for the team phone) that opens the chat in
// the Relay app signed in as the team. Each one opened is in the audit log.

import (
	"context"
	"fmt"
	"html/template"
	"net/http"
	"net/url"
	"regexp"
	"strings"
	"time"

	"rsc.io/qr"
)

var contactUsername = regexp.MustCompile(`^[a-z0-9._-]{1,64}$`)

type contactData struct {
	PageHeader
	Report   *Report
	Role     string // "reporter" or "reported account"
	Username string
	Link     template.URL
	QR       template.HTML
}

// handleReportContact: POST /reports/{id}/contact, who=reporter|reported.
func (s *Server) handleReportContact(w http.ResponseWriter, r *http.Request) {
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
	var role, username, account string
	switch r.PostForm.Get("who") {
	case "reporter":
		role, username, account = "reporter", rep.ReporterUsername, rep.ReporterAccount
	case "reported":
		role, username, account = "reported account", rep.ReportedUsername, rep.ReportedAccount
	default:
		http.Error(w, "Unknown recipient.", http.StatusBadRequest)
		return
	}
	fail := func(msg string) {
		d := reportData{PageHeader: s.header(r.Context(), sess, "reports"), Report: rep, Devices: s.reportDevices(ctx, rep), Error: msg}
		s.fillAuthorities(ctx, &d)
		s.render(w, "report.html", d)
	}
	if account == "" {
		fail("This report was filed anonymously, so there's nobody to message.")
		return
	}
	if !contactUsername.MatchString(username) {
		fail("That account has no username (it may have been deleted), so it can't be messaged.")
		return
	}
	if s.audit(ctx, sess.email, ActionContactOpened, rep.ID, "with "+accountLabel(username, account)+" ("+role+")") != nil {
		fail("The audit log couldn't be written, so the chat link wasn't shown.")
		return
	}
	link := "relay://add/" + url.PathEscape(username)
	svg, err := qrSVG(link)
	if err != nil {
		fail("Couldn't make the QR code.")
		return
	}
	s.render(w, "contact.html", contactData{
		PageHeader: s.header(r.Context(), sess, "reports"), Report: rep, Role: role, Username: username,
		Link: template.URL(link), QR: svg,
	})
}

// qrSVG draws text as a QR code, one rect per dark module. Only numbers go
// into the markup, so it's safe to mark as HTML.
func qrSVG(text string) (template.HTML, error) {
	code, err := qr.Encode(text, qr.M)
	if err != nil {
		return "", err
	}
	const quiet = 4
	n := code.Size + 2*quiet
	var b strings.Builder
	fmt.Fprintf(&b, `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 %d %d" width="240" height="240" shape-rendering="crispEdges" role="img" aria-label="QR code"><rect width="%d" height="%d" fill="#fff"/><path fill="#000" d="`, n, n, n, n)
	for y := 0; y < code.Size; y++ {
		for x := 0; x < code.Size; x++ {
			if code.Black(x, y) {
				fmt.Fprintf(&b, "M%d %dh1v1h-1z", x+quiet, y+quiet)
			}
		}
	}
	b.WriteString(`"/></svg>`)
	return template.HTML(b.String()), nil
}
