package admin

import (
	"context"
	"fmt"
	"html/template"
	"net/http"
	"strings"
	"time"

	"github.com/relayapp/relay-server/internal/api"
)

var templateFuncs = template.FuncMap{
	"bytes":    formatBytes,
	"ago":      formatAgo,
	"time":     func(ms int64) string { return time.UnixMilli(ms).UTC().Format("2006-01-02 15:04:05") + " UTC" },
	"mul":      func(a, b float64) float64 { return a * b },
	"duration": formatDuration,
	"account":  accountLabel,
	"reason":   reasonLabel,
	"inc":      func(i int) int { return i + 1 },
	"lower":    strings.ToLower,
	// attachmentRow pairs an attachment with its report page for the
	// template: its matches on the known list, and what the "add to the
	// list" forms need.
	"attachmentRow": func(d reportData, a ReportAttachment) map[string]any {
		category := "test"
		if d.Report.Reason == "child_safety" || d.Report.Reason == "terrorism" {
			category = d.Report.Reason
		}
		return map[string]any{"ReportID": d.Report.ID, "A": a, "CSRF": d.CSRF, "Category": category,
			"Categories": hashCategories, "Matches": d.MatchesFor(a.Index)}
	},
}

var reasonLabels = map[string]string{
	"spam": "Spam", "harassment": "Harassment", "inappropriate": "Inappropriate content",
	"impersonation": "Impersonation", "other": "Other",
	"child_safety": "Child safety", "violence": "Threat of violence",
	"terrorism": "Terrorism or violent extremism",
}

func reasonLabel(r string) string {
	if l, ok := reasonLabels[r]; ok {
		return l
	}
	return r
}

func formatBytes(n int64) string {
	if n < 0 {
		return "unknown"
	}
	const unit = 1024
	if n < unit {
		return fmt.Sprintf("%d B", n)
	}
	div, exp := int64(unit), 0
	for m := n / unit; m >= unit; m /= unit {
		div *= unit
		exp++
	}
	return fmt.Sprintf("%.1f %ciB", float64(n)/float64(div), "KMGTPE"[exp])
}

func formatDuration(d time.Duration) string {
	switch {
	case d < time.Minute:
		return fmt.Sprintf("%ds", int(d.Seconds()))
	case d < time.Hour:
		return fmt.Sprintf("%dm", int(d.Minutes()))
	case d < 48*time.Hour:
		return fmt.Sprintf("%dh %dm", int(d.Hours()), int(d.Minutes())%60)
	default:
		return fmt.Sprintf("%dd %dh", int(d.Hours())/24, int(d.Hours())%24)
	}
}

func formatAgo(d time.Duration) string { return formatDuration(d) + " ago" }

type signupDay struct {
	Date  string
	Count int64
}

type dashboardData struct {
	PageHeader
	Now       time.Time
	Relayd    *api.AdminStatus
	RelaydErr bool
	Uptime    time.Duration
	Totals    *Totals
	OldestAge time.Duration
	Signups   []signupDay
	SignupMax int64
	Audit     []AuditEntry
	AuditRows int
	ChainOK   bool
	ChainBad  int64
	DBErr     bool
}

func (s *Server) handleDashboard(w http.ResponseWriter, r *http.Request) {
	// The page refreshes itself with ?auto=1; that isn't activity, so an
	// unattended tab still times out.
	sess := s.currentSession(r, r.URL.Query().Get("auto") != "1")
	if sess == nil {
		s.clearCookie(w, "relayadmin")
		http.Redirect(w, r, "/login", http.StatusSeeOther)
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 5*time.Second)
	defer cancel()
	now := s.now()
	d := dashboardData{PageHeader: s.header(r.Context(), sess, "health"), Now: now}

	if st, err := s.status.Status(ctx); err == nil {
		d.Relayd = st
		d.Uptime = time.Duration(st.Now-st.StartedAt) * time.Second
	} else {
		d.RelaydErr = true
	}
	if t, err := s.store.Totals(ctx); err == nil {
		d.Totals = &t
		if t.OldestQueuedMs > 0 {
			d.OldestAge = now.Sub(time.UnixMilli(t.OldestQueuedMs))
		}
	} else {
		d.DBErr = true
	}
	if byDay, err := s.store.SignupsByDay(ctx); err == nil {
		d.SignupMax = 1
		for _, n := range byDay {
			d.SignupMax = max(d.SignupMax, n)
		}
		today := now.UTC().Unix() / 86400
		for day := today - 13; day <= today; day++ {
			n := byDay[day]
			d.Signups = append(d.Signups, signupDay{
				Date:  time.Unix(day*86400, 0).UTC().Format("Mon 2 Jan"),
				Count: n,
			})
		}
	} else {
		d.DBErr = true
	}
	if all, err := s.store.AllAudit(ctx); err == nil {
		d.AuditRows = len(all)
		d.ChainBad = VerifyChain(all)
		d.ChainOK = d.ChainBad == 0
		for i := len(all) - 1; i >= 0 && len(d.Audit) < 20; i-- {
			d.Audit = append(d.Audit, all[i])
		}
	} else {
		d.DBErr = true
	}
	s.render(w, "dashboard.html", d)
}
