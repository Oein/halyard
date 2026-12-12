package claude

import (
	"encoding/json"
	"os"
	"path/filepath"
	"testing"
)

// TrustIn adds the folder's trust and keeps everything else in the file.
func TestTrustIn(t *testing.T) {
	path := filepath.Join(t.TempDir(), "sub", ".claude.json")
	if err := TrustIn(path, "/work/new"); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(`{"hasCompletedOnboarding":true,"projects":{"/work/old":{"hasTrustDialogAccepted":false,"history":[1,2]}}}`), 0o600); err != nil {
		t.Fatal(err)
	}
	for _, dir := range []string{"/work/old", "/work/new/"} {
		if err := TrustIn(path, dir); err != nil {
			t.Fatal(err)
		}
	}
	b, _ := os.ReadFile(path)
	var cfg struct {
		Onboarded bool `json:"hasCompletedOnboarding"`
		Projects  map[string]struct {
			Trusted bool  `json:"hasTrustDialogAccepted"`
			History []int `json:"history"`
		} `json:"projects"`
	}
	if err := json.Unmarshal(b, &cfg); err != nil {
		t.Fatal(err)
	}
	if !cfg.Onboarded || !cfg.Projects["/work/old"].Trusted || len(cfg.Projects["/work/old"].History) != 2 || !cfg.Projects["/work/new"].Trusted {
		t.Fatalf("config %s", b)
	}
}
