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
