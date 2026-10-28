// Package push sends notifications to iOS devices through APNs, using the
// user's own token-based (.p8) key.
package push

import (
	"bytes"
	"crypto/ecdsa"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"math/big"
	"net/http"
	"os"
	"sync"
	"time"

	"remotecl/server/internal/api"
	"remotecl/server/internal/config"
	"remotecl/server/internal/store"
)

type APNs struct {
	cfg    config.APNs
	key    *ecdsa.PrivateKey
	client *http.Client

	mu    sync.Mutex
	jwt   string
	jwtAt time.Time

	// endpoint replaces Apple's hosts in tests.
	endpoint string
}

// New returns nil, without error, when APNs is not configured.
func New(cfg config.APNs) (*APNs, error) {
	if !cfg.Enabled() {
		return nil, nil
	}
	b, err := os.ReadFile(cfg.KeyPath)
	if err != nil {
		return nil, err
	}
	block, _ := pem.Decode(b)
	if block == nil {
		return nil, errors.New("apns: key file is not PEM")
	}
	k, err := x509.ParsePKCS8PrivateKey(block.Bytes)
	if err != nil {
		return nil, fmt.Errorf("apns: %w", err)
	}
	ek, ok := k.(*ecdsa.PrivateKey)
	if !ok {
		return nil, errors.New("apns: key is not an EC key")
	}
	// net/http negotiates HTTP/2 with APNs on its own.
	return &APNs{cfg: cfg, key: ek, client: &http.Client{Timeout: 15 * time.Second}}, nil
}

func (a *APNs) Enabled() bool { return a != nil }

// token returns the provider JWT, which APNs wants refreshed at most every
// 20 minutes and at least every hour.
func (a *APNs) token() (string, error) {
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.jwt != "" && time.Since(a.jwtAt) < 40*time.Minute {
		return a.jwt, nil
	}
	enc := base64.RawURLEncoding
	h, _ := json.Marshal(map[string]string{"alg": "ES256", "kid": a.cfg.KeyID})
	now := time.Now()
	c, _ := json.Marshal(map[string]any{"iss": a.cfg.TeamID, "iat": now.Unix()})
	signing := enc.EncodeToString(h) + "." + enc.EncodeToString(c)
	sum := sha256.Sum256([]byte(signing))
	r, s, err := ecdsa.Sign(rand.Reader, a.key, sum[:])
	if err != nil {
		return "", err
	}
	sig := append(pad32(r), pad32(s)...)
	a.jwt, a.jwtAt = signing+"."+enc.EncodeToString(sig), now
	return a.jwt, nil
}

func pad32(n *big.Int) []byte {
	b := n.Bytes()
	out := make([]byte, 32)
	copy(out[32-len(b):], b)
	return out
}

func (a *APNs) Send(d store.Device, sessionID, title, body string) error {
	tok, err := a.token()
	if err != nil {
		return err
	}
	host := "https://api.push.apple.com"
	if a.cfg.Sandbox || d.APNsSandbox {
		host = "https://api.sandbox.push.apple.com"
	}
	if a.endpoint != "" {
		host = a.endpoint
	}
	payload, _ := json.Marshal(map[string]any{
		"aps": map[string]any{
			"alert":     map[string]string{"title": title, "body": body},
			"sound":     "default",
			"thread-id": sessionID,
		},
		"sessionId": sessionID,
	})
	req, err := http.NewRequest("POST", host+"/3/device/"+d.APNsToken, bytes.NewReader(payload))
	if err != nil {
		return err
	}
	req.Header.Set("authorization", "bearer "+tok)
	req.Header.Set("apns-topic", a.cfg.BundleID)
	req.Header.Set("apns-push-type", "alert")
	req.Header.Set("apns-collapse-id", sessionID[:min(len(sessionID), 64)])
	resp, err := a.client.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode == http.StatusOK {
		return nil
	}
	b, _ := io.ReadAll(io.LimitReader(resp.Body, 4096))
	var e struct {
		Reason string `json:"reason"`
	}
	_ = json.Unmarshal(b, &e)
	if resp.StatusCode == http.StatusGone || e.Reason == "BadDeviceToken" || e.Reason == "Unregistered" {
		return fmt.Errorf("%w: %s", api.ErrPushTokenGone, e.Reason)
	}
	return fmt.Errorf("apns: %s %s", resp.Status, e.Reason)
}
