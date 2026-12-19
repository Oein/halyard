package main

import (
	"errors"
	"strings"
	"testing"
)

func TestExternalWarnings(t *testing.T) {
	resolve := func(m map[string][]string) func(string) ([]string, error) {
		return func(h string) ([]string, error) {
			if a, ok := m[h]; ok {
				return a, nil
			}
			return nil, errors.New("no such host")
		}
	}
	for _, c := range []struct {
		host string
		dns  map[string][]string
		want string // substring of the only warning, "" for none
	}{
		{"203.0.113.9", nil, ""},
		{"my.example.org", map[string][]string{"my.example.org": {"203.0.113.9"}}, ""},
		{"my.example.org", nil, "does not resolve"},
		{"192.168.1.5", nil, "private"},
		{"100.64.3.2", nil, "carrier-grade"},
		{"my.example.org", map[string][]string{"my.example.org": {"100.100.1.1"}}, "carrier-grade"},
		{"2001:db8::1", nil, ""},
		{"fd00::1", nil, "private"},
	} {
		got := externalWarnings(c.host, resolve(c.dns))
		if c.want == "" && len(got) != 0 || c.want != "" && (len(got) != 1 || !strings.Contains(got[0], c.want)) {
			t.Errorf("%s: %q, want %q", c.host, got, c.want)
		}
	}
}
