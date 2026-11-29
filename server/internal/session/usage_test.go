package session

import (
	"encoding/json"
	"testing"
)

func TestParseCodexRateLimits(t *testing.T) {
	raw := json.RawMessage(`{"rateLimits":{"primary":{"usedPercent":77,"windowDurationMins":10080,"resetsAt":1796284918},"secondary":null,"planType":"promax"}}`)
	u, err := parseCodexRateLimits(raw)
	if err != nil || u.Plan != "promax" || len(u.Windows) != 1 || u.Windows[0].Minutes != 10080 || u.Windows[0].UsedPercent != 77 || u.Windows[0].ResetsAt.Unix() != 1796284918 {
		t.Fatalf("%+v %v", u, err)
	}
}
