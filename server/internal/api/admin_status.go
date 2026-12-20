package api

// The admin status page (cmd/relayadmin) reads these numbers from relayd over
// a Unix socket that is never on the public listener. They are counts and
// health only: nothing here names an account, a device or an address. The
// same socket carries the panel's account actions (admin_accounts.go).

import (
	"encoding/json"
	"net/http"
	"runtime/debug"
	"time"

	"github.com/relayapp/relay-server/internal/history"
)

// AdminStatus is the JSON served at GET /status on the admin socket.
type AdminStatus struct {
	Version        string `json:"version"`
	StartedAt      int64  `json:"startedAt"`
	Now            int64  `json:"now"`
	Connections    int    `json:"connections"`
	AttachmentUsed int64  `json:"attachmentBytes"`
	AttachmentCap  int64  `json:"attachmentCap"`

	PhoneConfigured bool `json:"phoneConfigured"`
	PhoneSentToday  int  `json:"phoneSentToday"`
	PhoneDailyCap   int  `json:"phoneDailyCap"`
	EmailConfigured bool `json:"emailConfigured"`
	EmailSentToday  int  `json:"emailSentToday"`
	EmailDailyCap   int  `json:"emailDailyCap"`

	TURNConfigured bool             `json:"turnConfigured"`
	TURNFailover   bool             `json:"turnFailover"`
	TURNHealthy    bool             `json:"turnHealthy"`
	TURNAgent      *TURNAgentStatus `json:"turnAgent,omitempty"`

	History *history.StorageStatus `json:"history,omitempty"`
}

// AdminStatus collects the current numbers. startedAt is relayd's start time.
func (s *Server) AdminStatus(startedAt time.Time) AdminStatus {
	now := time.Now()
	today := now.Unix() / 86400
	st := AdminStatus{
		Version:        buildVersion(),
		StartedAt:      startedAt.Unix(),
		Now:            now.Unix(),
		Connections:    s.hub.SessionCount(),
		AttachmentUsed: s.blobs.Usage(),
		AttachmentCap:  s.attachDiskCap,
		TURNConfigured: len(s.turnURLs) > 0,
		TURNFailover:   s.turnHealth != nil && s.cfTURN != nil,
		TURNHealthy:    true,
	}
	if p := s.phone; p != nil {
		p.mu.Lock()
		st.PhoneConfigured, st.PhoneDailyCap = true, p.dailyCap
		if p.day == today {
			st.PhoneSentToday = p.sentToday
		}
		p.mu.Unlock()
	}
	if s.mailer != nil && s.emailCodes != nil {
		c := s.emailCodes
		c.mu.Lock()
		st.EmailConfigured, st.EmailDailyCap = true, s.emailDailyCap
		if c.day == today {
			st.EmailSentToday = c.sent
		}
		c.mu.Unlock()
	}
	if s.turnHealth != nil {
		st.TURNHealthy = s.turnHealth.Healthy()
		st.TURNAgent = s.turnHealth.Agent()
	}
	if s.history != nil {
		hs := s.history.Status()
		st.History = &hs
	}
	return st
}

// AdminHandler serves the admin socket: GET /status and the account actions.
// It must never be mounted on the public listener.
func (s *Server) AdminHandler(startedAt time.Time) http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /status", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		w.Header().Set("Cache-Control", "no-store")
		_ = json.NewEncoder(w).Encode(s.AdminStatus(startedAt))
	})
	s.mountAdminAccountRoutes(mux)
	s.mountAdminMailRoutes(mux)
	return mux
}

// buildVersion is the git commit relayd was built from, with "+dirty" when
// the tree had uncommitted changes, or "unknown".
func buildVersion() string {
	info, ok := debug.ReadBuildInfo()
	if !ok {
		return "unknown"
	}
	var rev string
	var dirty bool
	for _, kv := range info.Settings {
		switch kv.Key {
		case "vcs.revision":
			rev = kv.Value
		case "vcs.modified":
			dirty = kv.Value == "true"
		}
	}
	if rev == "" {
		return "unknown"
	}
	if len(rev) > 12 {
		rev = rev[:12]
	}
	if dirty {
		rev += "+dirty"
	}
	return rev
}
