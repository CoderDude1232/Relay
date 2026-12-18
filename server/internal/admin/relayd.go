package admin

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"time"

	"github.com/relayapp/relay-server/internal/api"
)

// StatusSource reports relayd's live numbers.
type StatusSource interface {
	Status(ctx context.Context) (*api.AdminStatus, error)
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
