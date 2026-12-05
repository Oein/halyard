package tunnel

import (
	"encoding/base64"
	"testing"
)

func TestParseToken(t *testing.T) {
	tok := base64.StdEncoding.EncodeToString([]byte(`{"a":"acct","t":"7f0c8e4e-tunnel","s":"c2VjcmV0"}`))
	for _, in := range []string{
		tok,
		"  " + tok + "\n",
		"sudo cloudflared service install " + tok,
		"cloudflared.exe service install " + tok,
	} {
		got, err := ParseToken(in)
		if err != nil || got != tok {
			t.Errorf("ParseToken(%q) = %q, %v", in, got, err)
		}
	}
	for _, in := range []string{"", "cloudflared service install", "eyJub3QgYSB0b2tlbiJ9", base64.StdEncoding.EncodeToString([]byte(`{"a":"x"}`))} {
		if got, err := ParseToken(in); err == nil {
			t.Errorf("ParseToken(%q) = %q, want an error", in, got)
		}
	}
}

func TestHostname(t *testing.T) {
	for in, want := range map[string]string{
		"rcl.example.com":            "rcl.example.com",
		"https://RCL.example.com/":   "rcl.example.com",
		" rcl.example.com ":          "rcl.example.com",
		"http://a.b.example.co.kr//": "a.b.example.co.kr",
	} {
		if got, err := Hostname(in); err != nil || got != want {
			t.Errorf("Hostname(%q) = %q, %v; want %q", in, got, err, want)
		}
	}
	for _, in := range []string{"", "localhost", "rcl.example.com:8443", "rcl.example.com/path", "https://"} {
		if got, err := Hostname(in); err == nil {
			t.Errorf("Hostname(%q) = %q, want an error", in, got)
		}
	}
}
