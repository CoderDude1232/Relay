package store

import (
	"crypto/rand"
	"errors"
	"sync"
	"testing"
)

func randomBytes(n int) []byte {
	b := make([]byte, n)
	rand.Read(b)
	return b
}

func TestProfileWriteNeedsTheFirstWritersSecret(t *testing.T) {
	s := openTestStore(t)
	id, owner, other := randomBytes(32), randomBytes(32), randomBytes(32)
	blob := make([]byte, ProfileBlobSize)
	if err := s.PutProfile(id, owner, blob, 1); err != nil {
		t.Fatal(err)
	}
	if err := s.PutProfile(id, other, blob, 1); !errors.Is(err, ErrProfileWriteKey) {
		t.Fatalf("write under another secret: %v", err)
	}
	if err := s.DeleteProfile(id, other); !errors.Is(err, ErrProfileWriteKey) {
		t.Fatalf("delete under another secret: %v", err)
	}
	if err := s.PutProfile(id, owner, blob, 2); err != nil {
		t.Fatal(err)
	}
	if err := s.DeleteProfile(id, owner); err != nil {
		t.Fatal(err)
	}
}

// Two first writes with different secrets at once: exactly one succeeds, and
// the stored row belongs to it.
func TestConcurrentFirstProfileWritesNeverBothSucceed(t *testing.T) {
	s := openTestStore(t)
	for round := 0; round < 20; round++ {
		id := randomBytes(32)
		secrets := [][]byte{randomBytes(32), randomBytes(32)}
		errs := make([]error, 2)
		var start, done sync.WaitGroup
		start.Add(1)
		for i := range secrets {
			done.Add(1)
			go func(i int) {
				defer done.Done()
				start.Wait()
				blob := make([]byte, ProfileBlobSize)
				blob[0] = byte(i + 1)
				errs[i] = s.PutProfile(id, secrets[i], blob, 1)
			}(i)
		}
		start.Done()
		done.Wait()

		var winner = -1
		for i, err := range errs {
			switch {
			case err == nil:
				if winner >= 0 {
					t.Fatalf("round %d: both first writes succeeded", round)
				}
				winner = i
			case !errors.Is(err, ErrProfileWriteKey):
				t.Fatalf("round %d: %v", round, err)
			}
		}
		if winner < 0 {
			t.Fatalf("round %d: neither write succeeded", round)
		}
		stored, err := s.Profile(id)
		if err != nil {
			t.Fatal(err)
		}
		if stored[0] != byte(winner+1) {
			t.Fatalf("round %d: stored blob isn't the winner's", round)
		}
		if err := s.DeleteProfile(id, secrets[winner]); err != nil {
			t.Fatal(err)
		}
	}
}
