package api

import (
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"net/http"
	"strconv"
	"strings"
	"unicode/utf8"

	"github.com/relayapp/relay-server/internal/inbox"
	"github.com/relayapp/relay-server/internal/store"
)

// maxMailReply bounds a reply's text from the panel.
const maxMailReply = 20000

// SetInbox enables the panel's Mail tab routes on the admin socket.
func (s *Server) SetInbox(ib *inbox.Inbox) { s.inbox = ib }

// MailSyncResult is POST /mail/sync's answer.
type MailSyncResult struct {
	New int `json:"new"`
}

// MailReplyResult is POST /mail/{id}/reply's answer.
type MailReplyResult struct {
	ID int64  `json:"id"`
	To string `json:"to"`
}

// MailFile is POST /mail/{id}/files/{file}'s answer.
type MailFile struct {
	URL         string `json:"url"`
	Filename    string `json:"filename"`
	ContentType string `json:"contentType"`
}

func (s *Server) mountAdminMailRoutes(mux *http.ServeMux) {
	mux.HandleFunc("POST /mail/sync", s.handleAdminMailSync)
	mux.HandleFunc("POST /mail/{id}/reply", s.handleAdminMailReply)
	mux.HandleFunc("POST /mail/{id}/files/{file}", s.handleAdminMailFile)
}

func (s *Server) mailID(w http.ResponseWriter, r *http.Request) (int64, bool) {
	if s.inbox == nil {
		httpError(w, http.StatusServiceUnavailable, "mail is off")
		return 0, false
	}
	id, err := strconv.ParseInt(r.PathValue("id"), 10, 64)
	if err != nil || id <= 0 {
		httpError(w, http.StatusBadRequest, "bad id")
		return 0, false
	}
	return id, true
}

func (s *Server) handleAdminMailSync(w http.ResponseWriter, r *http.Request) {
	if s.inbox == nil {
		httpError(w, http.StatusServiceUnavailable, "mail is off")
		return
	}
	n, err := s.inbox.Sync(r.Context())
	if err != nil {
		slog.Warn("admin socket: mail sync failed", "err", err.Error())
		httpError(w, http.StatusBadGateway, "sync failed")
		return
	}
	writeJSON(w, http.StatusOK, MailSyncResult{New: n})
}

func (s *Server) handleAdminMailReply(w http.ResponseWriter, r *http.Request) {
	id, ok := s.mailID(w, r)
	if !ok {
		return
	}
	var req struct {
		Body string `json:"body"`
		By   string `json:"by"`
	}
	if json.NewDecoder(io.LimitReader(r.Body, 256<<10)).Decode(&req) != nil ||
		strings.TrimSpace(req.Body) == "" || utf8.RuneCountInString(req.Body) > maxMailReply || !utf8.ValidString(req.Body) {
		httpError(w, http.StatusBadRequest, "bad reply")
		return
	}
	sent, err := s.inbox.Reply(r.Context(), id, req.Body, req.By)
	switch {
	case errors.Is(err, store.ErrNotFound):
		httpError(w, http.StatusNotFound, "no such mail")
	case errors.Is(err, inbox.ErrNotInbound):
		httpError(w, http.StatusConflict, "not a received message")
	case err != nil:
		slog.Warn("admin socket: mail reply failed", "mail", id, "err", err.Error())
		httpError(w, http.StatusBadGateway, "send failed")
	default:
		writeJSON(w, http.StatusOK, MailReplyResult{ID: sent.ID, To: sent.To})
	}
}

func (s *Server) handleAdminMailFile(w http.ResponseWriter, r *http.Request) {
	id, ok := s.mailID(w, r)
	if !ok {
		return
	}
	f, err := s.inbox.Attachment(r.Context(), id, r.PathValue("file"))
	switch {
	case errors.Is(err, store.ErrNotFound), errors.Is(err, inbox.ErrNoSuchFile), errors.Is(err, inbox.ErrNotInbound):
		httpError(w, http.StatusNotFound, "no such file")
	case err != nil:
		slog.Warn("admin socket: mail file failed", "mail", id, "err", err.Error())
		httpError(w, http.StatusBadGateway, "failed")
	default:
		writeJSON(w, http.StatusOK, MailFile{URL: f.DownloadURL, Filename: f.Filename, ContentType: f.ContentType})
	}
}
