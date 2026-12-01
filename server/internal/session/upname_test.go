package session

import "testing"

func TestUploadName(t *testing.T) {
	nfd := "스크린샷, 2026-12-02 오전 2.56.42"
	png := []byte("\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR")
	for _, c := range []struct {
		in, want string
		head     []byte
	}{
		{nfd, "스크린샷, 2026-12-02 오전 2.56.42.png", png},
		{"shot.PNG", "shot.PNG", png},
		{"a.jpeg", "a.jpeg", []byte("\xff\xd8\xff\xe0")},
		{"보고서.pdf", "보고서.pdf", []byte("%PDF-1.4")},
		{"doc", "doc.pdf", []byte("%PDF-1.4")},
		{"notes.txt", "notes.txt", []byte("hello")},
		{"이미 조합됨.md", "이미 조합됨.md", []byte("# x")},
	} {
		if got := uploadName(c.in, c.head); got != c.want {
			t.Errorf("uploadName(%q) = %q, want %q", c.in, got, c.want)
		}
	}
}
