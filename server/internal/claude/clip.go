package claude

// ClipResult shortens a tool result as Claude Code's are, for other
// agents' transcripts.
func ClipResult(text string) (string, bool) {
	if len(text) <= maxResultText {
		return text, false
	}
	return cut(text, maxResultText), true
}

// ClipInput is truncateInput for other agents' tool calls.
func ClipInput(raw []byte) ([]byte, bool) { return truncateInput(raw) }
