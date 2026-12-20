package admin

// Updates to the person who filed a report, shown in their Relay chat (the
// Relay Team's end-to-end encrypted chat): relayd queues a ReportUpdate for
// each of their devices. Only the status and a reference travel; the reporter
// already knows what they reported. Anonymous reports have nobody to tell.

import (
	"context"
	"errors"
	"net/http"
	"time"

	"github.com/relayapp/relay-server/internal/store"
)

// ReporterUpdates sends an update to a report's reporter.
type ReporterUpdates interface {
	// UpdateReporter: errNotFound for an unknown report, errAnonymous for an
	// anonymous one.
	UpdateReporter(ctx context.Context, reportID, status string) error
}

var errAnonymous = errors.New("anonymous report")

// reporterStatuses are the updates the panel can send, as the panel and the
// reporter's app word them.
var reporterStatuses = map[string]string{
	"reviewing": "We're looking into it",
	"actioned":  "We've taken action",
	"no_action": "No action taken",
}

// Ref is the report's reference as its reporter sees it (store.ReportRef).
func (r Report) Ref() string { return store.ReportRef(r.ID) }

// ReporterUpdateLabel is the last update sent, as the panel shows it.
func (r Report) ReporterUpdateLabel() string { return reporterStatuses[r.ReporterUpdate] }

// handleReporterUpdate: POST /reports/{id}/reporter-update.
func (s *Server) handleReporterUpdate(w http.ResponseWriter, r *http.Request) {
	sess := s.requirePostSession(w, r)
	if sess == nil {
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 10*time.Second)
	defer cancel()
	rep := s.loadReport(w, r, ctx)
	if rep == nil {
		return
	}
	status := r.PostForm.Get("status")
	label, ok := reporterStatuses[status]
	if !ok {
		http.Error(w, "Unknown update.", http.StatusBadRequest)
		return
	}
	fail := func(msg string) {
		d := reportData{PageHeader: s.header(r.Context(), sess, "reports"), Report: rep, Devices: s.reportDevices(ctx, rep), Error: msg}
		s.fillAuthorities(ctx, &d)
		w.WriteHeader(http.StatusOK)
		s.render(w, "report.html", d)
	}
	if s.reporter == nil {
		fail("Updates to reporters aren't available: the panel can't reach relayd.")
		return
	}
	if rep.ReporterAccount == "" {
		fail("This report was filed anonymously, so there's nobody to tell.")
		return
	}
	detail := label + " · to " + accountLabel(rep.ReporterUsername, rep.ReporterAccount)
	if s.audit(ctx, sess.email, ActionReporterUpdated, rep.ID, detail) != nil {
		fail("The audit log couldn't be written, so the update wasn't sent.")
		return
	}
	if err := s.reporter.UpdateReporter(ctx, rep.ID, status); err != nil {
		_ = s.audit(context.WithoutCancel(ctx), sess.email, ActionReporterUpdateFailed, rep.ID, err.Error())
		fail("The update couldn't be sent. The audit log records the attempt.")
		return
	}
	http.Redirect(w, r, "/reports/"+rep.ID+"#reporter", http.StatusSeeOther)
}
