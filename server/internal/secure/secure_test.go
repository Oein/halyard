package secure

import (
	"context"
	"crypto/rand"
	"errors"
	"testing"
	"time"
)

// pipe is an in-memory Transport pair.
type pipe struct {
	in  chan []byte
	out chan []byte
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
