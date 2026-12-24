package session

import (
	"net/http"
	"path/filepath"
	"strings"
	"unicode/utf8"
)

// composeHangul composes decomposed Hangul (conjoining jamo, as NFD leaves
// it) into syllables. iOS and macOS hand file names over decomposed; a
// name kept that way on disk is not the path Claude Code is given (the
// message's text is composed), so the file "is not there".
func composeHangul(s string) string {
	if !strings.ContainsFunc(s, func(r rune) bool { return r >= 0x1100 && r <= 0x11ff }) {
		return s
	}
	rs := []rune(s)
	out := make([]rune, 0, len(rs))
	isV := func(i int) bool { return i < len(rs) && rs[i] >= 0x1161 && rs[i] <= 0x1175 }
	isT := func(i int) bool { return i < len(rs) && rs[i] >= 0x11a8 && rs[i] <= 0x11c2 }
	for i := 0; i < len(rs); i++ {
		r := rs[i]
		switch {
		case r >= 0x1100 && r <= 0x1112 && isV(i+1):
			syl := 0xac00 + ((r-0x1100)*21+(rs[i+1]-0x1161))*28
			i++
			if isT(i + 1) {
				syl += rs[i+1] - 0x11a7
				i++
			}
			out = append(out, syl)
		case r >= 0xac00 && r <= 0xd7a3 && (r-0xac00)%28 == 0 && isT(i+1):
			out = append(out, r+rs[i+1]-0x11a7)
			i++
		default:
			out = append(out, r)
		}
	}
	return string(out)
}

// uploadName is the name an upload is kept under: Hangul composed, and
// with the extension its first bytes show when it has none of that type
// (a phone's photo can come as "스크린샷, 2026-12-01 오후 6.42.50", which
// neither the app nor Claude would take for an image).
func uploadName(name string, head []byte) string {
	name = composeHangul(name)
	exts := map[string][]string{
		"image/png":       {".png"},
		"image/jpeg":      {".jpg", ".jpeg", ".jpe", ".jfif"},
		"image/gif":       {".gif"},
		"image/webp":      {".webp"},
		"application/pdf": {".pdf"},
		"video/mp4":       {".mp4", ".m4v", ".mov", ".m4a"},
	}
	want, ok := exts[http.DetectContentType(head)]
	if !ok {
		return name
	}
	has := strings.ToLower(filepath.Ext(name))
	for _, e := range want {
		if has == e {
			return name
		}
	}
	return name + want[0]
}

// fitUploadName leaves room for the ID and staging suffix on filesystems
// with a 255-byte component limit.
func fitUploadName(name string, limit int) string {
	if len(name) <= limit {
		return name
	}
	ext := filepath.Ext(name)
	if len(ext) >= limit {
		ext = ""
	}
	end := limit - len(ext)
	for !utf8.RuneStart(name[end]) {
		end--
	}
	return name[:end] + ext
}
