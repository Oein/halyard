package claude

import "testing"

// Screens drawn by Claude Code 2.1.319.
const rewindList = `● two
▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔
   Rewind
   Restore the code and/or conversation to the point before…
     ↑ 1 more
     Change file.txt to contain v2, then reply with just: two
     file.txt +1 -1
   ❯ Reply with just the word: three
     No code changes
     ↓ 1 more
   Enter to continue · Esc to cancel`

const rewindConfirm = `   Rewind
   Confirm you want to restore to the point before you sent this message:
   │ Reply with just the word: two
   │ second line of it
   │ (7s ago)
   This message and everything after it will be removed.
   The code will be unchanged.
   ❯ 1. Restore conversation
     2. Summarize from here
     3. Summarize up to here
     4. Never mind`

func TestRewindScreens(t *testing.T) {
	sel, ok := RewindSelected(rewindList)
	if !ok || sel != "Reply with just the word: three" {
		t.Fatalf("%q %v", sel, ok)
	}
	if _, ok := RewindSelected("❯ hello\n"); ok {
		t.Fatal("no list")
	}
	q, opts, cur, ok := RewindConfirm(rewindConfirm)
	if !ok || q != "Reply with just the word: two" || cur != 0 || len(opts) != 4 || opts[0] != RestoreConversation {
		t.Fatalf("%q %q %d %v", q, opts, cur, ok)
	}
	if !SameStart("Reply with just the word: two…", "Reply with just the word: two\nsecond line of it") {
		t.Fatal("cut first line")
	}
	if SameStart("Reply with just the word: two", "Reply with just the word: twofold") {
		t.Fatal("another prompt")
	}
}
