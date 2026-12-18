package admin

import (
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"sync"
	"time"

	"github.com/go-webauthn/webauthn/webauthn"
)

// Sessions live in memory only: a restart signs everyone out, and nothing
// that grants access is ever written to disk.
const (
	sessionIdle     = 15 * time.Minute
	sessionMaxAge   = 8 * time.Hour
	ceremonyTTL     = 5 * time.Minute
	maxFailures     = 5
	failureWindow   = 15 * time.Minute
	lockoutDuration = 15 * time.Minute
)

type session struct {
	email    string
	passkey  string
	csrf     string
	created  time.Time
	lastSeen time.Time
	// Reports whose content this session opened (each one audit-logged):
	// only these may have their attachment copies fetched.
	viewed map[string]bool
}

// ceremony is a WebAuthn registration or login waiting for its second half.
type ceremony struct {
	data  webauthn.SessionData
	email string
	token []byte // enrolment only
	name  string // enrolment only
	// An account action waiting for its passkey tap: what, to whom, why,
	// and the session (by its CSRF token) that asked.
	action  *pendingAction
	expires time.Time
}

type pendingAction struct {
	report  string
	appeal  string
	account string
	action  string
	reason  string
	csrf    string
	devices []uint32 // block_devices only
}

type sessionStore struct {
	mu         sync.Mutex
	now        func() time.Time
	sessions   map[[32]byte]*session
	ceremonies map[[32]byte]*ceremony
	failures   map[string][]time.Time
	lockedTill map[string]time.Time
}

func newSessionStore(now func() time.Time) *sessionStore {
	return &sessionStore{
		now:        now,
		sessions:   map[[32]byte]*session{},
		ceremonies: map[[32]byte]*ceremony{},
		failures:   map[string][]time.Time{},
		lockedTill: map[string]time.Time{},
	}
}

func randomToken() string {
	b := make([]byte, 32)
	if _, err := rand.Read(b); err != nil {
		panic(err)
	}
	return base64.RawURLEncoding.EncodeToString(b)
}

func idKey(id string) [32]byte { return sha256.Sum256([]byte(id)) }

// create starts a session and returns its cookie value.
func (s *sessionStore) create(email, passkey string) string {
	s.mu.Lock()
	defer s.mu.Unlock()
	id := randomToken()
	now := s.now()
	s.sessions[idKey(id)] = &session{email: email, passkey: passkey, csrf: randomToken(), created: now, lastSeen: now,
		viewed: map[string]bool{}}
	return id
}

// get returns the session for id if it's alive and belongs to email. touch
// counts the request as activity (automatic page refreshes don't).
func (s *sessionStore) get(id, email string, touch bool) *session {
	if id == "" {
		return nil
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	k := idKey(id)
	sess, ok := s.sessions[k]
	if !ok {
		return nil
	}
	now := s.now()
	if now.Sub(sess.lastSeen) > sessionIdle || now.Sub(sess.created) > sessionMaxAge || sess.email != email {
		delete(s.sessions, k)
		return nil
	}
	if touch {
		sess.lastSeen = now
	}
	copied := *sess
	return &copied
}

// markViewed records that sess opened a report's content. get hands out
// copies of a session, which share this map with the stored one.
func (s *sessionStore) markViewed(sess *session, reportID string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if sess.viewed != nil {
		sess.viewed[reportID] = true
	}
}

// hasViewed is whether sess opened that report's content.
func (s *sessionStore) hasViewed(sess *session, reportID string) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	return sess.viewed[reportID]
}

func (s *sessionStore) end(id string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	delete(s.sessions, idKey(id))
}

func (s *sessionStore) putCeremony(c *ceremony) string {
	s.mu.Lock()
	defer s.mu.Unlock()
	now := s.now()
	for k, old := range s.ceremonies {
		if now.After(old.expires) {
			delete(s.ceremonies, k)
		}
	}
	id := randomToken()
	c.expires = now.Add(ceremonyTTL)
	s.ceremonies[idKey(id)] = c
	return id
}

// takeCeremony returns the ceremony once; a second call gets nil.
func (s *sessionStore) takeCeremony(id string) *ceremony {
	if id == "" {
		return nil
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	k := idKey(id)
	c, ok := s.ceremonies[k]
	delete(s.ceremonies, k)
	if !ok || s.now().After(c.expires) {
		return nil
	}
	return c
}

// locked reports whether sign-in is locked for email, and until when.
func (s *sessionStore) locked(email string) (bool, time.Time) {
	s.mu.Lock()
	defer s.mu.Unlock()
	until, ok := s.lockedTill[email]
	if ok && s.now().Before(until) {
		return true, until
	}
	delete(s.lockedTill, email)
	return false, time.Time{}
}

// fail records a failed sign-in and reports whether it locked email.
func (s *sessionStore) fail(email string) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	now := s.now()
	recent := s.failures[email][:0]
	for _, t := range s.failures[email] {
		if now.Sub(t) < failureWindow {
			recent = append(recent, t)
		}
	}
	recent = append(recent, now)
	s.failures[email] = recent
	if len(recent) >= maxFailures {
		s.lockedTill[email] = now.Add(lockoutDuration)
		delete(s.failures, email)
		return true
	}
	return false
}

func (s *sessionStore) succeeded(email string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	delete(s.failures, email)
}

func csrfMatches(want, got string) bool {
	return want != "" && subtle.ConstantTimeCompare([]byte(want), []byte(got)) == 1
}
