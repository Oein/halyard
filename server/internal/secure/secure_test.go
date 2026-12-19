package secure

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/base64"
	"errors"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

// pipe is an in-memory Transport pair.
type pipe struct {
	in   chan []byte
	out  chan []byte
	sent atomic.Int64 // bytes written
}

func newPipe() (*pipe, *pipe) {
	a, b := make(chan []byte, 64), make(chan []byte, 64)
	return &pipe{in: a, out: b}, &pipe{in: b, out: a}
}

func (p *pipe) ReadFrame(ctx context.Context) ([]byte, error) {
	select {
	case b, ok := <-p.in:
		if !ok {
			return nil, errors.New("closed")
		}
		return b, nil
	case <-ctx.Done():
		return nil, ctx.Err()
	}
}
func (p *pipe) WriteFrame(ctx context.Context, b []byte) error {
	p.sent.Add(int64(len(b)))
	p.out <- append([]byte(nil), b...)
	return nil
}
func (p *pipe) Close() error { return nil }

func TestHandshakeAndChunking(t *testing.T) {
	server, _ := Suite.GenerateKeypair(rand.Reader)
	cl, _ := Suite.GenerateKeypair(rand.Reader)
	a, b := newPipe()
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	type res struct {
		c     *Conn
		hello Hello
		err   error
	}
	ch := make(chan res, 1)
	go func() {
		c, h, err := Accept(ctx, b, server, func(peer []byte, h Hello) Welcome {
			if string(peer) != string(cl.Public) {
				return Welcome{Error: "unknown"}
			}
			return Welcome{OK: true, DeviceID: DeviceID(peer)}
		})
		ch <- res{c, h, err}
	}()
	cc, w, err := Dial(ctx, a, cl, server.Public, Hello{Name: "phone", Protocol: 1})
	if err != nil {
		t.Fatal(err)
	}
	r := <-ch
	if r.err != nil || r.hello.Name != "phone" || w.DeviceID != DeviceID(cl.Public) {
		t.Fatalf("accept: %v %+v %+v", r.err, r.hello, w)
	}
	big := make([]byte, 200_000)
	_, _ = rand.Read(big)
	if err := cc.Send(ctx, big); err != nil {
		t.Fatal(err)
	}
	got, err := r.c.Recv(ctx)
	if err != nil || string(got) != string(big) {
		t.Fatalf("recv: %v len=%d", err, len(got))
	}
	if err := r.c.Send(ctx, []byte("pong")); err != nil {
		t.Fatal(err)
	}
	if got, err := cc.Recv(ctx); err != nil || string(got) != "pong" {
		t.Fatalf("recv pong: %v %q", err, got)
	}
}

func TestWrongServerKey(t *testing.T) {
	// The impostor cannot read the first message and never answers.
	server, _ := Suite.GenerateKeypair(rand.Reader)
	impostor, _ := Suite.GenerateKeypair(rand.Reader)
	cl, _ := Suite.GenerateKeypair(rand.Reader)
	a, b := newPipe()
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	go Accept(ctx, b, impostor, func([]byte, Hello) Welcome { return Welcome{OK: true} })
	if _, _, err := Dial(ctx, a, cl, server.Public, Hello{}); err == nil {
		t.Fatal("handshake with the wrong server key succeeded")
	}
}

func TestRejected(t *testing.T) {
	server, _ := Suite.GenerateKeypair(rand.Reader)
	cl, _ := Suite.GenerateKeypair(rand.Reader)
	a, b := newPipe()
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	go Accept(ctx, b, server, func([]byte, Hello) Welcome { return Welcome{Error: "not paired"} })
	_, w, err := Dial(ctx, a, cl, server.Public, Hello{})
	if !errors.Is(err, ErrRejected) || w.Error != "not paired" {
		t.Fatalf("err=%v w=%+v", err, w)
	}
}

func TestPairer(t *testing.T) {
	p := NewPairer()
	code, exp := p.NewCode()
	if len(code) != 10 || time.Until(exp) > PairingTTL {
		t.Fatal(code, exp)
	}
	if !p.Redeem(code) {
		t.Fatal("valid code rejected")
	}
	if p.Redeem(code) {
		t.Fatal("code reused")
	}
	p.codes["OLD"] = &grant{expires: time.Now().Add(-time.Second), uses: 1}
	if p.Redeem("old") {
		t.Fatal("expired code accepted")
	}
	multi, _ := p.NewCodeFor(time.Hour, 2)
	if !p.Redeem(multi) || !p.Redeem(multi) || p.Redeem(multi) {
		t.Fatal("a two-use code should pair exactly two devices")
	}
}

func TestPairURIRoundTrip(t *testing.T) {
	kp, _ := Suite.GenerateKeypair(rand.Reader)
	u := PairURI{URL: "https://a-b.trycloudflare.com", PublicKey: kp.Public, Code: "ABC", Name: "box", ServerID: ServerID(kp.Public), Rendezvous: "https://r.example"}
	got, err := ParsePairURI(u.String())
	if err != nil || got.URL != u.URL || string(got.PublicKey) != string(u.PublicKey) || got.Code != "ABC" || got.Rendezvous != u.Rendezvous {
		t.Fatalf("%v %+v", err, got)
	}
}

// connect pairs a client and a server over a pipe; old is a client from
// before messages were compressed.
func connect(t *testing.T, old bool) (client, server *Conn, wire *pipe) {
	t.Helper()
	skp, _ := Suite.GenerateKeypair(rand.Reader)
	ckp, _ := Suite.GenerateKeypair(rand.Reader)
	a, b := newPipe()
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	ch := make(chan *Conn, 1)
	go func() {
		c, _, _ := Accept(ctx, b, skp, func([]byte, Hello) Welcome { return Welcome{OK: true} })
		ch <- c
	}()
	var err error
	if old {
		client, _, err = dial(ctx, a, ckp, skp.Public, Hello{Name: "old"})
	} else {
		client, _, err = Dial(ctx, a, ckp, skp.Public, Hello{Name: "new"})
	}
	if server = <-ch; err != nil || server == nil {
		t.Fatalf("connect: %v", err)
	}
	return client, server, a
}

func TestMessagesAreCompressedWhenBothSidesDo(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	// What travels: JSON, and a file's piece as base64 in it.
	text := []byte(`{"event":"session.event","data":{"items":[` + strings.Repeat(`{"kind":"assistant_text","text":"the same words again"},`, 4000) + `{}]}}`)
	file := make([]byte, 1<<20)
	_, _ = rand.Read(file)
	piece := []byte(`{"id":7,"result":{"size":1048576,"data":"` + base64.StdEncoding.EncodeToString(file) + `"}}`)
	small := []byte(`{"id":1,"method":"ping"}`)

	cl, sv, wire := connect(t, false)
	if !cl.Compressed() || !sv.Compressed() {
		t.Fatal("both sides compress, and did not agree to")
	}
	send := func(msg []byte) int64 {
		t.Helper()
		before := wire.sent.Load()
		// Both ways: what one side writes the other reads.
		if err := cl.Send(ctx, msg); err != nil {
			t.Fatal(err)
		}
		got, err := sv.Recv(ctx)
		if err != nil || !bytes.Equal(got, msg) {
			t.Fatalf("to the server: %v, %d bytes of %d", err, len(got), len(msg))
		}
		n := wire.sent.Load() - before
		if err := sv.Send(ctx, msg); err != nil {
			t.Fatal(err)
		}
		if got, err := cl.Recv(ctx); err != nil || !bytes.Equal(got, msg) {
			t.Fatalf("to the client: %v, %d bytes of %d", err, len(got), len(msg))
		}
		return n
	}
	if n := send(text); n > int64(len(text))/20 {
		t.Fatalf("repetitive JSON of %d bytes took %d on the wire", len(text), n)
	}
	// Random bytes do not compress, but their base64 does: back to about
	// the size of the file.
	if n := send(piece); n > int64(len(file))*103/100 {
		t.Fatalf("a piece of %d bytes took %d on the wire", len(file), n)
	}
	if n := send(small); n > int64(len(small))+32 {
		t.Fatalf("a small message grew to %d", n)
	}
	// What does not get smaller goes as it is.
	if n := send(file[:100_000]); n > 100_000+100 {
		t.Fatalf("random bytes grew to %d", n)
	}

	// With a client from before, nothing is compressed either way.
	cl, sv, wire = connect(t, true)
	if cl.Compressed() || sv.Compressed() {
		t.Fatal("compression agreed on with a client that did not ask for it")
	}
	if n := send(text); n < int64(len(text)) {
		t.Fatalf("an old client was sent %d bytes for %d", n, len(text))
	}
	// And it may not send what was not agreed on.
	ct, _ := cl.send.Encrypt(nil, nil, append([]byte{flagDeflate}, deflated(text)...))
	_ = wire.WriteFrame(ctx, ct)
	if _, err := sv.Recv(ctx); err == nil {
		t.Fatal("a compressed message was read without an agreement")
	}
}

func TestInflateIsBounded(t *testing.T) {
	// A few kilobytes that would unpack to more than a message may be.
	bomb := deflated(make([]byte, maxMessage+1))
	if bomb == nil || len(bomb) > 1<<20 {
		t.Fatalf("bomb of %d bytes", len(bomb))
	}
	if _, err := inflated(bomb); err == nil {
		t.Fatal("unpacked past the limit")
	}
	if got, err := inflated(deflated(make([]byte, 1<<20))); err != nil || len(got) != 1<<20 {
		t.Fatalf("%v %d", err, len(got))
	}
}

func TestPairURIDirectAddresses(t *testing.T) {
	kp, _ := Suite.GenerateKeypair(rand.Reader)
	u := PairURI{URL: "https://a-b.trycloudflare.com", PublicKey: kp.Public, Code: "ABC", ServerID: ServerID(kp.Public), LAN: []string{"192.168.0.5:7878", "100.64.0.3:7878"}}
	got, err := ParsePairURI(u.String())
	if err != nil || got.URL != u.URL || len(got.LAN) != 2 || got.LAN[1] != "100.64.0.3:7878" {
		t.Fatalf("%v %+v", err, got)
	}
	// Without any, the link is the one older servers made.
	u.LAN = nil
	if s := u.String(); strings.Contains(s, "l=") {
		t.Fatal(s)
	}
}
