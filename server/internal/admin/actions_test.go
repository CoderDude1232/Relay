package admin

import (
	"net/http"
	"strings"
	"testing"
)

// signedInWithKey is signedInWithReport that also returns the passkey.
func signedInWithKey(t *testing.T) (*harness, *browser, *softKey) {
	h := newHarness(t)
	h.addReport()
	b := h.browser(admin1)
	key := newSoftKey(t, testOrigin, "localhost")
	b.enroll(key, h.enrollToken(admin1, "Owner key"))
	if b.signIn(key) != http.StatusOK {
		t.Fatal("sign-in failed")
	}
	return h, b, key
}

// act runs one account action: begin, the passkey tap, finish.
func (b *browser) act(key *softKey, action, reason, csrf string) (int, map[string]any) {
	b.h.t.Helper()
	base := "/reports/" + reportID + "/action/"
	status, options := b.postJSON(base+"begin", map[string]string{"action": action, "reason": reason, "csrf": csrf})
	if status != http.StatusOK {
		return status, options
	}
	return b.postJSON(base+"finish", key.get(options))
}

const reportedID = "5b1f0a9e-1111-4222-8333-944455556666"

func TestSuspendNeedsReasonCSRFAndPasskey(t *testing.T) {
	h, b, key := signedInWithKey(t)
	csrf := b.csrf("/reports/" + reportID)
	if status, _ := b.act(key, "suspend", "spam", "wrong"); status != http.StatusForbidden {
		t.Fatalf("bad csrf = %d, want 403", status)
	}
	if status, _ := b.act(key, "suspend", "   ", csrf); status != http.StatusBadRequest {
		t.Fatalf("no reason = %d, want 400", status)
	}
	if status, _ := b.act(key, "unsuspend", "x", csrf); status != http.StatusConflict {
		t.Fatalf("unsuspend an active account = %d, want 409", status)
	}
	if status, _ := b.act(key, "wipe", "x", csrf); status != http.StatusConflict {
		t.Fatalf("unknown action = %d, want 409", status)
	}
	// Another key can't authorize it.
	stranger := newSoftKey(t, testOrigin, "localhost")
	if status, _ := b.act(stranger, "suspend", "spam", csrf); status != http.StatusUnauthorized {
		t.Fatalf("stranger's passkey = %d, want 401", status)
	}
	if len(h.accounts.calls) != 0 {
		t.Fatalf("relayd was asked: %v", h.accounts.calls)
	}

	if status, body := b.act(key, "suspend", "repeated spam", csrf); status != http.StatusOK {
		t.Fatalf("suspend = %d %v", status, body)
	}
	if len(h.accounts.calls) != 1 || h.accounts.calls[0] != "suspend "+reportedID {
		t.Fatalf("relayd calls = %v", h.accounts.calls)
	}
	// The person is told the report's reason, not the admin's note.
	if len(h.accounts.rules) != 1 || h.accounts.rules[0] != "harassment" {
		t.Fatalf("rules sent = %v", h.accounts.rules)
	}
	last := h.store.audit[len(h.store.audit)-1]
	if last.Action != ActionAccountSuspended || last.Target != reportedID ||
		!strings.Contains(last.Detail, "repeated spam") || !strings.Contains(last.Detail, "Owner key") {
		t.Fatalf("audit = %+v", last)
	}
	_, page := b.do(http.MethodGet, "/reports/"+reportID, nil, "")
	if !strings.Contains(page, `pill warn">Suspended`) || !strings.Contains(page, `data-action="unsuspend"`) {
		t.Fatal("the report page doesn't show the suspension")
	}
	if status, _ := b.act(key, "unsuspend", "appeal accepted", csrf); status != http.StatusOK {
		t.Fatalf("unsuspend = %d", status)
	}
}

// One tap authorizes one action: the finish can't be replayed.
func TestActionTapIsSingleUse(t *testing.T) {
	h, b, key := signedInWithKey(t)
	csrf := b.csrf("/reports/" + reportID)
	base := "/reports/" + reportID + "/action/"
	_, options := b.postJSON(base+"begin", map[string]string{"action": "suspend", "reason": "spam", "csrf": csrf})
	answer := key.get(options)
	if status, _ := b.postJSON(base+"finish", answer); status != http.StatusOK {
		t.Fatalf("finish = %d", status)
	}
	if status, _ := b.postJSON(base+"finish", answer); status == http.StatusOK {
		t.Fatal("the same tap worked twice")
	}
	if len(h.accounts.calls) != 1 {
		t.Fatalf("relayd calls = %v", h.accounts.calls)
	}
}

func TestDeleteAccountAction(t *testing.T) {
	h, b, key := signedInWithKey(t)
	csrf := b.csrf("/reports/" + reportID)
	if status, _ := b.act(key, "delete", "child safety", csrf); status != http.StatusOK {
		t.Fatalf("delete = %d", status)
	}
	if h.store.audit[len(h.store.audit)-1].Action != ActionAccountDeleted {
		t.Fatal("delete not audited")
	}
	_, page := b.do(http.MethodGet, "/reports/"+reportID, nil, "")
	if !strings.Contains(page, "no longer exists") || strings.Contains(page, `data-action=`) {
		t.Fatal("a deleted account still offers actions")
	}
	if status, _ := b.act(key, "suspend", "x", csrf); status != http.StatusConflict {
		t.Fatalf("acting on a deleted account = %d, want 409", status)
	}
}

func TestNoActionWithoutAudit(t *testing.T) {
	h, b, key := signedInWithKey(t)
	csrf := b.csrf("/reports/" + reportID)
	base := "/reports/" + reportID + "/action/"
	_, options := b.postJSON(base+"begin", map[string]string{"action": "delete", "reason": "spam", "csrf": csrf})
	h.store.mu.Lock()
	h.store.failAudit = true
	h.store.mu.Unlock()
	if status, _ := b.postJSON(base+"finish", key.get(options)); status == http.StatusOK {
		t.Fatal("action done without an audit entry")
	}
	if len(h.accounts.calls) != 0 {
		t.Fatalf("relayd was asked without an audit entry: %v", h.accounts.calls)
	}
}

func TestRelaydFailureIsAudited(t *testing.T) {
	h, b, key := signedInWithKey(t)
	h.accounts.fail = true
	csrf := b.csrf("/reports/" + reportID)
	if status, _ := b.act(key, "suspend", "spam", csrf); status != http.StatusBadGateway {
		t.Fatalf("suspend with relayd down = %d, want 502", status)
	}
	actions := h.store.actions()
	if actions[len(actions)-2] != ActionAccountSuspended || actions[len(actions)-1] != ActionAccountFailed {
		t.Fatalf("audit = %v", actions[len(actions)-2:])
	}
}

func TestActionsNeedASession(t *testing.T) {
	h := newHarness(t)
	h.addReport()
	b := h.browser(admin1)
	if status, _ := b.postJSON("/reports/"+reportID+"/action/begin", map[string]string{"action": "delete", "reason": "x"}); status != http.StatusUnauthorized {
		t.Fatalf("begin without a session = %d, want 401", status)
	}
}

func TestBanAction(t *testing.T) {
	h, b, key := signedInWithKey(t)
	csrf := b.csrf("/reports/" + reportID)
	status, body := b.act(key, "ban", "child safety", csrf)
	if status != http.StatusOK || !strings.Contains(body["note"].(string), "not marked yet") {
		t.Fatalf("ban = %d %v", status, body)
	}
	actions := h.store.actions()
	if actions[len(actions)-2] != ActionAccountBanned || actions[len(actions)-1] != ActionAccountBanResult {
		t.Fatalf("audit = %v", actions[len(actions)-2:])
	}
	_, page := b.do(http.MethodGet, "/reports/"+reportID, nil, "")
	if !strings.Contains(page, `pill bad">Being banned`) || !strings.Contains(page, `data-action="delete"`) || strings.Contains(page, `data-action="ban"`) {
		t.Fatal("the report page doesn't show the ban in progress")
	}
	if status, _ := b.act(key, "ban", "again", csrf); status != http.StatusConflict {
		t.Fatalf("second ban = %d, want 409", status)
	}
	if status, _ := b.act(key, "delete", "stop waiting", csrf); status != http.StatusOK {
		t.Fatalf("delete now = %d", status)
	}
}

func TestBlockDevices(t *testing.T) {
	h, b, key := signedInWithKey(t)
	h.store.mu.Lock()
	h.store.devices = map[string][]ReportDevice{reportedID: {
		{DeviceID: 1, AddedAt: 1, TokenAt: 2},
		{DeviceID: 2, AddedAt: 1},
		{DeviceID: 3, AddedAt: 1, Marked: true},
	}}
	h.store.mu.Unlock()
	_, page := b.do(http.MethodGet, "/reports/"+reportID, nil, "")
	if !strings.Contains(page, `data-action="block_devices" data-devices="1"`) || !strings.Contains(page, `data-action="block_devices" data-devices="2"`) ||
		!strings.Contains(page, `data-action="unblock_devices" data-devices="3"`) {
		t.Fatal("devices 1 and 2 should offer Block and device 3 Unblock")
	}
	csrf := b.csrf("/reports/" + reportID)
	base := "/reports/" + reportID + "/action/"
	begin := func(devices []uint32) (int, map[string]any) {
		return b.postJSON(base+"begin", map[string]any{"action": "block_devices", "reason": "ban evasion", "csrf": csrf, "devices": devices})
	}
	if status, _ := begin(nil); status != http.StatusBadRequest {
		t.Fatalf("no devices = %d", status)
	}
	if status, _ := begin([]uint32{3}); status != http.StatusConflict {
		t.Fatalf("already blocked = %d", status)
	}
	if status, _ := begin([]uint32{9}); status != http.StatusConflict {
		t.Fatalf("another account's device = %d", status)
	}
	status, options := begin([]uint32{2, 2})
	if status != http.StatusOK {
		t.Fatalf("begin = %d %v", status, options)
	}
	if status, body := b.postJSON(base+"finish", key.get(options)); status != http.StatusOK {
		t.Fatalf("finish = %d %v", status, body)
	}
	if len(h.accounts.calls) != 1 || h.accounts.calls[0] != "block_devices "+reportedID+" [2]" {
		t.Fatalf("relayd calls = %v", h.accounts.calls)
	}
	actions := h.store.actions()
	if actions[len(actions)-2] != ActionDevicesBlocked {
		t.Fatalf("audit = %v", actions[len(actions)-2:])
	}
	_, page = b.do(http.MethodGet, "/reports/"+reportID, nil, "")
	if !strings.Contains(page, `data-action="unblock_devices" data-devices="2"`) || !strings.Contains(page, `pill good">Active`) {
		t.Fatal("device 2 should be blocked and the account still active")
	}

	// And unblocked again.
	status, options = b.postJSON(base+"begin", map[string]any{"action": "unblock_devices", "reason": "mistake", "csrf": csrf, "devices": []uint32{2}})
	if status != http.StatusOK {
		t.Fatalf("unblock begin = %d %v", status, options)
	}
	if status, body := b.postJSON(base+"finish", key.get(options)); status != http.StatusOK {
		t.Fatalf("unblock finish = %d %v", status, body)
	}
	if last := h.accounts.calls[len(h.accounts.calls)-1]; last != "unblock_devices "+reportedID+" [2]" {
		t.Fatalf("relayd call = %v", last)
	}
	if status, _ := b.postJSON(base+"begin", map[string]any{"action": "unblock_devices", "reason": "x", "csrf": csrf, "devices": []uint32{1}}); status != http.StatusConflict {
		t.Fatalf("unblocking an active device = %d", status)
	}
}

// Child-safety and terrorism reports offer Ban, not a plain Delete, except
// "Delete now" on a ban already under way.
func TestBanOnlyReasonsHideDelete(t *testing.T) {
	for _, reason := range []string{"child_safety", "terrorism"} {
		rep := &Report{Reason: reason, ReportedAccount: "a", ReportedUsername: "u"}
		if actionAllowed(rep, "delete") {
			t.Errorf("%s: delete offered", reason)
		}
		if !actionAllowed(rep, "ban") || !actionAllowed(rep, "suspend") {
			t.Errorf("%s: ban or suspend not offered", reason)
		}
		rep.ReportedBanPendingAt = 1
		if !actionAllowed(rep, "delete") {
			t.Errorf("%s: delete now not offered during a ban", reason)
		}
	}
	if !actionAllowed(&Report{Reason: "spam", ReportedAccount: "a", ReportedUsername: "u"}, "delete") {
		t.Error("spam: delete not offered")
	}
}
