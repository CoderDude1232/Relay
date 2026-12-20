package inbox

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"time"
)

// strList reads a JSON string, list of strings or null as a list.
type strList []string

func (l *strList) UnmarshalJSON(b []byte) error {
	var one string
	if json.Unmarshal(b, &one) == nil {
		if one != "" {
			*l = []string{one}
		}
		return nil
	}
	var many []string
	if err := json.Unmarshal(b, &many); err != nil {
		return err
	}
	*l = many
	return nil
}

// Attachment is a received file's description (and, from the attachments
// call, a link to it that works for about an hour).
type Attachment struct {
	ID          string `json:"id"`
	Filename    string `json:"filename"`
	ContentType string `json:"content_type"`
	Size        int64  `json:"size"`
	DownloadURL string `json:"download_url,omitempty"`
}

// Received is a received email as Resend returns it.
type Received struct {
	ID          string            `json:"id"`
	From        string            `json:"from"`
	To          strList           `json:"to"`
	Cc          strList           `json:"cc"`
	ReplyTo     strList           `json:"reply_to"`
	ReceivedFor strList           `json:"received_for"`
	Subject     string            `json:"subject"`
	HTML        string            `json:"html"`
	Text        string            `json:"text"`
	MessageID   string            `json:"message_id"`
	CreatedAt   string            `json:"created_at"`
	Headers     map[string]any    `json:"headers"`
	Auth        map[string]string `json:"authentication"`
	Attachments []Attachment      `json:"attachments"`
}

// Outgoing is a plain-text email to send.
type Outgoing struct {
	From    string
	To      string
	Subject string
	Text    string
	Headers map[string]string
}

// Resend is the part of Resend's API the inbox uses.
type Resend interface {
	// List returns received emails newest first, from after the id given
	// ("" = the newest), and whether there are more.
	List(ctx context.Context, after string) ([]Received, bool, error)
	Get(ctx context.Context, id string) (*Received, error)
	Attachments(ctx context.Context, id string) ([]Attachment, error)
	Send(ctx context.Context, m Outgoing) (id string, err error)
}

// ResendAPI calls api.resend.com.
type ResendAPI struct {
	key    string
	base   string
	client *http.Client
}

func NewResendAPI(key string) *ResendAPI {
	return &ResendAPI{key: key, base: "https://api.resend.com", client: &http.Client{Timeout: 20 * time.Second}}
}

func (r *ResendAPI) call(ctx context.Context, method, path string, body any, out any) error {
	var rd io.Reader
	if body != nil {
		b, err := json.Marshal(body)
		if err != nil {
			return err
		}
		rd = bytes.NewReader(b)
	}
	req, err := http.NewRequestWithContext(ctx, method, r.base+path, rd)
	if err != nil {
		return err
	}
	req.Header.Set("Authorization", "Bearer "+r.key)
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	resp, err := r.client.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	data, err := io.ReadAll(io.LimitReader(resp.Body, 8<<20))
	if err != nil {
		return err
	}
	if resp.StatusCode/100 != 2 {
		// The body can echo addresses; keep only the status.
		return fmt.Errorf("resend %s %s: HTTP %d", method, path, resp.StatusCode)
	}
	return json.Unmarshal(data, out)
}

func (r *ResendAPI) List(ctx context.Context, after string) ([]Received, bool, error) {
	q := url.Values{"limit": {"100"}}
	if after != "" {
		q.Set("after", after)
	}
	var out struct {
		Data    []Received `json:"data"`
		HasMore bool       `json:"has_more"`
	}
	err := r.call(ctx, http.MethodGet, "/emails/receiving?"+q.Encode(), nil, &out)
	return out.Data, out.HasMore, err
}

func (r *ResendAPI) Get(ctx context.Context, id string) (*Received, error) {
	var out Received
	if err := r.call(ctx, http.MethodGet, "/emails/receiving/"+url.PathEscape(id)+"?html_format=cid", nil, &out); err != nil {
		return nil, err
	}
	return &out, nil
}

func (r *ResendAPI) Attachments(ctx context.Context, id string) ([]Attachment, error) {
	var out struct {
		Data []Attachment `json:"data"`
	}
	err := r.call(ctx, http.MethodGet, "/emails/receiving/"+url.PathEscape(id)+"/attachments?limit=100", nil, &out)
	return out.Data, err
}

func (r *ResendAPI) Send(ctx context.Context, m Outgoing) (string, error) {
	body := map[string]any{"from": m.From, "to": []string{m.To}, "subject": m.Subject, "text": m.Text}
	if len(m.Headers) > 0 {
		body["headers"] = m.Headers
	}
	var out struct {
		ID string `json:"id"`
	}
	err := r.call(ctx, http.MethodPost, "/emails", body, &out)
	return out.ID, err
}
