package secure

import (
	"bytes"
	"compress/flate"
	"context"
	"crypto/rand"
	"encoding/json"
	"errors"
	"fmt"
	"io"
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
//
// Messages are JSON, and what is not text in them is base64: they deflate
// to a fraction, a file's pieces back to about the size of the file. A
// side compresses a message when both said in the handshake that they
// read that (Hello.Deflate, Welcome.Deflate) and it comes out smaller; its
// last frame then carries flagDeflate. Each message is compressed on its
// own, so one lost with its connection leaves nothing out of step.
const (
	maxChunk    = 60000
	flagFinal   = 0
	flagMore    = 1
	flagDeflate = 2 // final, of a message that is raw deflate
	// maxMessage bounds what a peer can make us buffer.
	maxMessage = 64 << 20
	// minDeflate is the least worth compressing: below it the message
	// fits a packet either way.
	minDeflate = 128
	// bigDeflate is where speed counts for more than the last percent: a
	// file's pieces, which are mostly not compressible past their base64.
	bigDeflate = 64 << 10
)

// Conn is an established, encrypted connection.
type Conn struct {
	t       Transport
	wmu     sync.Mutex
	send    *noise.CipherState
	recv    *noise.CipherState
	deflate bool // agreed in the handshake
	PeerKey []byte
}

// Compressed reports whether the two sides agreed to compress messages.
func (c *Conn) Compressed() bool { return c.deflate }

// A flate.Writer is a megabyte to set up: they are used again.
var deflaters = [2]sync.Pool{
	{New: func() any { w, _ := flate.NewWriter(nil, flate.DefaultCompression); return w }},
	{New: func() any { w, _ := flate.NewWriter(nil, flate.BestSpeed); return w }},
}

// deflated returns msg compressed, or nil when that is not smaller.
func deflated(msg []byte) []byte {
	pool := &deflaters[0]
	if len(msg) >= bigDeflate {
		pool = &deflaters[1]
	}
	var out bytes.Buffer
	out.Grow(len(msg)/2 + 64)
	w := pool.Get().(*flate.Writer)
	defer pool.Put(w)
	w.Reset(&out)
	if _, err := w.Write(msg); err != nil {
		return nil
	}
	if err := w.Close(); err != nil || out.Len() >= len(msg) {
		return nil
	}
	return out.Bytes()
}

// inflated returns what z was compressed from, of at most maxMessage bytes.
func inflated(z []byte) ([]byte, error) {
	r := flate.NewReader(bytes.NewReader(z))
	defer r.Close()
	var out bytes.Buffer
	n, err := io.Copy(&out, io.LimitReader(r, maxMessage+1))
	if err != nil {
		return nil, fmt.Errorf("inflate: %w", err)
	}
	if n > maxMessage {
		return nil, errors.New("message too large")
	}
	return out.Bytes(), nil
}

var ErrRejected = errors.New("handshake rejected")

// ErrBadHandshake marks what a peer sent that is no handshake: not a
// Noise message for this server, or a payload that is not a hello. (A
// connection that merely drops or runs out of time is not one.)
var ErrBadHandshake = errors.New("bad handshake")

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
		return nil, Hello{}, fmt.Errorf("%w: %v", ErrBadHandshake, err)
	}
	var hello Hello
	if err := json.Unmarshal(payload, &hello); err != nil {
		return nil, Hello{}, fmt.Errorf("%w: payload: %v", ErrBadHandshake, err)
	}
	peer := append([]byte(nil), hs.PeerStatic()...)
	w := auth(peer, hello)
	w.Deflate = w.OK && hello.Deflate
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
	return &Conn{t: t, send: cs2, recv: cs1, deflate: w.Deflate, PeerKey: peer}, hello, nil
}

// Dial runs the initiator side over an open transport.
func Dial(ctx context.Context, t Transport, kp Keypair, serverKey []byte, hello Hello) (*Conn, Welcome, error) {
	hello.Deflate = true
	return dial(ctx, t, kp, serverKey, hello)
}

func dial(ctx context.Context, t Transport, kp Keypair, serverKey []byte, hello Hello) (*Conn, Welcome, error) {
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
	return &Conn{t: t, send: cs1, recv: cs2, deflate: w.Deflate, PeerKey: serverKey}, w, nil
}

// Send encrypts and writes one application message.
func (c *Conn) Send(ctx context.Context, msg []byte) error {
	final := byte(flagFinal)
	// Before the lock: others send while this one is compressed.
	if c.deflate && len(msg) >= minDeflate {
		if z := deflated(msg); z != nil {
			msg, final = z, flagDeflate
		}
	}
	c.wmu.Lock()
	defer c.wmu.Unlock()
	for {
		n := len(msg)
		flag := final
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
		if flag != flagMore {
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
		switch plain[0] {
		case flagMore:
		case flagFinal:
			return msg, nil
		case flagDeflate:
			if !c.deflate {
				return nil, errors.New("a compressed message, which was not agreed on")
			}
			return inflated(msg)
		default:
			return nil, fmt.Errorf("unknown frame flag %d", plain[0])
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
		return nil, fmt.Errorf("%w: expected a binary frame", ErrBadHandshake)
	}
	return b, nil
}

func (w WS) WriteFrame(ctx context.Context, b []byte) error {
	return w.C.Write(ctx, websocket.MessageBinary, b)
}

func (w WS) Close() error { return w.C.Close(websocket.StatusNormalClosure, "") }
