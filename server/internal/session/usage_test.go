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

func TestParseAgyUsage(t *testing.T) {
	raw := []byte(`{"conversation_id":"","status":"SUCCESS","num_turns":0,"command":{"name":"usage","data":{"groups":[
	 {"name":"Gemini Models","buckets":[{"id":"gemini-weekly","window":"weekly","remaining_fraction":0.9867343902587891,"reset_time":"2026-12-06T15:39:23Z"}]},
	 {"name":"Claude and GPT models","buckets":[
	   {"id":"3p-weekly","window":"weekly","remaining_fraction":1,"reset_time":"1970-01-01T00:00:00Z"},
	   {"id":"3p-5h","window":"5h","reset_time":"2026-11-30T15:00:00Z"}]}]}}}`)
	u, err := parseAgyUsage(raw)
	if err != nil {
		t.Fatal(err)
	}
	if len(u.Windows) != 3 {
		t.Fatalf("windows = %+v", u.Windows)
	}
	g := u.Windows[0]
	if g.Label != "Gemini" || g.Minutes != 10080 || g.UsedPercent < 1.3 || g.UsedPercent > 1.4 || g.ResetsAt.Day() != 6 {
		t.Errorf("gemini = %+v", g)
	}
	if w := u.Windows[1]; w.Label != "Claude·GPT" || w.UsedPercent != 0 || !w.ResetsAt.IsZero() {
		t.Errorf("unstarted weekly = %+v", w)
	}
	if w := u.Windows[2]; w.Minutes != 300 || w.UsedPercent != 100 {
		t.Errorf("a bucket with nothing left = %+v", w)
	}
	if _, err := parseAgyUsage([]byte(`{"status":"ERROR","error":"quota unavailable"}`)); err == nil || err.Error() != "quota unavailable" {
		t.Errorf("error = %v", err)
	}
	if _, err := parseAgyUsage([]byte("Visit https://accounts.google.com/...")); err == nil {
		t.Error("a sign-in prompt read as usage")
	}
}
