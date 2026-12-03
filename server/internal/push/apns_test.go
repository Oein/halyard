package push

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"errors"
	"io"
	"math/big"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"remotecl/server/internal/api"
	"remotecl/server/internal/config"
	"remotecl/server/internal/store"
)

// A fake APNs over HTTP/2 checks what sailboat sends: the provider JWT must
// verify against the key's public half, and the headers and payload must
// be what Apple expects.
func TestSendToFakeAPNs(t *testing.T) {
	key, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	der, _ := x509.MarshalPKCS8PrivateKey(key)
	keyPath := filepath.Join(t.TempDir(), "AuthKey_TEST.p8")
	os.WriteFile(keyPath, pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: der}), 0o600)

	type got struct {
		path, topic, pushType, alg, kid, iss string
		sigOK                                bool
		body                                 map[string]any
	}
	var last got
	srv := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.ProtoMajor != 2 {
			t.Errorf("APNs needs HTTP/2, got %s", r.Proto)
		}
		g := got{path: r.URL.Path, topic: r.Header.Get("apns-topic"), pushType: r.Header.Get("apns-push-type")}
		tok := strings.TrimPrefix(r.Header.Get("authorization"), "bearer ")
		parts := strings.Split(tok, ".")
		if len(parts) == 3 {
			var h, c map[string]any
			hb, _ := base64.RawURLEncoding.DecodeString(parts[0])
			cb, _ := base64.RawURLEncoding.DecodeString(parts[1])
			json.Unmarshal(hb, &h)
			json.Unmarshal(cb, &c)
			g.alg, _ = h["alg"].(string)
			g.kid, _ = h["kid"].(string)
			g.iss, _ = c["iss"].(string)
			sig, _ := base64.RawURLEncoding.DecodeString(parts[2])
			sum := sha256.Sum256([]byte(parts[0] + "." + parts[1]))
			g.sigOK = len(sig) == 64 && ecdsa.Verify(&key.PublicKey, sum[:], new(big.Int).SetBytes(sig[:32]), new(big.Int).SetBytes(sig[32:]))
		}
		b, _ := io.ReadAll(r.Body)
		json.Unmarshal(b, &g.body)
		last = g
		if strings.HasSuffix(r.URL.Path, "/gone") {
			w.WriteHeader(http.StatusGone)
			w.Write([]byte(`{"reason":"Unregistered"}`))
		}
	}))
	srv.EnableHTTP2 = true
	srv.StartTLS()
	defer srv.Close()

	a, err := New(config.APNs{KeyPath: keyPath, KeyID: "KEY123", TeamID: "TEAM456", BundleID: "dev.remotecl.remoteCl"})
	if err != nil {
		t.Fatal(err)
	}
	a.client = srv.Client()
	a.endpoint = srv.URL

	dev := store.Device{Name: "phone", APNsToken: "abc123"}
	if err := a.Send(dev, "session-1", "Fix bug", "Finished."); err != nil {
		t.Fatal(err)
	}
	if last.path != "/3/device/abc123" || last.topic != "dev.remotecl.remoteCl" || last.pushType != "alert" {
		t.Fatalf("request: %+v", last)
	}
	if last.alg != "ES256" || last.kid != "KEY123" || last.iss != "TEAM456" || !last.sigOK {
		t.Fatalf("provider token: alg=%s kid=%s iss=%s signature ok=%v", last.alg, last.kid, last.iss, last.sigOK)
	}
	alert := last.body["aps"].(map[string]any)["alert"].(map[string]any)
	if alert["title"] != "Fix bug" || alert["body"] != "Finished." || last.body["sessionId"] != "session-1" {
		t.Fatalf("payload: %v", last.body)
	}

	// A token Apple reports as unregistered is flagged so the hub forgets it.
	err = a.Send(store.Device{APNsToken: "gone"}, "s", "t", "b")
	if !errors.Is(err, api.ErrPushTokenGone) {
		t.Fatalf("want ErrPushTokenGone, got %v", err)
	}
}
