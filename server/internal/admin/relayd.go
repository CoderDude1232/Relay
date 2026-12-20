package admin

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"time"

	"github.com/relayapp/relay-server/internal/api"
)

// StatusSource reports relayd's live numbers.
type StatusSource interface {
	Status(ctx context.Context) (*api.AdminStatus, error)
}

// AccountActions carries out account actions in relayd: action is one of
// "suspend", "unsuspend", "delete" or "ban". The note says how a ban went.
// errNotFound when relayd has no such account.
type AccountActions interface {
	// rule is the report reason shown to the person ("" = none).
	AccountAction(ctx context.Context, accountID, action, rule string) (note string, err error)
	// BlockDevices blocks some of an account's devices, leaving the account.
	BlockDevices(ctx context.Context, accountID string, devices []uint32, rule string) (note string, err error)
	// UnblockDevices undoes a block.
	UnblockDevices(ctx context.Context, accountID string, devices []uint32) (note string, err error)
	// AppealAction approves or declines a banned iPhone's appeal.
	AppealAction(ctx context.Context, appealID, action string) (note string, err error)
}

// SocketStatus asks relayd over its admin socket (relayd -admin-socket).
type SocketStatus struct{ client *http.Client }

func NewSocketStatus(path string) *SocketStatus {
	return &SocketStatus{client: &http.Client{
		Timeout: 3 * time.Second,
		Transport: &http.Transport{
			DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
				var d net.Dialer
				return d.DialContext(ctx, "unix", path)
			},
		},
	}}
}

func (s *SocketStatus) Status(ctx context.Context) (*api.AdminStatus, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, "http://relayd/status", nil)
	if err != nil {
		return nil, err
	}
	resp, err := s.client.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("relayd status: %s", resp.Status)
	}
	var st api.AdminStatus
	if err := json.NewDecoder(io.LimitReader(resp.Body, 1<<16)).Decode(&st); err != nil {
		return nil, err
	}
	return &st, nil
}

// BlockDevices asks relayd to block some of an account's devices.
func (s *SocketStatus) BlockDevices(ctx context.Context, accountID string, devices []uint32, rule string) (string, error) {
	status, body, err := s.devicesCall(ctx, accountID, "block-devices", devices, rule)
	if err != nil {
		return "", err
	}
	switch status {
	case http.StatusOK:
		var res api.DeviceBlockResult
		if err := json.Unmarshal(body, &res); err != nil {
			return "", fmt.Errorf("relayd block-devices: %w", err)
		}
		return blockNote(res), nil
	case http.StatusNotFound:
		return "", errNotFound
	default:
		return "", fmt.Errorf("relayd block-devices: %d", status)
	}
}

// UnblockDevices asks relayd to undo a block.
func (s *SocketStatus) UnblockDevices(ctx context.Context, accountID string, devices []uint32) (string, error) {
	status, body, err := s.devicesCall(ctx, accountID, "unblock-devices", devices, "")
	if err != nil {
		return "", err
	}
	switch status {
	case http.StatusOK:
		var res api.DeviceUnblockResult
		if err := json.Unmarshal(body, &res); err != nil {
			return "", fmt.Errorf("relayd unblock-devices: %w", err)
		}
		note := fmt.Sprintf("%d unblocked", res.Cleared)
		if res.Unconfirmed > 0 {
			note += fmt.Sprintf(", %d let back in but Apple's mark couldn't be cleared (the phone can ask for a review)", res.Unconfirmed)
		}
		return note, nil
	case http.StatusNotFound:
		return "", errNotFound
	default:
		return "", fmt.Errorf("relayd unblock-devices: %d", status)
	}
}

func (s *SocketStatus) devicesCall(ctx context.Context, accountID, op string, devices []uint32, rule string) (int, []byte, error) {
	ctx, cancel := context.WithTimeout(ctx, 20*time.Second)
	defer cancel()
	payload, _ := json.Marshal(map[string]any{"devices": devices, "rule": rule})
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, "http://relayd/accounts/"+url.PathEscape(accountID)+"/"+op, bytes.NewReader(payload))
	if err != nil {
		return 0, nil, err
	}
	req.Header.Set("Content-Type", "application/json")
	client := *s.client
	client.Timeout = 0
	resp, err := client.Do(req)
	if err != nil {
		return 0, nil, err
	}
	defer resp.Body.Close()
	body, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<12))
	return resp.StatusCode, body, nil
}

// AppealAction asks relayd to approve or decline an appeal.
func (s *SocketStatus) AppealAction(ctx context.Context, appealID, action string) (string, error) {
	ctx, cancel := context.WithTimeout(ctx, 20*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, "http://relayd/appeals/"+url.PathEscape(appealID)+"/"+action, nil)
	if err != nil {
		return "", err
	}
	client := *s.client
	client.Timeout = 0
	resp, err := client.Do(req)
	if err != nil {
		return "", err
	}
	defer resp.Body.Close()
	body, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<12))
	switch resp.StatusCode {
	case http.StatusOK:
		var res api.AppealResult
		if err := json.Unmarshal(body, &res); err != nil {
			return "", fmt.Errorf("relayd %s: %w", action, err)
		}
		return appealNote(action, res), nil
	case http.StatusNotFound:
		return "", errNotFound
	case http.StatusConflict:
		return "", errAlreadyDecided
	default:
		return "", fmt.Errorf("relayd %s: %s", action, resp.Status)
	}
}

var errAlreadyDecided = errors.New("already decided")

func appealNote(action string, res api.AppealResult) string {
	switch {
	case action != "approve":
		return "declined; the phone stays blocked"
	case res.Cleared:
		return "approved; the phone is unblocked"
	default:
		return "approved; the phone is unblocked when it next checks"
	}
}

func blockNote(res api.DeviceBlockResult) string {
	note := fmt.Sprintf("%d marked with Apple", res.Marked)
	if res.Pending > 0 {
		note += fmt.Sprintf(", %d refused now and marked when it next connects", res.Pending)
	}
	return note
}

func banNote(res api.BanResult) string {
	switch {
	case res.Deleted:
		return "every device marked; account deleted"
	case res.Pending == 1:
		return "1 device not marked yet; deleted once it is"
	default:
		return fmt.Sprintf("%d devices not marked yet; deleted once they are", res.Pending)
	}
}

// AccountAction asks relayd to suspend, unsuspend or delete an account.
// Deleting can take a while (history blobs), so it gets a longer timeout.
func (s *SocketStatus) AccountAction(ctx context.Context, accountID, action, rule string) (string, error) {
	ctx, cancel := context.WithTimeout(ctx, 20*time.Second)
	defer cancel()
	payload, _ := json.Marshal(map[string]string{"rule": rule})
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, "http://relayd/accounts/"+url.PathEscape(accountID)+"/"+action, bytes.NewReader(payload))
	if err != nil {
		return "", err
	}
	req.Header.Set("Content-Type", "application/json")
	client := *s.client
	client.Timeout = 0 // the context bounds it
	resp, err := client.Do(req)
	if err != nil {
		return "", err
	}
	defer resp.Body.Close()
	body, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<12))
	switch resp.StatusCode {
	case http.StatusNoContent:
		return "", nil
	case http.StatusOK:
		if action == "suspend" { // a child-safety or terrorism rule blocks its devices too
			var res api.DeviceBlockResult
			if err := json.Unmarshal(body, &res); err != nil {
				return "", fmt.Errorf("relayd %s: %w", action, err)
			}
			return "devices blocked: " + blockNote(res), nil
		}
		var res api.BanResult // a ban
		if err := json.Unmarshal(body, &res); err != nil {
			return "", fmt.Errorf("relayd %s: %w", action, err)
		}
		return banNote(res), nil
	case http.StatusNotFound:
		return "", errNotFound
	default:
		return "", fmt.Errorf("relayd %s: %s", action, resp.Status)
	}
}

// mailCall posts to a mail route on the admin socket.
func (s *SocketStatus) mailCall(ctx context.Context, path string, payload any, timeout time.Duration) (int, []byte, error) {
	ctx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()
	var body io.Reader
	if payload != nil {
		b, _ := json.Marshal(payload)
		body = bytes.NewReader(b)
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, "http://relayd"+path, body)
	if err != nil {
		return 0, nil, err
	}
	req.Header.Set("Content-Type", "application/json")
	client := *s.client
	client.Timeout = 0
	resp, err := client.Do(req)
	if err != nil {
		return 0, nil, err
	}
	defer resp.Body.Close()
	data, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<14))
	return resp.StatusCode, data, nil
}

// SyncMail asks relayd to check Resend for new mail now.
func (s *SocketStatus) SyncMail(ctx context.Context) (int, error) {
	status, body, err := s.mailCall(ctx, "/mail/sync", nil, 2*time.Minute)
	if err != nil {
		return 0, err
	}
	if status != http.StatusOK {
		return 0, fmt.Errorf("relayd mail sync: %d", status)
	}
	var res api.MailSyncResult
	if err := json.Unmarshal(body, &res); err != nil {
		return 0, err
	}
	return res.New, nil
}

// ReplyMail asks relayd to send a reply to received message id.
func (s *SocketStatus) ReplyMail(ctx context.Context, id int64, text, by string) (string, error) {
	status, body, err := s.mailCall(ctx, fmt.Sprintf("/mail/%d/reply", id), map[string]string{"body": text, "by": by}, 30*time.Second)
	if err != nil {
		return "", err
	}
	switch status {
	case http.StatusOK:
		var res api.MailReplyResult
		if err := json.Unmarshal(body, &res); err != nil {
			return "", err
		}
		return res.To, nil
	case http.StatusNotFound:
		return "", errNotFound
	default:
		return "", fmt.Errorf("relayd mail reply: %d", status)
	}
}

// MailFile asks relayd for a fresh link to a received file.
func (s *SocketStatus) MailFile(ctx context.Context, id int64, file string) (*api.MailFile, error) {
	status, body, err := s.mailCall(ctx, fmt.Sprintf("/mail/%d/files/%s", id, url.PathEscape(file)), nil, 30*time.Second)
	if err != nil {
		return nil, err
	}
	switch status {
	case http.StatusOK:
		var f api.MailFile
		if err := json.Unmarshal(body, &f); err != nil {
			return nil, err
		}
		return &f, nil
	case http.StatusNotFound:
		return nil, errNotFound
	default:
		return nil, fmt.Errorf("relayd mail file: %d", status)
	}
}

// UpdateReporter asks relayd to send a report's reporter an update.
func (s *SocketStatus) UpdateReporter(ctx context.Context, reportID, status string) error {
	ctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	payload, _ := json.Marshal(map[string]string{"status": status})
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, "http://relayd/reports/"+url.PathEscape(reportID)+"/update", bytes.NewReader(payload))
	if err != nil {
		return err
	}
	req.Header.Set("Content-Type", "application/json")
	resp, err := s.client.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	switch resp.StatusCode {
	case http.StatusNoContent:
		return nil
	case http.StatusNotFound:
		return errNotFound
	case http.StatusConflict:
		return errAnonymous
	default:
		return fmt.Errorf("relayd report update: %s", resp.Status)
	}
}
