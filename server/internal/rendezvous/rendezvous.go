// Package rendezvous publishes the server's current public URL to a small
// Cloudflare Worker (see rendezvous/ at the repository root), so clients
// can find the server again after a quick tunnel comes back on a new URL.
//
// The record needs no signature: a client only trusts a URL once the
// Noise handshake there proves it holds the server's key. The write secret
// only stops others from overwriting the record.
package rendezvous

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"strings"
	"time"
)

type Record struct {
	URL       string `json:"url"`
	UpdatedAt int64  `json:"updatedAt"`
}

var httpClient = &http.Client{Timeout: 15 * time.Second}

func endpoint(base, serverID string) string {
	return strings.TrimRight(base, "/") + "/v1/servers/" + serverID
}

// Publish stores url as serverID's current address.
func Publish(ctx context.Context, base, serverID, secret, url string) error {
	b, _ := json.Marshal(Record{URL: url, UpdatedAt: time.Now().Unix()})
	req, err := http.NewRequestWithContext(ctx, http.MethodPut, endpoint(base, serverID), bytes.NewReader(b))
	if err != nil {
		return err
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Authorization", "Bearer "+secret)
	resp, err := httpClient.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode/100 != 2 {
		msg, _ := io.ReadAll(io.LimitReader(resp.Body, 512))
		return fmt.Errorf("rendezvous: %s: %s", resp.Status, strings.TrimSpace(string(msg)))
	}
	return nil
}

// Lookup fetches serverID's current address.
func Lookup(ctx context.Context, base, serverID string) (Record, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, endpoint(base, serverID), nil)
	if err != nil {
		return Record{}, err
	}
	resp, err := httpClient.Do(req)
	if err != nil {
		return Record{}, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return Record{}, fmt.Errorf("rendezvous: %s", resp.Status)
	}
	var r Record
	err = json.NewDecoder(io.LimitReader(resp.Body, 4096)).Decode(&r)
	return r, err
}
