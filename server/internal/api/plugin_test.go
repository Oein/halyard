package api

import (
	"remotecl/server/internal/proto"
	"testing"
)

func TestGuestCannotUsePlugins(t *testing.T) {
	c := client{guest: true, hub: &Hub{}}
	for _, method := range []string{"plugin.list", "plugin.call", "session.create", "session.setAgent"} {
		if _, err := c.handle(proto.Request{Method: method, Params: []byte(`{"agent":"demo.local"}`)}); err == nil {
			t.Fatal(method)
		}
	}
}
