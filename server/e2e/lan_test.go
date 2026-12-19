package e2e

import (
	"crypto/rand"
	"encoding/json"
	"io"
	"net/http"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"remotecl/server/internal/proto"
	"remotecl/server/internal/secure"
)

// The addresses on the server's own network go to its owner's devices, in
// server.info and in the pairing link, and never to a guest.
func TestDirectAddressesAreForOwnersOnly(t *testing.T) {
	e := start(t)
	owner, _ := e.pair("laptop")
	if info := call[proto.ServerInfo](t, owner, "server.info", nil); info.Direct == nil || len(info.Direct) != 0 {
		t.Fatalf("off: %#v", info.Direct)
	}
	// The next server.info push the owner is sent.
	nextInfo := func() proto.ServerInfo {
		t.Helper()
		timeout := time.After(5 * time.Second)
		for {
			select {
			case p := <-owner.Pushes:
				var i proto.ServerInfo
				if p.Event == proto.PushServerInfo && json.Unmarshal(p.Data, &i) == nil {
					return i
				}
			case <-timeout:
				t.Fatal("owner was not told")
			}
		}
	}

	dir := filepath.Join(t.TempDir(), "repo")
	p := call[proto.Project](t, owner, "project.add", proto.ProjectAddParams{Path: dir, Create: true})
	a := call[proto.SessionInfo](t, owner, "session.create", proto.SessionCreateParams{ProjectID: p.ID})
	share := call[proto.ShareInfo](t, owner, "share.create", proto.ShareCreateParams{Kind: "session", TargetID: a.ID})
	kp, _ := secure.Suite.GenerateKeypair(rand.Reader)
	g := e.guest("friend", share, kp)

	addrs := []string{"192.168.0.5:7878", "100.64.0.3:7878"}
	e.hub.SetDirect(addrs)
	if i := nextInfo(); strings.Join(i.Direct, ",") != strings.Join(addrs, ",") {
		t.Fatalf("pushed %v", i.Direct)
	}
	if info := call[proto.ServerInfo](t, owner, "server.info", nil); strings.Join(info.Direct, ",") != strings.Join(addrs, ",") {
		t.Fatalf("owner's server.info: %v", info.Direct)
	}
	if info := call[proto.ServerInfo](t, g, "server.info", nil); info.Direct != nil || info.Guest == nil {
		t.Fatalf("guest's server.info: %+v", info)
	}

	pr, err := e.hub.NewPairing(0, 1)
	if err != nil {
		t.Fatal(err)
	}
	u, err := secure.ParsePairURI(pr.URI)
	if err != nil || u.URL != e.url || strings.Join(u.LAN, ",") != strings.Join(addrs, ",") {
		t.Fatalf("pairing link %s: %v %+v", pr.URI, err, u)
	}
	for _, link := range []string{share.AppURI, share.WebURL} {
		if strings.Contains(link, "192.168.0.5") || strings.Contains(link, "100.64.0.3") {
			t.Fatalf("a share link carries the LAN address: %s", link)
		}
	}
	if su, _ := secure.ParsePairURI(share.AppURI); len(su.LAN) != 0 {
		t.Fatalf("share app link: %+v", su)
	}

	// Turned off again, the owner hears that too.
	e.hub.SetDirect(nil)
	if i := nextInfo(); i.Direct == nil || len(i.Direct) != 0 {
		t.Fatalf("pushed %#v", i.Direct)
	}
}

// What the HTTP server answers to anyone who reaches it, which on the LAN
// is anyone on it: no endpoint trusts the caller for being on this machine.
func TestHTTPServesNothingElseToTheNetwork(t *testing.T) {
	e := start(t)
	for path, want := range map[string]int{
		"/": 200, "/healthz": 200, "/ws": 426, "/share": -1,
		"/status": 404, "/hook": 404, "/info": 404, "/pair": 404, "/reload": 404,
		"/debug/pprof/": 404, "/metrics": 404, "/api": 404, "/ipc": 404,
	} {
		res, err := http.Get(e.url + path)
		if err != nil {
			t.Fatal(err)
		}
		body, _ := io.ReadAll(res.Body)
		res.Body.Close()
		if want >= 0 && res.StatusCode != want {
			t.Errorf("GET %s: %d, want %d", path, res.StatusCode, want)
		}
		if path == "/healthz" && strings.Contains(string(body), "pair") {
			t.Errorf("healthz: %s", body)
		}
	}
}
