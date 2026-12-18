package api

import (
	"testing"

	"remotecl/server/internal/proto"
)

func TestGuestsGetNoUsageHistory(t *testing.T) {
	c := &client{hub: &Hub{}, guest: true}
	_, done, err := c.guestHandle(proto.Request{Method: "usage.history"})
	if !done || err == nil {
		t.Fatalf("done %v err %v", done, err)
	}
}
