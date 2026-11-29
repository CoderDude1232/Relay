package store

import (
	"bytes"
	"strings"
	"testing"
)

func TestAccountPasswordKeysAndUpgrade(t *testing.T) {
	const key = "k-0123456789abcdef0123456789abcdef0123456789"

	// A key-era hash accepts only the key.
	keyed, err := AccountPassword{Key: key}.hash()
	if err != nil {
		t.Fatal(err)
	}
	if ok, _, err := (AccountPassword{Key: key}).verify(keyed); !ok || err != nil {
		t.Fatalf("key rejected: %v %v", ok, err)
	}
	if ok, _, _ := (AccountPassword{Key: key + "x"}).verify(keyed); ok {
		t.Fatal("wrong key accepted")
	}
	if ok, _, _ := LegacyPassword(key).verify(keyed); ok {
		t.Fatal("raw value accepted against a keyed hash")
	}

	// A raw-password hash asks for the one-time upgrade, then upgrades.
	legacy, err := LegacyPassword("old-password").hash()
	if err != nil {
		t.Fatal(err)
	}
	// A key alone never matches a raw-password hash (no request for the raw
	// password that a malicious relay could abuse).
	if ok, _, err := (AccountPassword{Key: key}).verify(legacy); ok || err != nil {
		t.Fatalf("key against a raw hash: ok=%v err=%v, want a plain mismatch", ok, err)
	}
	if ok, up, _ := (AccountPassword{Key: key, Legacy: "wrong"}).verify(legacy); ok || up != nil {
		t.Fatal("wrong raw password upgraded")
	}
	ok, upgraded, err := AccountPassword{Key: key, Legacy: "old-password"}.verify(legacy)
	if !ok || err != nil || upgraded == nil {
		t.Fatalf("upgrade: ok=%v err=%v upgraded=%v", ok, err, upgraded != nil)
	}
	if ok, _, _ := (AccountPassword{Key: key}).verify(upgraded); !ok {
		t.Fatal("upgraded hash rejects the key")
	}
	// Older clients still work against a raw hash.
	if ok, up, _ := LegacyPassword("old-password").verify(legacy); !ok || up != nil {
		t.Fatal("older client rejected")
	}
}

func testKey(c byte) string { return strings.Repeat(string(c), 43) }

func TestSaltedPasswordRoundTrip(t *testing.T) {
	salt := bytes.Repeat([]byte{7}, AccountPasswordSaltBytes)
	stored, err := AccountPassword{Key2: testKey('a'), Salt: salt}.hash()
	if err != nil {
		t.Fatal(err)
	}
	if got, legacy := PasswordSalt(stored); legacy || !bytes.Equal(got, salt) {
		t.Fatalf("PasswordSalt = %x, legacy %v", got, legacy)
	}
	if ok, up, _ := (AccountPassword{Key2: testKey('a'), Salt: salt}).verify(stored); !ok || up != nil {
		t.Fatalf("right key: ok %v, upgraded %v", ok, up != nil)
	}
	if ok, _, _ := (AccountPassword{Key2: testKey('b'), Salt: salt}).verify(stored); ok {
		t.Fatal("wrong key accepted")
	}
	// The older shared-salt key alone never opens a salted hash.
	if ok, _, _ := (AccountPassword{Key: testKey('a')}).verify(stored); ok {
		t.Fatal("older key accepted for a salted hash")
	}
}

// An older hash upgrades on the first correct answer that also carries the
// salted key, and only then.
func TestOlderPasswordUpgradesToSalted(t *testing.T) {
	stored, err := AccountPassword{Key: testKey('a')}.hash()
	if err != nil {
		t.Fatal(err)
	}
	if _, legacy := PasswordSalt(stored); !legacy {
		t.Fatal("older hash not reported as legacy")
	}
	salt := bytes.Repeat([]byte{9}, AccountPasswordSaltBytes)
	if ok, up, _ := (AccountPassword{Key: testKey('x'), Key2: testKey('c'), Salt: salt}).verify(stored); ok || up != nil {
		t.Fatal("wrong older key accepted or upgraded")
	}
	ok, up, err := AccountPassword{Key: testKey('a'), Key2: testKey('c'), Salt: salt}.verify(stored)
	if err != nil || !ok || up == nil {
		t.Fatalf("upgrade: ok %v upgraded %v err %v", ok, up != nil, err)
	}
	if got, legacy := PasswordSalt(up); legacy || !bytes.Equal(got, salt) {
		t.Fatal("upgraded hash doesn't carry the salt")
	}
	if ok, _, _ := (AccountPassword{Key2: testKey('c'), Salt: salt}).verify(up); !ok {
		t.Fatal("salted key rejected after upgrade")
	}
	if ok, _, _ := (AccountPassword{Key: testKey('a')}).verify(up); ok {
		t.Fatal("older key still accepted after upgrade")
	}
	// Without the salted key the check passes but nothing is upgraded.
	if ok, up, _ := (AccountPassword{Key: testKey('a')}).verify(stored); !ok || up != nil {
		t.Fatal("older key alone should pass without upgrading")
	}
}
