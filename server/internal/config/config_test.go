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
