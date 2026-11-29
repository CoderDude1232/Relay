package blob

import (
	"bytes"
	"errors"
	"path/filepath"
	"testing"
)

func TestReservationIsSingleUse(t *testing.T) {
	s, err := Open(filepath.Join(t.TempDir(), "blobs"), 1024)
	if err != nil {
		t.Fatal(err)
	}
	unallocated, _ := s.NewID()
	if err := s.Claim(unallocated); !errors.Is(err, ErrNotFound) {
		t.Fatalf("claim of never-allocated id: %v, want ErrNotFound", err)
	}

	id, _ := s.NewID()
	if err := s.Reserve(id); err != nil {
		t.Fatal(err)
	}
	if err := s.Reserve(id); err == nil {
		t.Fatal("double reservation accepted")
	}
	if err := s.Claim(id); err != nil {
		t.Fatalf("claim: %v", err)
	}
	if err := s.Put(id, bytes.NewReader([]byte("ct"))); err != nil {
		t.Fatal(err)
	}
	if err := s.Claim(id); !errors.Is(err, ErrNotFound) {
		t.Fatalf("second claim: %v, want ErrNotFound", err)
	}
	// The marker is never addressable as a blob.
	if _, err := s.Get(id + allocSuffix); !errors.Is(err, ErrNotFound) {
		t.Fatalf("marker readable as blob: %v", err)
	}
	if err := s.Claim("../etc/passwd"); !errors.Is(err, ErrNotFound) {
		t.Fatalf("path traversal: %v", err)
	}
}

// A failed upload gives the reservation back; a successful one uses it up.
func TestFailedUploadCanBeRetried(t *testing.T) {
	s, err := Open(filepath.Join(t.TempDir(), "blobs"), 4)
	if err != nil {
		t.Fatal(err)
	}
	id, _ := s.NewID()
	if err := s.Reserve(id); err != nil {
		t.Fatal(err)
	}
	if err := s.Claim(id); err != nil {
		t.Fatalf("claim: %v", err)
	}
	// While one upload holds the id, another can't claim it.
	if err := s.Claim(id); !errors.Is(err, ErrNotFound) {
		t.Fatalf("claim during upload: %v, want ErrNotFound", err)
	}
	if err := s.Put(id, bytes.NewReader([]byte("too large"))); !errors.Is(err, ErrTooLarge) {
		t.Fatalf("oversized put: %v, want ErrTooLarge", err)
	}
	s.Release(id)

	if err := s.Claim(id); err != nil {
		t.Fatalf("claim after failed upload: %v", err)
	}
	if err := s.Put(id, bytes.NewReader([]byte("ct"))); err != nil {
		t.Fatal(err)
	}
	s.Commit(id)
	if err := s.Claim(id); !errors.Is(err, ErrNotFound) {
		t.Fatalf("claim after successful upload: %v, want ErrNotFound", err)
	}
	// Release after a successful write doesn't reopen the id.
	s.Release(id)
	if err := s.Claim(id); !errors.Is(err, ErrNotFound) {
		t.Fatalf("claim after release of a written id: %v, want ErrNotFound", err)
	}
	if _, err := s.Get(id + uploadingSuffix); !errors.Is(err, ErrNotFound) {
		t.Fatalf("uploading marker readable as blob: %v", err)
	}
}
