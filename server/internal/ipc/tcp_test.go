package ipc

import (
	"context"
	"testing"
)

// The hook port trusts a session's token and nothing else; it must never
// be put on the LAN beside the app's port.
func TestServeTCPRefusesNonLoopback(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	h := func(context.Context, Request) (any, error) { return nil, nil }
	for _, addr := range []string{"0.0.0.0:0", ":0", "192.168.0.5:0", "localhost2:0", "[::]:0"} {
		if _, err := ServeTCP(ctx, addr, h); err == nil {
			t.Errorf("served on %s", addr)
		}
	}
	if _, err := ServeTCP(ctx, "127.0.0.1:0", h); err != nil {
		t.Fatal(err)
	}
}
