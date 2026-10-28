package secure

import (
	"context"
	"crypto/rand"
	"encoding/json"
	"errors"
	"fmt"
	"sync"

	"github.com/coder/websocket"
	"github.com/flynn/noise"
)

// Transport moves whole binary frames; a WebSocket in practice.
type Transport interface {
	ReadFrame(ctx context.Context) ([]byte, error)
	WriteFrame(ctx context.Context, b []byte) error
	Close() error
}

// Noise messages are limited to 64 KiB, so larger application messages
// travel as several frames. Each plaintext frame starts with a flag byte.
const (
	maxChunk  = 60000
	flagFinal = 0
	flagMore  = 1
	// maxMessage bounds what a peer can make us buffer.
	maxMessage = 64 << 20
)

// Conn is an established, encrypted connection.
type Conn struct {
	t       Transport
	wmu     sync.Mutex
	send    *noise.CipherState
	recv    *noise.CipherState
	PeerKey []byte
}

var ErrRejected = errors.New("handshake rejected")

// Authorize decides whether a client may connect. It returns the welcome
// to send; Welcome.OK false rejects the client.
type Authorize func(peer []byte, hello Hello) Welcome

// Accept runs the responder side of the handshake.
func Accept(ctx context.Context, t Transport, kp Keypair, auth Authorize) (*Conn, Hello, error) {
	hs, err := noise.NewHandshakeState(noise.Config{
		CipherSuite: Suite, Random: rand.Reader, Pattern: noise.HandshakeIK,
		Initiator: false, StaticKeypair: kp, Prologue: []byte(Prologue),
	})
	if err != nil {
		return nil, Hello{}, err
	}
	msg1, err := t.ReadFrame(ctx)
	if err != nil {
		return nil, Hello{}, err
	}
	payload, _, _, err := hs.ReadMessage(nil, msg1)
	if err != nil {
		return nil, Hello{}, fmt.Errorf("handshake: %w", err)
	}
	var hello Hello
	if err := json.Unmarshal(payload, &hello); err != nil {
		return nil, Hello{}, fmt.Errorf("handshake payload: %w", err)
	}
	peer := append([]byte(nil), hs.PeerStatic()...)
	w := auth(peer, hello)
	wb, _ := json.Marshal(w)
	msg2, cs1, cs2, err := hs.WriteMessage(nil, wb)
	if err != nil {
		return nil, hello, err
	}
	if err := t.WriteFrame(ctx, msg2); err != nil {
		return nil, hello, err
	}
	if !w.OK {
		return nil, hello, fmt.Errorf("%w: %s", ErrRejected, w.Error)
	}
	// cs1 carries initiator-to-responder traffic.
	return &Conn{t: t, send: cs2, recv: cs1, PeerKey: peer}, hello, nil
}

// Dial runs the initiator side over an open transport.
func Dial(ctx context.Context, t Transport, kp Keypair, serverKey []byte, hello Hello) (*Conn, Welcome, error) {
	hs, err := noise.NewHandshakeState(noise.Config{
		CipherSuite: Suite, Random: rand.Reader, Pattern: noise.HandshakeIK,
		Initiator: true, StaticKeypair: kp, PeerStatic: serverKey, Prologue: []byte(Prologue),
	})
	if err != nil {
		return nil, Welcome{}, err
	}
	hb, _ := json.Marshal(hello)
	msg1, _, _, err := hs.WriteMessage(nil, hb)
	if err != nil {
		return nil, Welcome{}, err
	}
	if err := t.WriteFrame(ctx, msg1); err != nil {
		return nil, Welcome{}, err
	}
	msg2, err := t.ReadFrame(ctx)
	if err != nil {
		return nil, Welcome{}, err
	}
	payload, cs1, cs2, err := hs.ReadMessage(nil, msg2)
	if err != nil {
		return nil, Welcome{}, fmt.Errorf("handshake (wrong server key?): %w", err)
	}
	var w Welcome
	if err := json.Unmarshal(payload, &w); err != nil {
		return nil, Welcome{}, err
	}
	if !w.OK {
		return nil, w, fmt.Errorf("%w: %s", ErrRejected, w.Error)
	}
	return &Conn{t: t, send: cs1, recv: cs2, PeerKey: serverKey}, w, nil
}

// Send encrypts and writes one application message.
func (c *Conn) Send(ctx context.Context, msg []byte) error {
	c.wmu.Lock()
	defer c.wmu.Unlock()
	for {
		n := len(msg)
		flag := byte(flagFinal)
		if n > maxChunk {
			n, flag = maxChunk, flagMore
		}
		plain := make([]byte, 0, n+1)
		plain = append(plain, flag)
		plain = append(plain, msg[:n]...)
		ct, err := c.send.Encrypt(nil, nil, plain)
		if err != nil {
			return err
		}
		if err := c.t.WriteFrame(ctx, ct); err != nil {
			return err
		}
		msg = msg[n:]
		if flag == flagFinal {
			return nil
		}
	}
}

// Recv reads and decrypts one application message. It must not be called
// concurrently.
func (c *Conn) Recv(ctx context.Context) ([]byte, error) {
	var msg []byte
	for {
		ct, err := c.t.ReadFrame(ctx)
		if err != nil {
			return nil, err
		}
		plain, err := c.recv.Decrypt(nil, nil, ct)
		if err != nil {
			return nil, fmt.Errorf("decrypt: %w", err)
		}
		if len(plain) == 0 {
			return nil, errors.New("empty frame")
		}
		msg = append(msg, plain[1:]...)
		if len(msg) > maxMessage {
			return nil, errors.New("message too large")
		}
		if plain[0] == flagFinal {
			return msg, nil
		}
	}
}

func (c *Conn) Close() error { return c.t.Close() }

// WS adapts a WebSocket to Transport.
type WS struct{ C *websocket.Conn }

func (w WS) ReadFrame(ctx context.Context) ([]byte, error) {
	typ, b, err := w.C.Read(ctx)
	if err != nil {
		return nil, err
	}
	if typ != websocket.MessageBinary {
		return nil, errors.New("expected a binary frame")
	}
	return b, nil
}

func (w WS) WriteFrame(ctx context.Context, b []byte) error {
	return w.C.Write(ctx, websocket.MessageBinary, b)
}

func (w WS) Close() error { return w.C.Close(websocket.StatusNormalClosure, "") }
