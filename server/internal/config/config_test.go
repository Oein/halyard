package config

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func installClaude(t *testing.T, path string) {
	t.Helper()
	if err := os.WriteFile(path, []byte("#!/bin/sh\n"), 0o755); err != nil {
		t.Fatal(err)
	}
}

func TestClaudeNeverInstalledFailsAtOnce(t *testing.T) {
	t.Setenv("PATH", t.TempDir())
	start := time.Now()
	if _, err := new(Config).Claude(); err == nil {
		t.Fatal("found a claude that is not there")
	}
	if d := time.Since(start); d > time.Second {
		t.Fatalf("took %s", d)
	}
}

func TestClaudeWaitsOutAnUpdate(t *testing.T) {
	dir := t.TempDir()
	t.Setenv("PATH", dir)
	bin := filepath.Join(dir, "claude")
	installClaude(t, bin)
	c := new(Config)
	if _, err := c.Claude(); err != nil {
		t.Fatal(err)
	}
	if err := os.Remove(bin); err != nil {
		t.Fatal(err)
	}
	time.AfterFunc(500*time.Millisecond, func() { installClaude(t, bin) })
	got, err := c.Claude()
	if err != nil {
		t.Fatal(err)
	}
	if got != bin {
		t.Fatalf("got %s", got)
	}
}

func TestClaudeGivesUpWhenItStaysGone(t *testing.T) {
	old := claudeUpdateWait
	claudeUpdateWait = 300 * time.Millisecond
	t.Cleanup(func() { claudeUpdateWait = old })
	dir := t.TempDir()
	t.Setenv("PATH", dir)
	bin := filepath.Join(dir, "claude")
	installClaude(t, bin)
	c := new(Config)
	if _, err := c.Claude(); err != nil {
		t.Fatal(err)
	}
	if err := os.Remove(bin); err != nil {
		t.Fatal(err)
	}
	if _, err := c.Claude(); err == nil || !strings.Contains(err.Error(), "다시 시도") {
		t.Fatalf("got %v", err)
	}
}

func TestLANOption(t *testing.T) {
	for _, tc := range []struct {
		mode, listen  string
		lan           bool
		enabled       bool
		bind, service string
	}{
		{TunnelQuick, "127.0.0.1:7878", false, false, "127.0.0.1:7878", "127.0.0.1:7878"},
		{TunnelQuick, "127.0.0.1:7878", true, true, "0.0.0.0:7878", "127.0.0.1:7878"},
		{TunnelNamed, "127.0.0.1:9000", true, true, "0.0.0.0:9000", "127.0.0.1:9000"},
		{TunnelNamed, "0.0.0.0:9000", true, true, "0.0.0.0:9000", "127.0.0.1:9000"},
		// Direct and none have no tunnel to be beside: the option does nothing.
		{TunnelDirect, "127.0.0.1:7878", true, false, "127.0.0.1:7878", "127.0.0.1:7878"},
		{TunnelNone, "127.0.0.1:7878", true, false, "127.0.0.1:7878", "127.0.0.1:7878"},
	} {
		c := Config{ListenAddr: tc.listen, Tunnel: Tunnel{Mode: tc.mode, LAN: tc.lan}}
		if c.LANEnabled() != tc.enabled || c.BindAddr() != tc.bind || c.ServiceAddr() != tc.service {
			t.Errorf("%+v: enabled %v bind %s service %s", tc, c.LANEnabled(), c.BindAddr(), c.ServiceAddr())
		}
	}
}

// Configs written before the option have none, and a config without it is
// written without it.
func TestLANOptionIsOffByDefaultAndBackCompatible(t *testing.T) {
	t.Setenv("RCLD_CONFIG_DIR", t.TempDir())
	t.Setenv("RCLD_DATA_DIR", t.TempDir())
	c, err := Load()
	if err != nil {
		t.Fatal(err)
	}
	if c.Tunnel.LAN {
		t.Fatal("on by default")
	}
	b, _ := os.ReadFile(c.Path())
	if strings.Contains(string(b), "lan") {
		t.Fatalf("saved config mentions it: %s", b)
	}
	c.Tunnel.LAN = true
	if err := c.Save(); err != nil {
		t.Fatal(err)
	}
	again, err := Load()
	if err != nil || !again.Tunnel.LAN {
		t.Fatalf("%v %+v", err, again.Tunnel)
	}
}

func TestParseExternal(t *testing.T) {
	for in, want := range map[string]string{
		"my.example.org:7878":    "my.example.org:7878",
		" My.Example.ORG.:443 ":  "my.example.org:443",
		"203.0.113.7:8080":       "203.0.113.7:8080",
		"[2001:db8::1]:7878":     "[2001:db8::1]:7878",
		"[2001:DB8:0:0::1]:7878": "[2001:db8::1]:7878",
		"nas:7878":               "nas:7878",
		"a-b.example.org:65535":  "a-b.example.org:65535",
	} {
		got, err := ParseExternal(in)
		if err != nil || got != want {
			t.Errorf("%q: %q, %v; want %q", in, got, err, want)
		}
	}
	for _, in := range []string{
		"", "my.example.org", "my.example.org:", "my.example.org:0", "my.example.org:65536", "my.example.org:78x",
		"http://my.example.org:7878", "my.example.org:7878/", "user@my.example.org:7878", "my.example.org:7878 x",
		"2001:db8::1:7878", ":7878", "0.0.0.0:7878", "127.0.0.1:7878", "[::1]:7878", "-a.example.org:1",
		"a..example.org:1", "ex ample.org:1", "ex_ample.org:1", "[fe80::1%eth0]:7878", "my.example.org:07878",
	} {
		if got, err := ParseExternal(in); err == nil {
			t.Errorf("%q accepted as %q", in, got)
		}
	}
}

func TestExternalOption(t *testing.T) {
	for _, tc := range []struct {
		mode, listen, ext, lanAddr string
		lan                        bool
		want, bind                 string
	}{
		{TunnelQuick, "127.0.0.1:7878", "my.example.org:9000", "", false, "my.example.org:9000", "0.0.0.0:7878"},
		{TunnelNamed, "127.0.0.1:7878", "my.example.org:9000", "", true, "my.example.org:9000", "0.0.0.0:7878"},
		{TunnelQuick, "127.0.0.1:7878", "", "", false, "", "127.0.0.1:7878"},
		// Without a tunnel it does nothing, and a value that is bad is off.
		{TunnelDirect, "127.0.0.1:7878", "my.example.org:9000", "", false, "", "127.0.0.1:7878"},
		{TunnelNone, "127.0.0.1:7878", "my.example.org:9000", "", false, "", "127.0.0.1:7878"},
		{TunnelQuick, "127.0.0.1:7878", "http://my.example.org", "", false, "", "127.0.0.1:7878"},
	} {
		c := Config{ListenAddr: tc.listen, Tunnel: Tunnel{Mode: tc.mode, LAN: tc.lan, External: tc.ext}}
		if c.ExternalAddr() != tc.want || c.BindAddr() != tc.bind {
			t.Errorf("%+v: external %q bind %s", tc, c.ExternalAddr(), c.BindAddr())
		}
	}
}

func TestExternalOptionIsOffByDefaultAndBackCompatible(t *testing.T) {
	t.Setenv("RCLD_CONFIG_DIR", t.TempDir())
	t.Setenv("RCLD_DATA_DIR", t.TempDir())
	c, err := Load()
	if err != nil {
		t.Fatal(err)
	}
	b, _ := os.ReadFile(c.Path())
	if c.Tunnel.External != "" || strings.Contains(string(b), "external") {
		t.Fatalf("on by default: %s", b)
	}
	c.Tunnel.External = "my.example.org:7878"
	if err := c.Save(); err != nil {
		t.Fatal(err)
	}
	again, err := Load()
	if err != nil || again.Tunnel.External != "my.example.org:7878" {
		t.Fatalf("%v %+v", err, again.Tunnel)
	}
}
