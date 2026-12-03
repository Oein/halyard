package main

import (
	"fmt"
	"os"
	"os/exec"
	"os/user"
	"path/filepath"
	"runtime"
	"strings"

	"remotecl/server/internal/config"
)

// On Windows the Claude Code installer puts claude in ~/.local/bin and
// leaves adding it to PATH to the user; sailboat looks there too.
func init() {
	if runtime.GOOS != "windows" {
		return
	}
	home, err := os.UserHomeDir()
	if err != nil {
		return
	}
	bin := filepath.Join(home, ".local", "bin")
	if _, err := os.Stat(filepath.Join(bin, "claude.exe")); err != nil {
		return
	}
	path := os.Getenv("PATH")
	for _, d := range filepath.SplitList(path) {
		if strings.EqualFold(filepath.Clean(d), bin) {
			return
		}
	}
	os.Setenv("PATH", bin+string(os.PathListSeparator)+path)
}

// installWindowsTask registers sailboat as a scheduled task that starts at
// boot and runs in the background as this user, with no window and no
// stored password (an S4U task), restarting if it stops.
func installWindowsTask(self string) error {
	u, err := user.Current()
	if err != nil {
		return err
	}
	q := func(s string) string { return "'" + strings.ReplaceAll(s, "'", "''") + "'" }
	logPath := filepath.Join(config.DataDir(), "rcld.log")
	if err := os.MkdirAll(filepath.Dir(logPath), 0o700); err != nil {
		return err
	}
	script := strings.Join([]string{
		"$ErrorActionPreference = 'Stop'",
		// Through cmd, so the log has somewhere to go.
		"$a = New-ScheduledTaskAction -Execute 'cmd.exe' -Argument " + q(`/c ""`+self+`" serve >> "`+logPath+`" 2>&1"`) + " -WorkingDirectory " + q(filepath.Dir(self)),
		"$t = New-ScheduledTaskTrigger -AtStartup",
		"$p = New-ScheduledTaskPrincipal -UserId " + q(u.Username) + " -LogonType S4U -RunLevel Limited",
		"$s = New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -MultipleInstances IgnoreNew",
		"Register-ScheduledTask -TaskName 'sailboat' -Action $a -Trigger $t -Principal $p -Settings $s -Force | Out-Null",
		"$legacy = Get-ScheduledTask -TaskName 'rcld' -ErrorAction SilentlyContinue; if ($legacy) { if ($legacy.State -eq 'Running') { Stop-ScheduledTask -InputObject $legacy }; Disable-ScheduledTask -InputObject $legacy | Out-Null }",
	}, "; ")
	out, err := exec.Command("powershell", "-NoProfile", "-NonInteractive", "-Command", script).CombinedOutput()
	if err != nil {
		return fmt.Errorf("registering the task: %v: %s (it needs an administrator PowerShell)", err, strings.TrimSpace(string(out)))
	}
	fmt.Printf("registered the scheduled task \"sailboat\": it runs %s serve at every boot, in the background, as %s, logging to %s.\n\nStart it now:\n  Start-ScheduledTask sailboat\n\nThen pair a device:\n  sailboat pair\n", self, u.Username, logPath)
	return nil
}
