package claude

import (
	"os"
	"path/filepath"
	"testing"

	"remotecl/server/internal/proto"
)

func TestArtifacts(t *testing.T) {
	dir := t.TempDir()
	page := filepath.Join(dir, "design.html")
	if err := os.WriteFile(page, []byte("<!doctype html><html><head><title>UI 설계 &amp; 근거</title></head></html>"), 0o644); err != nil {
		t.Fatal(err)
	}
	url := "https://claude.ai/artifact/EB5eN27EQujupqsfv43Cme"
	evs := []proto.Event{
		{Kind: proto.KindToolUse, ToolName: "Artifact", ToolUseID: "t1"},
		{Kind: proto.KindToolResult, ToolUseID: "t1", Text: "Published " + page + " at " + url + " (Version 8, version id x)\n\nLive subscription: …"},
		{Kind: proto.KindToolUse, ToolName: "Artifact", ToolUseID: "t2"},
		{Kind: proto.KindToolResult, ToolUseID: "t2", Text: "Showing 10 of 34 published artifacts:\n- (mine) Other — https://claude.ai/artifact/zzz"},
		{Kind: proto.KindToolUse, ToolName: "Artifact", ToolUseID: "t3"},
		{Kind: proto.KindToolResult, ToolUseID: "t3", Text: "Published " + page + " at " + url + " (Version 9, version id y)"},
		{Kind: proto.KindToolUse, ToolName: "Artifact", ToolUseID: "t4"},
		{Kind: proto.KindToolResult, ToolUseID: "t4", Text: "Published /gone/notes.md at https://claude.ai/code/artifact/abc-123 (Version 1)"},
	}
	got := Artifacts(evs)
	if len(got) != 2 {
		t.Fatalf("%+v", got)
	}
	if got[0].URL != "https://claude.ai/code/artifact/abc-123" || got[0].Title != "notes" {
		t.Fatalf("newest %+v", got[0])
	}
	if got[1].URL != url || got[1].Version != 9 || got[1].Title != "UI 설계 & 근거" {
		t.Fatalf("latest version, titled %+v", got[1])
	}
}
