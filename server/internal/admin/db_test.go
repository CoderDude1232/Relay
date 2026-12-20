package admin

import (
	"context"
	"os"
	"strings"
	"testing"
	"time"

	"github.com/go-webauthn/webauthn/webauthn"
	"github.com/relayapp/relay-server/internal/store"
)

// Runs against a throwaway database: RELAY_TEST_DSN.
func TestDB(t *testing.T) {
	dsn := os.Getenv("RELAY_TEST_DSN")
	if dsn == "" {
		t.Skip("set RELAY_TEST_DSN to run Postgres-backed admin tests")
	}
	st, err := store.Open(dsn) // creates the admin tables and views
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	ctx := context.Background()
	db, err := OpenDB(ctx, dsn)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	for _, table := range []string{"admin_audit", "admin_passkeys", "admin_enroll_tokens"} {
		if _, err := db.pool.Exec(ctx, "DELETE FROM "+table); err != nil {
			t.Fatal(err)
		}
	}

	for _, a := range []string{"one", "two", "three"} {
		if err := db.Audit(ctx, "tester", a, "", "detail "+a); err != nil {
			t.Fatal(err)
		}
	}
	entries, err := db.AllAudit(ctx)
	if err != nil || len(entries) != 3 {
		t.Fatalf("audit = %d entries, %v", len(entries), err)
	}
	if bad := VerifyChain(entries); bad != 0 {
		t.Fatalf("chain broken at %d", bad)
	}

	token := []byte(randomToken())
	if err := db.CreateEnrollToken(ctx, token, "owner@example.com", "Key", time.Now().Add(time.Minute)); err != nil {
		t.Fatal(err)
	}
	if got, err := db.EnrollToken(ctx, token); err != nil || got.Email != "owner@example.com" {
		t.Fatalf("EnrollToken = %+v, %v", got, err)
	}
	p := Passkey{CredentialID: []byte("cred-1"), Email: "owner@example.com", UserHandle: []byte("handle"),
		Credential: webauthn.Credential{ID: []byte("cred-1"), PublicKey: []byte{1, 2, 3}}, Name: "Key",
		CreatedAt: time.Now().UnixMilli()}
	if err := db.Enroll(ctx, token, p); err != nil {
		t.Fatal(err)
	}
	if err := db.Enroll(ctx, token, Passkey{CredentialID: []byte("cred-2")}); err == nil {
		t.Fatal("a token was spent twice")
	}
	got, err := db.Passkey(ctx, []byte("cred-1"))
	if err != nil || got.Name != "Key" || string(got.Credential.PublicKey) != "\x01\x02\x03" {
		t.Fatalf("Passkey = %+v, %v", got, err)
	}
	got.Credential.Authenticator.SignCount = 7
	if err := db.PasskeyUsed(ctx, got.CredentialID, got.Credential); err != nil {
		t.Fatal(err)
	}
	if again, _ := db.Passkey(ctx, []byte("cred-1")); again.Credential.Authenticator.SignCount != 7 || again.LastUsedAt == 0 {
		t.Fatalf("PasskeyUsed didn't stick: %+v", again)
	}
	if list, err := db.Passkeys(ctx, "owner@example.com"); err != nil || len(list) != 1 {
		t.Fatalf("Passkeys = %d, %v", len(list), err)
	}

	expired := []byte(randomToken())
	_ = db.CreateEnrollToken(ctx, expired, "owner@example.com", "Old", time.Now().Add(-time.Minute))
	if err := db.Enroll(ctx, expired, Passkey{CredentialID: []byte("cred-3")}); err == nil {
		t.Fatal("an expired token was spent")
	}

	if _, err := db.Totals(ctx); err != nil {
		t.Fatal(err)
	}
	if _, err := db.SignupsByDay(ctx); err != nil {
		t.Fatal(err)
	}

	// Reports. The accounts don't exist, so the usernames come back empty.
	reported, reporter := "a0000000-0000-4000-8000-000000000001", "a0000000-0000-4000-8000-000000000002"
	if _, err := db.pool.Exec(ctx, `DELETE FROM reports WHERE reported_account = $1`, reported); err != nil {
		t.Fatal(err)
	}
	id, err := st.CreateReport(reporter, reported, "spam", "a note", `["hello","there"]`)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := st.CreateReport(reporter, reported, "harassment", "", "[]"); err != nil {
		t.Fatal(err)
	}
	r, err := db.Report(ctx, id)
	if err != nil {
		t.Fatal(err)
	}
	if r.Status != ReportOpen || r.Reason != "spam" || r.ReportedUsername != "" || r.Reported30d != 2 ||
		r.MessageCount != 2 || r.DetailsChars != 6 {
		t.Fatalf("Report = %+v", r)
	}
	c, err := db.ReportContent(ctx, id)
	if err != nil || c.Details != "a note" || len(c.Messages) != 2 || c.Messages[1] != "there" {
		t.Fatalf("ReportContent = %+v, %v", c, err)
	}
	if err := db.SetReportStatus(ctx, id, ReportReviewed); err != nil {
		t.Fatal(err)
	}
	if err := db.SetReportStatus(ctx, id, "bogus"); err == nil {
		t.Fatal("the database took an unknown status")
	}
	open, err := db.Reports(ctx, ReportOpen, 50)
	if err != nil {
		t.Fatal(err)
	}
	for _, o := range open {
		if o.ID == id {
			t.Fatal("a reviewed report is listed as open")
		}
	}
	if all, err := db.Reports(ctx, "", 50); err != nil || len(all) < 2 {
		t.Fatalf("Reports(all) = %d, %v", len(all), err)
	}
	if totals, err := db.Totals(ctx); err != nil || totals.OpenReports < 1 {
		t.Fatalf("Totals = %+v, %v", totals, err)
	}
	if err := db.SetReportStatus(ctx, "a0000000-0000-4000-8000-00000000ffff", ReportReviewed); err == nil {
		t.Fatal("status set on a report that doesn't exist")
	}
	_, _ = db.pool.Exec(ctx, `DELETE FROM reports WHERE reported_account = $1`, reported)

	// Appeals: the panel sees the message and month, never the token.
	appeal := "b0000000-0000-4000-8000-000000000001"
	_, _ = db.pool.Exec(ctx, `DELETE FROM device_appeals WHERE id = $1`, appeal)
	if err := st.CreateAppeal(appeal, []byte("hash"), "device-token", "sold to me", "2026-06"); err != nil {
		t.Fatal(err)
	}
	a, err := db.Appeal(ctx, appeal)
	if err != nil || a.Status != AppealOpen || a.Message != "sold to me" || a.BanMonth != "2026-06" {
		t.Fatalf("Appeal = %+v, %v", a, err)
	}
	if list, err := db.Appeals(ctx, AppealOpen, 50); err != nil || len(list) == 0 {
		t.Fatalf("Appeals = %d, %v", len(list), err)
	}
	if totals, err := db.Totals(ctx); err != nil || totals.OpenAppeals < 1 {
		t.Fatalf("Totals = %+v, %v", totals, err)
	}
	if err := st.DecideAppeal(appeal, "open", "approved"); err != nil {
		t.Fatal(err)
	}
	if err := st.DecideAppeal(appeal, "open", "declined"); err == nil {
		t.Fatal("an appeal was decided twice")
	}
	if got, _ := st.Appeal(appeal); got.Token != "" || got.DecidedAt == 0 {
		t.Fatalf("decided appeal kept its token: %+v", got)
	}
	_, _ = db.pool.Exec(ctx, `DELETE FROM device_appeals WHERE id = $1`, appeal)
}

// The known-fingerprints list against real Postgres: the matching view, its
// PDQ distance, and old reports flagged when an entry is added later.
func TestDBFingerprints(t *testing.T) {
	dsn := os.Getenv("RELAY_TEST_DSN")
	if dsn == "" {
		t.Skip("set RELAY_TEST_DSN to run Postgres-backed admin tests")
	}
	st, err := store.Open(dsn)
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	ctx := context.Background()
	db, err := OpenDB(ctx, dsn)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	if _, err := db.pool.Exec(ctx, "DELETE FROM known_hashes"); err != nil {
		t.Fatal(err)
	}
	near := flipBits(rosePDQ, 10)
	id, err := st.CreateReport("7c2e1b8d-aaaa-4bbb-8ccc-dddd0000eeee", "5b1f0a9e-1111-4222-8333-944455556666", "child_safety", "", "[]",
		store.ReportAttachment{MessageIndex: -1, ContentType: "image/jpeg", Size: 10, SHA256: strings.Repeat("ab", 32), MD5: roseMD5, PDQ: near},
		store.ReportAttachment{MessageIndex: -1, ContentType: "image/jpeg", Size: 10, PDQ: flipBits(rosePDQ, 40)})
	if err != nil {
		t.Fatal(err)
	}
	defer db.pool.Exec(ctx, "DELETE FROM reports WHERE id = $1", id)
	if rep, err := db.Report(ctx, id); err != nil || rep.KnownMatch {
		t.Fatalf("before = %+v, %v", rep, err)
	}

	added, err := db.AddKnownHashes(ctx, []KnownHash{
		{Kind: "pdq", Value: rosePDQ, Category: "test", Source: "manual", Note: "rose", AddedBy: "owner@example.com"},
		{Kind: "md5", Value: roseMD5, Category: "test", AddedBy: "owner@example.com"},
		{Kind: "pdq", Value: rosePDQ, Category: "test", AddedBy: "owner@example.com"}, // duplicate
	})
	if err != nil || added != 2 {
		t.Fatalf("added = %d, %v", added, err)
	}
	rep, err := db.Report(ctx, id)
	if err != nil || !rep.KnownMatch {
		t.Fatalf("after = %+v, %v", rep, err)
	}
	matches, err := db.ReportMatches(ctx, id)
	if err != nil || len(matches) != 2 {
		t.Fatalf("matches = %+v, %v", matches, err)
	}
	for _, m := range matches {
		if m.Index != 0 || (m.Kind == "pdq" && (m.Distance != 10 || m.Note != "rose")) || (m.Kind == "md5" && m.Distance != 0) {
			t.Fatalf("match = %+v", m)
		}
	}
	list, total, err := db.KnownHashes(ctx, "f139", false, 10)
	if err != nil || total != 2 || len(list) != 1 || list[0].Kind != "pdq" {
		t.Fatalf("list = %+v, %d, %v", list, total, err)
	}
	for _, k := range list {
		if err := db.RemoveKnownHash(ctx, k.ID); err != nil {
			t.Fatal(err)
		}
		if err := db.RemoveKnownHash(ctx, k.ID); err != errNotFound {
			t.Fatalf("second remove = %v", err)
		}
	}
	if matches, _ := db.ReportMatches(ctx, id); len(matches) != 1 || matches[0].Kind != "md5" {
		t.Fatalf("after removing the PDQ entry = %+v", matches)
	}
	// A removed entry can be added again.
	if added, err := db.AddKnownHashes(ctx, []KnownHash{{Kind: "pdq", Value: rosePDQ, Category: "test", AddedBy: "x"}}); err != nil || added != 1 {
		t.Fatalf("re-add = %d, %v", added, err)
	}
	// Centre crops: a reported copy far from the listed photo matches through
	// one of the photo's crops, and is marked cropped.
	crop := flipBits(rosePDQ, 120)
	cropped, err := st.CreateReport("7c2e1b8d-aaaa-4bbb-8ccc-dddd0000eeee", "5b1f0a9e-1111-4222-8333-944455556666", "child_safety", "", "[]",
		store.ReportAttachment{MessageIndex: -1, ContentType: "image/jpeg", Size: 10, PDQ: flipBits(crop, 6)})
	if err != nil {
		t.Fatal(err)
	}
	defer db.pool.Exec(ctx, "DELETE FROM reports WHERE id = $1", cropped)
	if m, _ := db.ReportMatches(ctx, cropped); len(m) != 0 {
		t.Fatalf("matched without crops = %+v", m)
	}
	if _, err := db.pool.Exec(ctx, "DELETE FROM known_hashes"); err != nil {
		t.Fatal(err)
	}
	if added, err := db.AddKnownHashes(ctx, []KnownHash{{Kind: "pdq", Value: rosePDQ, Crops: crop + " " + flipBits(rosePDQ, 90), Category: "test", AddedBy: "x"}}); err != nil || added != 1 {
		t.Fatalf("add with crops = %d, %v", added, err)
	}
	if m, err := db.ReportMatches(ctx, cropped); err != nil || len(m) != 1 || m[0].Distance != 6 || !m[0].Cropped {
		t.Fatalf("cropped match = %+v, %v", m, err)
	}
	if m, err := db.ReportMatches(ctx, id); err != nil || len(m) != 1 || m[0].Distance != 10 || m[0].Cropped {
		t.Fatalf("uncropped match = %+v, %v", m, err)
	}
	// The report's side: the photo's crops are compared too.
	both, err := st.CreateReport("7c2e1b8d-aaaa-4bbb-8ccc-dddd0000eeee", "5b1f0a9e-1111-4222-8333-944455556666", "child_safety", "", "[]",
		store.ReportAttachment{MessageIndex: -1, ContentType: "image/jpeg", Size: 10, PDQ: flipBits(rosePDQ, 200), PDQCrops: flipBits(rosePDQ, 100) + " " + flipBits(rosePDQ, 3)})
	if err != nil {
		t.Fatal(err)
	}
	defer db.pool.Exec(ctx, "DELETE FROM reports WHERE id = $1", both)
	if m, err := db.ReportMatches(ctx, both); err != nil || len(m) != 1 || m[0].Distance != 3 || !m[0].Cropped {
		t.Fatalf("report-side crop match = %+v, %v", m, err)
	}
	if list, _, _ := db.KnownHashes(ctx, "", false, 10); len(list) != 1 || list[0].CropCount() != 2 {
		t.Fatalf("list = %+v", list)
	}
	// Crops only on PDQ entries, well formed.
	if _, err := db.pool.Exec(ctx, `INSERT INTO known_hashes (kind, value, crops, category, added_by, added_at) VALUES ('sha256', $1, $1, 'test', 'x', 0)`, strings.Repeat("cd", 32)); err == nil {
		t.Fatal("crops stored on a SHA-256 entry")
	}
	if _, err := db.pool.Exec(ctx, `INSERT INTO known_hashes (kind, value, crops, category, added_by, added_at) VALUES ('pdq', $1, 'zz', 'test', 'x', 0)`, strings.Repeat("cd", 32)); err == nil {
		t.Fatal("malformed crops stored")
	}
	// The table refuses a malformed hash.
	if _, err := db.pool.Exec(ctx, `INSERT INTO known_hashes (kind, value, category, added_by, added_at) VALUES ('md5', $1, 'test', 'x', 0)`, rosePDQ); err == nil {
		t.Fatal("a 64-digit MD5 was stored")
	}
	if _, err := db.pool.Exec(ctx, "DELETE FROM known_hashes"); err != nil {
		t.Fatal(err)
	}
}

// Mail against real Postgres: relayd's store writes it (a Resend id only
// once), the panel lists, counts, threads and marks it, and open mail shows
// in the totals.
func TestDBMail(t *testing.T) {
	dsn := os.Getenv("RELAY_TEST_DSN")
	if dsn == "" {
		t.Skip("set RELAY_TEST_DSN to run Postgres-backed admin tests")
	}
	st, err := store.Open(dsn)
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	ctx := context.Background()
	db, err := OpenDB(ctx, dsn)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	if _, err := db.pool.Exec(ctx, "DELETE FROM mail_messages"); err != nil {
		t.Fatal(err)
	}
	defer db.pool.Exec(ctx, "DELETE FROM mail_messages")
	in := store.MailMessage{ResendID: "r1", Direction: "in", Mailbox: "safety", Address: "safety@relaymsg.app", Peer: "a@tat.example",
		From: "TCAP <a@tat.example>", Subject: "Verify", Body: "hello", Auth: "dmarc=pass",
		Attachments: `[{"id":"f1","filename":"x.pdf","contentType":"application/pdf","size":10}]`, At: 1000}
	id, err := st.InsertMail(ctx, in)
	if err != nil || id == 0 {
		t.Fatalf("insert = %d, %v", id, err)
	}
	if again, err := st.InsertMail(ctx, in); err != nil || again != 0 {
		t.Fatalf("second insert of r1 = %d, %v", again, err)
	}
	if known, err := st.KnownMail(ctx, []string{"r1", "r2"}); err != nil || !known["r1"] || known["r2"] {
		t.Fatalf("known = %v, %v", known, err)
	}
	out := store.MailMessage{ResendID: "s1", Direction: "out", Mailbox: "safety", Address: "safety@relaymsg.app", Peer: "a@tat.example",
		Subject: "Re: Verify", Body: "thanks", ReplyOf: id, SentBy: "owner@example.com", Status: "done", Attachments: "[]", At: 2000}
	if _, err := st.InsertMail(ctx, out); err != nil {
		t.Fatal(err)
	}
	if err := st.MarkMailReplied(ctx, id, 2000); err != nil {
		t.Fatal(err)
	}

	list, err := db.MailList(ctx, "safety", "open", 10)
	if err != nil || len(list) != 1 || list[0].Files[0].Filename != "x.pdf" || list[0].RepliedAt != 2000 {
		t.Fatalf("list = %+v, %v", list, err)
	}
	if counts, err := db.MailCounts(ctx, "open"); err != nil || counts["safety"] != 1 || len(counts) != 1 {
		t.Fatalf("counts = %v, %v", counts, err)
	}
	if tot, err := db.Totals(ctx); err != nil || tot.OpenMail != 1 {
		t.Fatalf("totals = %+v, %v", tot, err)
	}
	thread, err := db.MailThread(ctx, "a@tat.example", 10)
	if err != nil || len(thread) != 2 || thread[0].Direction != "in" || thread[1].SentBy != "owner@example.com" {
		t.Fatalf("thread = %+v, %v", thread, err)
	}
	if err := db.SetMailStatus(ctx, id, "done"); err != nil {
		t.Fatal(err)
	}
	if err := db.SetMailStatus(ctx, thread[1].ID, "open"); err != errNotFound {
		t.Fatalf("a sent message's status changed: %v", err)
	}
	if m, err := db.Mail(ctx, id); err != nil || m.Status != "done" {
		t.Fatalf("mail = %+v, %v", m, err)
	}
	if n, err := st.DeleteMailBefore(ctx, 1500); err != nil || n != 1 {
		t.Fatalf("deleted %d, %v", n, err)
	}
}
