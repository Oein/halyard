// Command rcld is the remote-cl server: it runs Claude Code sessions on
// this machine and serves them to the remote-cl app.
package main

import (
	"fmt"
	"os"
	"remotecl/server/internal/ipc"
	"strings"
)

// version is set at build time with -ldflags "-X main.version=…".
var version = "dev"

const usage = `rcld — remote-cl server for Claude Code

Usage:
  rcld serve                 run the server (foreground)
  rcld pair [-ttl 5m -uses 1 -link] show a QR code to pair new devices
  rcld devices [revoke ID]   list paired devices, or revoke one
  rcld status                show what the running server is doing
  rcld reload                apply a changed listen address or tunnel, keeping sessions
  rcld doctor                check that everything rcld needs is in place
  rcld service install [--system]  install a systemd service (on Windows, a scheduled task)
  rcld install-cloudflared   download cloudflared into rcld's data directory
  rcld dev chat [flags]      talk to a session from the terminal (testing)
  rcld version

Internal (run by Claude Code):
  rcld hook <event>
  rcld statusline

Configuration: ~/.config/rcld/config.json (created on first run).
`

func main() {
	if len(os.Args) < 2 {
		fmt.Print(usage)
		os.Exit(2)
	}
	cmd, args := os.Args[1], os.Args[2:]
	var err error
	switch cmd {
	case "serve":
		err = serve(args)
	case "hook":
		// rcld hook <event> [<socket> <session> <token>]
		if len(args) != 1 && len(args) != 4 {
			fatal("usage: rcld hook <event> [<socket> <session> <token>]")
		}
		runHook(args[0], args[1:])
		return
	case "statusline":
		runStatusline(args)
		return
	case "mcp":
		runMCP(args)
		return
	case "pair":
		err = pair(args)
	case "devices":
		err = devices(args)
	case "status":
		err = status()
	case "reload":
		// The desktop app, after changing how devices reach this rcld.
		err = call(ipc.OpReload, "", nil)
	case "doctor":
		err = doctor()
	case "service":
		err = service(args)
	case "install-cloudflared":
		err = installCloudflared()
	case "dev":
		switch {
		case len(args) > 0 && args[0] == "chat":
			err = devChat(args[1:])
		case len(args) > 0 && args[0] == "screen":
			err = devScreen(args[1:])
		case len(args) > 0 && args[0] == "events":
			err = devEvents(args[1:])
		default:
			fatal("usage: rcld dev chat|screen|events [flags]")
		}
	case "version", "--version", "-v":
		fmt.Println("rcld", version)
	case "help", "--help", "-h":
		fmt.Print(usage)
	default:
		fmt.Fprintf(os.Stderr, "unknown command %q\n\n%s", cmd, usage)
		os.Exit(2)
	}
	if err != nil {
		fatal(err.Error())
	}
}

func fatal(msg string) {
	fmt.Fprintln(os.Stderr, "rcld: "+strings.TrimSpace(msg))
	os.Exit(1)
}
