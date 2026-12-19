package secure

import (
	"context"
	"crypto/rand"
	"errors"
	mrand "math/rand"
	"testing"

	"github.com/flynn/noise"
)

// frames is a Transport that hands out what an attacker sends.
type frames struct{ in [][]byte }

func (f *frames) ReadFrame(context.Context) ([]byte, error) {
	if len(f.in) == 0 {
		return nil, errors.New("closed")
	}
	b := f.in[0]
	f.in = f.in[1:]
	return b, nil
}
func (f *frames) WriteFrame(context.Context, []byte) error { return nil }
func (f *frames) Close() error                             { return nil }

func acceptOnce(t testing.TB, kp Keypair, frame []byte) error {
	t.Helper()
	_, _, err := Accept(context.Background(), &frames{in: [][]byte{frame}}, kp, func([]byte, Hello) Welcome {
		return Welcome{Error: "no"}
	})
	return err
}

// What a peer sends before it is authenticated is read by Accept: whatever
// it is, the answer is an error, never a panic, and never a connection.
func FuzzAccept(f *testing.F) {
	kp, _ := Suite.GenerateKeypair(rand.Reader)
	f.Add([]byte{})
	f.Add([]byte{0})
	f.Add(make([]byte, 31))
	f.Add(make([]byte, 96))
	f.Add(make([]byte, 8192))
	f.Fuzz(func(t *testing.T, frame []byte) {
		if err := acceptOnce(t, kp, frame); err == nil {
			t.Fatal("a handshake was accepted")
		}
	})
}

// The same without the fuzzer: random frames of every size to a few
// thousand bytes, and well-formed handshakes whose payload is hostile.
func TestAcceptSurvivesGarbage(t *testing.T) {
	kp, _ := Suite.GenerateKeypair(rand.Reader)
	rnd := mrand.New(mrand.NewSource(1))
	for i := 0; i < 3000; i++ {
		b := make([]byte, rnd.Intn(300))
		rnd.Read(b)
		err := acceptOnce(t, kp, b)
		if err == nil || !errors.Is(err, ErrBadHandshake) {
			t.Fatalf("frame of %d bytes: %v", len(b), err)
		}
	}
	client, _ := Suite.GenerateKeypair(rand.Reader)
	for _, payload := range []string{
		"", "null", "[]", "{", `{"name":1}`, `{"pair":{}}`, `{"protocol":"x"}`,
		string(make([]byte, 6000)), `{"name":"` + string(make([]byte, 5000)) + `"}`,
		`{"a":` + repeat("[", 3000) + repeat("]", 3000) + `}`,
		"\xff\xfe\x00", `{"name":"\ud800"}`,
	} {
		tr := &captured{}
		// A client that talks a valid handshake with this payload: dial's
		// first message, with the payload in place of a hello.
		first := noiseFirst(t, client, kp.Public, []byte(payload))
		tr.in = [][]byte{first}
		called := false
		_, _, err := Accept(context.Background(), tr, kp, func([]byte, Hello) Welcome {
			called = true
			return Welcome{Error: "no"}
		})
		if err == nil {
			t.Fatalf("payload %.20q accepted", payload)
		}
		if called && !errors.Is(err, ErrRejected) {
			t.Fatalf("payload %.20q: %v", payload, err)
		}
		if !called && !errors.Is(err, ErrBadHandshake) {
			t.Fatalf("payload %.20q: %v", payload, err)
		}
	}
}

type captured struct{ frames }

func repeat(s string, n int) string {
	b := make([]byte, 0, len(s)*n)
	for i := 0; i < n; i++ {
		b = append(b, s...)
	}
	return string(b)
}

// noiseFirst is the first message of a Noise IK handshake from kp to the
// server key, carrying payload.
func noiseFirst(t testing.TB, kp Keypair, serverKey, payload []byte) []byte {
	t.Helper()
	hs, err := noise.NewHandshakeState(noise.Config{
		CipherSuite: Suite, Random: rand.Reader, Pattern: noise.HandshakeIK,
		Initiator: true, StaticKeypair: kp, PeerStatic: serverKey, Prologue: []byte(Prologue),
	})
	if err != nil {
		t.Fatal(err)
	}
	msg, _, _, err := hs.WriteMessage(nil, payload)
	if err != nil {
		t.Fatal(err)
	}
	return msg
}

// A pairing code is ten characters of 32: 50 bits, drawn without bias
// (256 is a multiple of 32), single use, and gone after its lifetime.
func TestPairingCodeIsHardToGuess(t *testing.T) {
	p := NewPairer()
	seen := map[string]bool{}
	count := map[byte]int{}
	for i := 0; i < 2000; i++ {
		c, _ := p.NewCodeFor(PairingTTL, 1)
		if len(c) != 10 || seen[c] {
			t.Fatalf("code %q (repeat or wrong length)", c)
		}
		seen[c] = true
		for j := 0; j < len(c); j++ {
			count[c[j]]++
		}
	}
	if len(count) != 32 {
		t.Fatalf("%d symbols used, want 32", len(count))
	}
	for s, n := range count {
		// 20000 draws over 32 symbols: 625 each, sd about 25.
		if n < 450 || n > 800 {
			t.Errorf("symbol %c drawn %d times", s, n)
		}
	}
	code, _ := p.NewCode()
	if !p.Redeem(code) || p.Redeem(code) {
		t.Fatal("a code is for one use")
	}
}
