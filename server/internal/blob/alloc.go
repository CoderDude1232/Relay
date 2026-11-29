package blob

import (
	"errors"
	"os"
)

// Upload reservations. Attachment GET/PUT are unauthenticated (the 128-bit id
// is the capability), so the relay must not accept a PUT to an arbitrary id:
// only an id handed out by the authenticated allocate call, and only once.
// Reserve drops an empty "<id>.alloc" marker. Claim renames it to
// "<id>.uploading" atomically, so only one upload at a time can hold an id.
// Commit removes that marker once the blob is written; Release puts the
// ".alloc" marker back when the upload failed (too large, the client went
// away, a disk error), so the same id can be uploaded again instead of being
// lost. A rename keeps the marker's mtime, so GC still reaps a reservation
// at the usual age however many attempts it had, and reaps a marker an
// interrupted process left behind. (Neither suffix matches idPattern, so a
// marker can't be fetched or overwritten as a blob.)

const (
	allocSuffix     = ".alloc"
	uploadingSuffix = ".uploading"
)

// Reserve records id as allocated and not yet written.
func (s *Store) Reserve(id string) error {
	p, ok := s.path(id)
	if !ok {
		return ErrNotFound
	}
	f, err := os.OpenFile(p+allocSuffix, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0o600)
	if err != nil {
		return err
	}
	return f.Close()
}

// Claim takes id's reservation for one upload; follow it with Commit or
// Release. It returns ErrNotFound if id was never allocated, its reservation
// expired, another upload holds it, or the blob is already written (so a blob
// is written at most once).
func (s *Store) Claim(id string) error {
	p, ok := s.path(id)
	if !ok {
		return ErrNotFound
	}
	if err := os.Rename(p+allocSuffix, p+uploadingSuffix); err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return ErrNotFound
		}
		return err
	}
	if _, err := os.Stat(p); err == nil {
		os.Remove(p + uploadingSuffix)
		return ErrNotFound // already written (defensive; markers are single-use)
	}
	return nil
}

// Commit ends a claim whose blob was written: the id can't be uploaded again.
func (s *Store) Commit(id string) {
	if p, ok := s.path(id); ok {
		os.Remove(p + uploadingSuffix)
	}
}

// Release ends a claim whose upload failed, giving the reservation back so the
// id can be uploaded again. Nothing happens if the blob exists or the marker
// is gone (reaped by GC meanwhile).
func (s *Store) Release(id string) {
	p, ok := s.path(id)
	if !ok {
		return
	}
	if _, err := os.Stat(p); err == nil {
		os.Remove(p + uploadingSuffix)
		return
	}
	os.Rename(p+uploadingSuffix, p+allocSuffix)
}
