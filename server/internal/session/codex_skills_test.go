package session

import "testing"

func TestParseCodexSkills(t *testing.T) {
	got, err := parseCodexSkills([]byte(`{"data":[{"skills":[
		{"name":"build-check","description":"Long text","enabled":true,"scope":"repo","interface":{"shortDescription":"Short text"}},
		{"name":"build-check","enabled":true,"scope":"user"},
		{"name":"unavailable","enabled":false,"scope":"user"},
		{"name":"review","enabled":true,"scope":"user","pluginId":"tools@marketplace"}
	]}]}`))
	if err != nil {
		t.Fatal(err)
	}
	if len(got) != 2 || got[0].Name != "build-check" || got[0].Description != "Short text" ||
		got[0].Source != "project" || got[1].Name != "review" || got[1].Source != "plugin" {
		t.Fatalf("skills = %+v", got)
	}
}
