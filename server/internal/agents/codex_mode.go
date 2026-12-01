package agents

// Codex's permissions are a profile (":read-only", ":workspace",
// ":danger-full-access"), who reviews its approval requests (the user, or
// its auto-reviewer) and when it asks (approval_policy). Its /permissions
// command switches them in a running thread; the app shows them as
// Claude Code's permission modes.

// CodexProfileFor is the /permissions argument for an app mode, and the
// label Codex prints for it ("• Permission selection requested: <label>").
// ":approve-for-me" is Codex's alias for :workspace reviewed by its
// auto-reviewer. "" for a mode it has no profile for.
func CodexProfileFor(mode string) (id, label string) {
	switch mode {
	case "plan":
		return ":read-only", "Read Only"
	case "default", "acceptEdits":
		return ":workspace", "Ask for approval"
	case "auto":
		return ":approve-for-me", "Approve for me"
	case "bypassPermissions":
		return ":danger-full-access", "Full Access"
	}
	return "", ""
}

// CodexProfileID resolves /permissions' aliases to the profile Codex
// records: :approve-for-me and :ask-for-approval are :workspace.
func CodexProfileID(id string) string {
	switch id {
	case ":approve-for-me", ":ask-for-approval":
		return ":workspace"
	}
	return id
}

// CodexModeMatches tells whether Codex's state st is already app mode
// mode's permissions (Plan collaboration aside).
func CodexModeMatches(st CodexState, mode string) bool {
	if st.PermissionProfile == "" {
		// Started with flags, no named profile: its sandbox and policy.
		st.Collab = ""
		return st.SandboxType != "" && CodexModeFrom(st, mode) == mode
	}
	id, _ := CodexProfileFor(mode)
	if id == "" || st.PermissionProfile != CodexProfileID(id) {
		return false
	}
	switch mode {
	case "auto":
		return st.ApprovalsReviewer == "auto_review"
	case "default", "acceptEdits":
		return st.ApprovalsReviewer != "auto_review"
	case "bypassPermissions":
		return st.ApprovalPolicy == "never"
	}
	return true
}

// CodexModeFrom is the app mode Codex's state tells; prev is the mode
// shown so far, kept where Codex has no difference ("default" and
// "acceptEdits" are both its workspace profile). "" when the state tells
// none.
func CodexModeFrom(st CodexState, prev string) string {
	if st.Collab == "plan" {
		return "plan"
	}
	workspace := func() string {
		if st.ApprovalsReviewer == "auto_review" {
			return "auto"
		}
		if prev == "default" || prev == "acceptEdits" {
			return prev
		}
		return "default"
	}
	switch st.PermissionProfile {
	case ":danger-full-access":
		return "bypassPermissions"
	case ":read-only":
		return "plan"
	case ":workspace":
		return workspace()
	case "":
	default:
		return "" // a profile of the user's own: none of the app's modes
	}
	// Older rollouts tell the sandbox and the approval policy only.
	switch {
	case st.SandboxType == "danger-full-access" || st.ApprovalPolicy == "never":
		return "bypassPermissions"
	case st.SandboxType == "read-only":
		return "plan"
	case st.ApprovalsReviewer == "auto_review":
		return "auto"
	case st.SandboxType == "workspace-write":
		return workspace()
	}
	return ""
}
