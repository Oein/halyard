package agents

import (
	"strings"
	"testing"
)

func TestCodexModeFrom(t *testing.T) {
	ws := func(policy, reviewer string) CodexState {
		return CodexState{ApprovalPolicy: policy, ApprovalsReviewer: reviewer, PermissionProfile: ":workspace"}
	}
	for _, c := range []struct {
		name string
		st   CodexState
		prev string
		want string
	}{
		{"ask", ws("on-request", "user"), "", "default"},
		{"approve for me", ws("on-request", "auto_review"), "default", "auto"},
		{"full access", CodexState{ApprovalPolicy: "never", ApprovalsReviewer: "user", PermissionProfile: ":danger-full-access"}, "default", "bypassPermissions"},
		{"read only", CodexState{ApprovalPolicy: "on-request", ApprovalsReviewer: "user", PermissionProfile: ":read-only"}, "default", "plan"},
		{"plan collaboration", CodexState{ApprovalPolicy: "never", PermissionProfile: ":danger-full-access", Collab: "plan"}, "bypassPermissions", "plan"},
		{"acceptEdits kept", ws("on-request", "user"), "acceptEdits", "acceptEdits"},
		{"default kept", ws("on-request", "user"), "default", "default"},
		{"auto to ask", ws("on-request", "user"), "auto", "default"},
		{"plan to ask", ws("on-request", "user"), "plan", "default"},
		{"legacy full access", CodexState{SandboxType: "danger-full-access"}, "", "bypassPermissions"},
		{"legacy never", CodexState{SandboxType: "workspace-write", ApprovalPolicy: "never"}, "", "bypassPermissions"},
		{"legacy read-only", CodexState{SandboxType: "read-only", ApprovalPolicy: "on-request"}, "", "plan"},
		{"legacy reviewer", CodexState{SandboxType: "workspace-write", ApprovalPolicy: "on-request", ApprovalsReviewer: "auto_review"}, "", "auto"},
		{"legacy workspace", CodexState{SandboxType: "workspace-write", ApprovalPolicy: "on-request"}, "acceptEdits", "acceptEdits"},
		{"a profile of the user's own", CodexState{PermissionProfile: "mine", ApprovalPolicy: "on-request"}, "default", ""},
		{"empty", CodexState{}, "default", ""},
		{"collab default only", CodexState{Collab: "default"}, "auto", ""},
	} {
		if got := CodexModeFrom(c.st, c.prev); got != c.want {
			t.Errorf("%s: %q, want %q", c.name, got, c.want)
		}
	}
}

func TestCodexProfileFor(t *testing.T) {
	for mode, want := range map[string][2]string{
		"plan":              {":read-only", "Read Only"},
		"default":           {":workspace", "Ask for approval"},
		"acceptEdits":       {":workspace", "Ask for approval"},
		"auto":              {":approve-for-me", "Approve for me"},
		"bypassPermissions": {":danger-full-access", "Full Access"},
		"nonsense":          {"", ""},
	} {
		if id, label := CodexProfileFor(mode); id != want[0] || label != want[1] {
			t.Errorf("%s: %q %q", mode, id, label)
		}
	}
	if CodexProfileID(":approve-for-me") != ":workspace" || CodexProfileID(":read-only") != ":read-only" {
		t.Fatal("aliases")
	}
	auto := CodexState{ApprovalPolicy: "on-request", ApprovalsReviewer: "auto_review", PermissionProfile: ":workspace"}
	if !CodexModeMatches(auto, "auto") || CodexModeMatches(auto, "default") || CodexModeMatches(auto, "plan") {
		t.Fatal("matches auto")
	}
	full := CodexState{ApprovalPolicy: "on-request", PermissionProfile: ":danger-full-access"}
	if CodexModeMatches(full, "bypassPermissions") {
		t.Fatal("full access still asking is not bypass")
	}
	full.ApprovalPolicy = "never"
	if !CodexModeMatches(full, "bypassPermissions") {
		t.Fatal("full access")
	}
}

func TestCodexNewLine(t *testing.T) {
	box := "\n› Ask Codex to do anything\n\n  GPT-6.2-Sol default · /w\n"
	req := func(s string) bool { return strings.Contains(s, "Permission selection requested: Full Access") }
	before := "• Permission selection requested: Full Access\n■ Unknown permission profile `:x`." + box
	if _, ok := CodexNewLine(before, before, req); ok {
		t.Fatal("an old line read as new")
	}
	now := before[:len(before)-len(box)] + "\n• Permission selection requested: Full Access" + box
	if line, ok := CodexNewLine(before, now, req); !ok || line != "Permission selection requested: Full Access" {
		t.Fatalf("new line %q %v", line, ok)
	}
	// Scrolled: the old one gone off the top, the new one last.
	scrolled := "■ Unknown permission profile `:x`.\n• Permission selection requested: Full Access" + box
	if _, ok := CodexNewLine(before, scrolled, req); !ok {
		t.Fatal("a new last line after a scroll")
	}
	if CodexPlanMode(box) || !CodexPlanMode(box+"  ← for agents · ? for shortcuts      Plan mode (shift+tab to cycle)\n") {
		t.Fatal("plan footer")
	}
}

func TestCodexModeMatchesWithoutProfile(t *testing.T) {
	ws := CodexState{ApprovalPolicy: "on-request", ApprovalsReviewer: "user", SandboxType: "workspace-write", Collab: "plan"}
	for mode, want := range map[string]bool{"default": true, "acceptEdits": true, "auto": false, "plan": false, "bypassPermissions": false} {
		if got := CodexModeMatches(ws, mode); got != want {
			t.Errorf("workspace %s: %v", mode, got)
		}
	}
	ro := CodexState{ApprovalPolicy: "on-request", ApprovalsReviewer: "user", SandboxType: "read-only"}
	if !CodexModeMatches(ro, "plan") || CodexModeMatches(ro, "default") {
		t.Error("read-only")
	}
	if CodexModeMatches(CodexState{}, "default") {
		t.Error("nothing known matched")
	}
}
