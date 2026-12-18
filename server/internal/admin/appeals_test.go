package admin

import (
	"net/http"
	"strings"
	"testing"
	"time"
)

const appealID = "9a7b5c3d-1e2f-4a5b-8c6d-7e8f90a1b2c3"

func (h *harness) addAppeal() {
	h.store.mu.Lock()
	defer h.store.mu.Unlock()
	h.store.appeals = append(h.store.appeals, Appeal{ID: appealID, Status: AppealOpen,
		CreatedAt: time.Now().UnixMilli(), Message: "<i>bought it on eBay</i>", BanMonth: "2026-06"})
}

func TestAppealApprove(t *testing.T) {
	h, b, key := signedInWithKey(t)
	h.addAppeal()
	_, page := b.do(http.MethodGet, "/appeals", nil, "")
	if !strings.Contains(page, "&lt;i&gt;bought it on eBay&lt;/i&gt;") || !strings.Contains(page, "2026-06") {
		t.Fatal("the appeal isn't listed, or its message isn't escaped")
	}
	if !strings.Contains(page, `Reports <span class="badge">1</span>`) || !strings.Contains(page, `Appeals <span class="badge">2</span>`) {
		t.Fatal("the nav doesn't show the open counts")
	}
	csrf := b.csrf("/appeals")
	base := "/appeals/" + appealID + "/action/"
	if status, _ := b.postJSON(base+"begin", map[string]string{"action": "approve", "reason": "", "csrf": csrf}); status != http.StatusBadRequest {
		t.Fatalf("no reason = %d", status)
	}
	// A tap for a report action can't be spent on an appeal.
	_, options := b.postJSON("/reports/"+reportID+"/action/begin", map[string]string{"action": "suspend", "reason": "x", "csrf": csrf})
	if status, _ := b.postJSON(base+"finish", key.get(options)); status == http.StatusOK {
		t.Fatal("a report tap approved an appeal")
	}
	_, options = b.postJSON(base+"begin", map[string]string{"action": "approve", "reason": "receipt shown", "csrf": csrf})
	if status, body := b.postJSON(base+"finish", key.get(options)); status != http.StatusOK {
		t.Fatalf("approve = %d %v", status, body)
	}
	actions := h.store.actions()
	if actions[len(actions)-2] != ActionAppealApproved || actions[len(actions)-1] != ActionAppealResult {
		t.Fatalf("audit = %v", actions[len(actions)-2:])
	}
	if status, _ := b.postJSON(base+"begin", map[string]string{"action": "decline", "reason": "x", "csrf": csrf}); status != http.StatusConflict {
		t.Fatalf("deciding twice = %d", status)
	}
	if len(h.accounts.calls) != 1 || h.accounts.calls[0] != "approve "+appealID {
		t.Fatalf("relayd calls = %v", h.accounts.calls)
	}
}

func TestAppealNeedsAudit(t *testing.T) {
	h, b, key := signedInWithKey(t)
	h.addAppeal()
	csrf := b.csrf("/appeals")
	base := "/appeals/" + appealID + "/action/"
	_, options := b.postJSON(base+"begin", map[string]string{"action": "approve", "reason": "x", "csrf": csrf})
	h.store.mu.Lock()
	h.store.failAudit = true
	h.store.mu.Unlock()
	if status, _ := b.postJSON(base+"finish", key.get(options)); status == http.StatusOK {
		t.Fatal("approved without an audit entry")
	}
	if len(h.accounts.calls) != 0 {
		t.Fatalf("relayd was asked: %v", h.accounts.calls)
	}
}
