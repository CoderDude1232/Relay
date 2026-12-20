package store

import (
	"encoding/hex"
	"testing"
)

func randomHex(n int) string { return hex.EncodeToString(randomBytes(n)) }

// A banned account's email, phone and sign-in identity can't be used again,
// by a new account or added to another one.
func TestBannedIdentifiers(t *testing.T) {
	s := openTestStore(t)
	email, phone := randomBytes(32), randomBytes(32)
	link := "apple:" + randomHex(8)
	id, _, err := s.CreateAccount("banme"+randomHex(4), email, Identity{Link: link}, "device-password", AccountPassword{})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := s.SetAccountPhone(id, phone, false); err != nil {
		t.Fatal(err)
	}
	devices, err := s.BeginBan(id)
	if err != nil || len(devices) != 1 || devices[0].Marked {
		t.Fatalf("BeginBan = %+v, %v", devices, err)
	}
	if dev, err := s.DeviceByID(id, 1); err != nil || !dev.Suspended || !dev.BanPending {
		t.Fatalf("device after ban = %+v, %v", dev, err)
	}
	for kind, v := range map[string][]byte{"email": email, "phone": phone, "link": []byte(link)} {
		if banned, err := s.IdentifierBanned(kind, v); err != nil || !banned {
			t.Fatalf("%s banned = %v, %v", kind, banned, err)
		}
	}
	if _, err := s.DeleteAccount(id); err != nil {
		t.Fatal(err)
	}

	if _, _, err := s.CreateAccount("again"+randomHex(4), email, Identity{}, "device-password", AccountPassword{}); !IsIdentityBanned(err) {
		t.Fatalf("new account with the banned email: %v", err)
	}
	if _, _, err := s.CreateAccount("again"+randomHex(4), nil, Identity{Link: link}, "device-password", AccountPassword{}); !IsIdentityBanned(err) {
		t.Fatalf("new account with the banned sign-in: %v", err)
	}
	other, _, err := s.CreateAccount("clean"+randomHex(4), randomBytes(32), Identity{}, "device-password", AccountPassword{})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := s.SetAccountPhone(other, phone, false); !IsIdentityBanned(err) {
		t.Fatalf("adding the banned phone: %v", err)
	}
	if err := s.SetAccountEmailToken(other, email); !IsIdentityBanned(err) {
		t.Fatalf("adding the banned email: %v", err)
	}
	if remaining, err := s.MarkDeviceBanned(other, 1); err != nil || remaining != 0 {
		t.Fatalf("MarkDeviceBanned = %d, %v", remaining, err)
	}
}
