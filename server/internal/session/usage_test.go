package session

import (
	"encoding/json"
	"testing"
	"time"

	"remotecl/server/internal/proto"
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

func TestParseClaudeUsage(t *testing.T) {
	raw := []byte(`{"type":"system","subtype":"init","tools":["Bash"]}
{"type":"assistant","usage_report":{"session":{},"rate_limits":{"limits":[ {"kind":"session","group":"session","percent":80,"resets_at":"2026-12-18T19:20:00+00:00","scope":null}, {"kind":"weekly_all","group":"weekly","percent":77,"resets_at":"2026-12-19T16:00:00+00:00","scope":null}, {"kind":"weekly_scoped","group":"weekly","percent":19,"resets_at":"2026-12-19T16:00:00+00:00","scope":{"model":{"display_name":"Fable"},"surface":null}}, {"kind":"weekly_scoped","group":"weekly","percent":3,"resets_at":"2026-12-19T16:00:00+00:00","scope":{"model":{"display_name":""},"surface":"cli"}}, {"kind":"something_new","percent":1}],"extra_usage":{"is_enabled":false}}}}
{"type":"result","subtype":"success","num_turns":0,"local_command":"usage","result":"..."}
`)
	w, err := parseClaudeUsage(raw)
	if err != nil || len(w) != 3 {
		t.Fatalf("%+v %v", w, err)
	}
	if w[0].Minutes != 300 || w[0].UsedPercent != 80 || w[0].Label != "" || w[0].ResetsAt.Unix() != 1797621600 {
		t.Errorf("session = %+v", w[0])
	}
	if w[1].Minutes != 10080 || w[1].Label != "" || w[2].Minutes != 10080 || w[2].Label != "Fable" || w[2].UsedPercent != 19 {
		t.Errorf("weeks = %+v", w[1:])
	}
	for name, bad := range map[string]string{
		"nothing":         "",
		"an old version":  `{"type":"result","subtype":"success","num_turns":1,"result":"hi"}`,
		"no report":       `{"type":"result","num_turns":0,"local_command":"usage"}`,
		"a model turn":    `{"type":"assistant","usage_report":{"rate_limits":{"limits":[{"kind":"session","percent":1}]}}}` + "\n" + `{"type":"result","num_turns":2}`,
		"no known limits": `{"type":"assistant","usage_report":{"rate_limits":{"limits":[{"kind":"other","percent":1}]}}}`,
	} {
		if _, err := parseClaudeUsage([]byte(bad)); err == nil {
			t.Errorf("%s read as usage", name)
		}
	}
}

func TestKeepLabelled(t *testing.T) {
	at := time.Unix(1000, 0)
	old := []proto.UsageWindow{
		{Minutes: 300, UsedPercent: 10},
		{Minutes: 10080, UsedPercent: 20, Label: "Fable", ResetsAt: at.Add(time.Hour)},
		{Minutes: 10080, UsedPercent: 30, Label: "Opus", ResetsAt: at.Add(-time.Hour)},
	}
	now := []proto.UsageWindow{{Minutes: 300, UsedPercent: 50}, {Minutes: 10080, UsedPercent: 60}}
	got := keepLabelled(old, now, at)
	if len(got) != 3 || got[0].UsedPercent != 50 || got[1].UsedPercent != 60 || got[2].Label != "Fable" {
		t.Fatalf("%+v", got)
	}
	if len(now) != 2 {
		t.Error("the statusline's windows were changed")
	}
}
