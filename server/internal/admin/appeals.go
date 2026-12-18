package admin

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"time"
)

// Appeals from banned iPhones (docs/ADMIN_PANEL.md, stage 3b): a phone sold
// on, or a ban made in error. Approving or declining needs a reason and a
// passkey tap, like the account actions; relayd clears Apple's bit.

var appealAudit = map[string]string{
	"approve": ActionAppealApproved,
	"decline": ActionAppealDeclined,
}

type appealsData struct {
	PageHeader
	Filter  string
	Appeals []Appeal
	Limit   int
	DBErr   bool
}

func validAppealStatus(s string) bool {
	switch s {
	case AppealOpen, AppealApproved, AppealDeclined, AppealRedeemed:
		return true
	}
	return false
}

func (s *Server) handleAppeals(w http.ResponseWriter, r *http.Request) {
	sess := s.requireSession(w, r)
	if sess == nil {
		return
	}
	filter := r.URL.Query().Get("status")
	if filter == "" {
		filter = AppealOpen
	}
	status := filter
	if filter == "all" {
		status = ""
	} else if !validAppealStatus(filter) {
		http.Redirect(w, r, "/appeals", http.StatusSeeOther)
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 5*time.Second)
	defer cancel()
	d := appealsData{PageHeader: s.header(r.Context(), sess, "appeals"), Filter: filter, Limit: reportListLimit}
	list, err := s.store.Appeals(ctx, status, reportListLimit)
	if err != nil {
		d.DBErr = true
	}
	d.Appeals = list
	s.render(w, "appeals.html", d)
}

func (s *Server) handleAppealBegin(w http.ResponseWriter, r *http.Request) {
	sess, req, reason := s.beginRequest(w, r)
	if sess == nil {
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 5*time.Second)
	defer cancel()
	a, ok := s.loadOpenAppeal(w, r, ctx)
	if !ok {
		return
	}
	if _, known := appealAudit[req.Action]; !known {
		jsonError(w, http.StatusConflict, "Unknown action.")
		return
	}
	s.startTap(w, ctx, sess, &pendingAction{appeal: a.ID, action: req.Action, reason: reason})
}

func (s *Server) handleAppealFinish(w http.ResponseWriter, r *http.Request) {
	ctx, cancel := context.WithTimeout(r.Context(), 30*time.Second)
	defer cancel()
	sess, pa, p := s.checkTap(w, r, ctx, func(a *pendingAction) bool { return a.appeal != "" && a.appeal == r.PathValue("id") })
	if sess == nil {
		return
	}
	a, ok := s.loadOpenAppeal(w, r, ctx)
	if !ok {
		return
	}
	if s.audit(ctx, sess.email, appealAudit[pa.action], a.ID,
		fmt.Sprintf("marked %s, passkey %s: %s", monthOrUnknown(a.BanMonth), p.Name, pa.reason)) != nil {
		jsonError(w, http.StatusInternalServerError, "The audit log couldn't be written, so nothing was done.")
		return
	}
	note, err := s.accounts.AppealAction(ctx, a.ID, pa.action)
	if err != nil {
		msg := "relayd didn't carry it out. The audit log records the attempt."
		if errors.Is(err, errAlreadyDecided) || errors.Is(err, errNotFound) {
			msg = "That appeal was already decided or is gone."
		}
		_ = s.audit(context.WithoutCancel(ctx), sess.email, ActionAppealFailed, a.ID, pa.action+": "+err.Error())
		jsonError(w, http.StatusBadGateway, msg)
		return
	}
	_ = s.audit(context.WithoutCancel(ctx), sess.email, ActionAppealResult, a.ID, note)
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "note": note})
}

// loadOpenAppeal reads the path's appeal for a JSON request; it must still
// be open.
func (s *Server) loadOpenAppeal(w http.ResponseWriter, r *http.Request, ctx context.Context) (*Appeal, bool) {
	id := r.PathValue("id")
	if !reportIDPattern.MatchString(id) {
		jsonError(w, http.StatusNotFound, "No such appeal.")
		return nil, false
	}
	a, err := s.store.Appeal(ctx, id)
	if errors.Is(err, errNotFound) {
		jsonError(w, http.StatusNotFound, "No such appeal.")
		return nil, false
	}
	if err != nil {
		jsonError(w, http.StatusInternalServerError, "Couldn't read the appeal.")
		return nil, false
	}
	if a.Status != AppealOpen {
		jsonError(w, http.StatusConflict, "That appeal was already decided. Reload the page.")
		return nil, false
	}
	return a, true
}

func monthOrUnknown(m string) string {
	if m == "" {
		return "at an unknown time"
	}
	return "in " + m
}
