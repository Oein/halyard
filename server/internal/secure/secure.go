// Package secure authenticates and encrypts client connections end to end.
//
// A tunnel provider such as Cloudflare terminates TLS, so TLS alone would
// let it read every prompt and file. Instead, each WebSocket carries a
// Noise_IK_25519_ChaChaPoly_SHA256 session: the client knows the server's
// static key from pairing, the server knows each paired device's static
// key, and neither talks to anyone else.
package secure

import (
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base32"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"net/url"
	"os"
	"strings"
	"sync"
	"time"

	"github.com/flynn/noise"

	"remotecl/server/internal/config"
)

// Prologue binds the handshake to this protocol; both sides must use it.
const Prologue = "remote-cl/noise/1"

var Suite = noise.NewCipherSuite(noise.DH25519, noise.CipherChaChaPoly, noise.HashSHA256)

type Keypair = noise.DHKey

type keyFile struct {
	Private []byte `json:"private"`
	Public  []byte `json:"public"`
}

// LoadOrCreateKey reads the static key at path, generating it on first use.
func LoadOrCreateKey(path string) (Keypair, error) {
	b, err := os.ReadFile(path)
	if err == nil {
		var k keyFile
		if err := json.Unmarshal(b, &k); err != nil {
			return Keypair{}, fmt.Errorf("%s: %w", path, err)
		}
		if len(k.Private) != 32 || len(k.Public) != 32 {
			return Keypair{}, fmt.Errorf("%s: malformed key", path)
		}
		return Keypair{Private: k.Private, Public: k.Public}, nil
	}
	if !errors.Is(err, os.ErrNotExist) {
		return Keypair{}, err
	}
	kp, err := Suite.GenerateKeypair(rand.Reader)
	if err != nil {
		return Keypair{}, err
	}
	b, _ = json.MarshalIndent(keyFile{Private: kp.Private, Public: kp.Public}, "", "  ")
	if err := config.WriteFileAtomic(path, b, 0o600); err != nil {
		return Keypair{}, err
	}
	return kp, nil
}

// ServerID is a short, stable name derived from the server's public key.
func ServerID(pub []byte) string {
	h := sha256.Sum256(pub)
	return strings.ToLower(base32.StdEncoding.WithPadding(base32.NoPadding).EncodeToString(h[:10]))
}

// DeviceID names a paired device by its public key.
func DeviceID(pub []byte) string {
	h := sha256.Sum256(pub)
	return strings.ToLower(base32.StdEncoding.WithPadding(base32.NoPadding).EncodeToString(h[:8]))
}

// RendezvousSecret is the write credential for this server's rendezvous
// record; only the holder of the private key can derive it.
func RendezvousSecret(kp Keypair) string {
	m := hmac.New(sha256.New, kp.Private)
	m.Write([]byte("remote-cl rendezvous"))
	return base64.RawURLEncoding.EncodeToString(m.Sum(nil))
}

// Pairing codes are short-lived and single-use.
const PairingTTL = 5 * time.Minute

const codeAlphabet = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789"

type Pairer struct {
	mu    sync.Mutex
	codes map[string]*grant
}

type grant struct {
	expires time.Time
	uses    int
}

func NewPairer() *Pairer { return &Pairer{codes: map[string]*grant{}} }

// NewCode issues a single-use code valid for PairingTTL.
func (p *Pairer) NewCode() (string, time.Time) { return p.NewCodeFor(PairingTTL, 1) }

// NewCodeFor issues a code valid for ttl that pairs up to uses devices,
// for setting up several devices (or test runners) from one link.
func (p *Pairer) NewCodeFor(ttl time.Duration, uses int) (string, time.Time) {
	if uses < 1 {
		uses = 1
	}
	b := make([]byte, 10)
	_, _ = rand.Read(b)
	for i := range b {
		b[i] = codeAlphabet[int(b[i])%len(codeAlphabet)]
	}
	code := string(b)
	exp := time.Now().Add(ttl)
	p.mu.Lock()
	defer p.mu.Unlock()
	for c, g := range p.codes {
		if time.Now().After(g.expires) {
			delete(p.codes, c)
		}
	}
	p.codes[code] = &grant{expires: exp, uses: uses}
	return code, exp
}

// Redeem uses up one pairing of a code, reporting whether it was valid.
func (p *Pairer) Redeem(code string) bool {
	code = strings.ToUpper(strings.TrimSpace(strings.ReplaceAll(code, "-", "")))
	p.mu.Lock()
	defer p.mu.Unlock()
	g, ok := p.codes[code]
	if !ok {
		return false
	}
	if time.Now().After(g.expires) {
		delete(p.codes, code)
		return false
	}
	g.uses--
	if g.uses <= 0 {
		delete(p.codes, code)
	}
	return true
}

// PairURI is what the QR code holds.
type PairURI struct {
	URL        string // server's public base URL (https://…)
	PublicKey  []byte
	Code       string
	Name       string // human-readable server name
	ServerID   string
	Rendezvous string // optional rendezvous base URL
	// LAN are the server's addresses on its own network ("host:port"), for
	// the owner's device to try before URL. Older apps ignore them.
	LAN []string
}

func (u PairURI) String() string {
	q := url.Values{}
	q.Set("u", u.URL)
	q.Set("k", base64.RawURLEncoding.EncodeToString(u.PublicKey))
	q.Set("c", u.Code)
	if u.Name != "" {
		q.Set("n", u.Name)
	}
	q.Set("id", u.ServerID)
	if u.Rendezvous != "" {
		q.Set("r", u.Rendezvous)
	}
	if len(u.LAN) > 0 {
		q.Set("l", strings.Join(u.LAN, ","))
	}
	return "rcl://pair?" + q.Encode()
}

func ParsePairURI(s string) (PairURI, error) {
	pu, err := url.Parse(strings.TrimSpace(s))
	if err != nil || pu.Scheme != "rcl" {
		return PairURI{}, errors.New("not an rcl:// pairing link")
	}
	q := pu.Query()
	k, err := base64.RawURLEncoding.DecodeString(q.Get("k"))
	if err != nil || len(k) != 32 {
		return PairURI{}, errors.New("pairing link has a bad key")
	}
	u := PairURI{URL: q.Get("u"), PublicKey: k, Code: q.Get("c"), Name: q.Get("n"), ServerID: q.Get("id"), Rendezvous: q.Get("r")}
	if l := q.Get("l"); l != "" {
		u.LAN = strings.Split(l, ",")
	}
	if u.URL == "" {
		return PairURI{}, errors.New("pairing link has no url")
	}
	return u, nil
}

// Hello is the client's handshake payload.
type Hello struct {
	Name     string `json:"name"`
	Pair     string `json:"pair,omitempty"` // pairing code, first connection only
	Protocol int    `json:"protocol"`
	App      string `json:"app,omitempty"` // client version, for logs
	// Deflate says the client reads compressed messages (see Conn.Send).
	Deflate bool `json:"deflate,omitempty"`
	// TerminalStream says the client reads terminal output as messages of
	// its own, not JSON, and says what it has taken of it (see
	// proto.MsgTerminalData).
	TerminalStream  bool   `json:"terminalStream,omitempty"`
	SeparateStreams bool   `json:"separateStreams,omitempty"`
	Parent          string `json:"parent,omitempty"`
	Lane            string `json:"lane,omitempty"`
}

// Welcome is the server's handshake payload.
type Welcome struct {
	OK       bool   `json:"ok"`
	Error    string `json:"error,omitempty"`
	DeviceID string `json:"deviceId,omitempty"`
	ServerID string `json:"serverId,omitempty"`
	Name     string `json:"name,omitempty"`
	// Deflate answers Hello.Deflate: both sides may compress from here on.
	Deflate bool `json:"deflate,omitempty"`
	// TerminalStream answers Hello.TerminalStream.
	TerminalStream bool   `json:"terminalStream,omitempty"`
	StreamSession  string `json:"streamSession,omitempty"`
	Lane           string `json:"lane,omitempty"`
}
