// Command sailboat is the remote-cl server: it runs Claude Code sessions on
// this machine and serves them to the remote-cl app.
package main

import (
	"fmt"
	"os"
	"remotecl/server/internal/ipc"
	"remotecl/server/internal/sail"
	"strings"
)

// version is set at build time with -ldflags "-X main.version=…".
var version = "dev"

const usage = `sailboat — the server for Halyard

Usage:
  sailboat serve                 run the server (foreground)
  sailboat pair [-ttl 5m -uses 1 -link] show a QR code to pair new devices
  sailboat devices [revoke ID]   list paired devices, or revoke one
  sailboat status                show what the running server is doing
  sailboat reload                apply a changed listen address or tunnel, keeping sessions
  sailboat tunnel [named|quick]  show or change how devices reach this server (your own domain: named)
  sailboat plugin list|install DIR|remove ID   manage server extensions (restart after changes)
  sailboat doctor                check that everything sailboat needs is in place
  sailboat service install [--system]  install a systemd service (on Windows, a scheduled task)
  sailboat install-cloudflared   download cloudflared into sailboat's data directory
  sailboat dev chat [flags]      talk to a session from the terminal (testing)
  sailboat version

Internal (run by Claude Code):
  sailboat hook <event>
  sailboat statusline
  sailboat sail <spec>      (Docker mode: a session's container)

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
		// sailboat hook <event> [<socket> <session> <token>]
		if len(args) != 1 && len(args) != 4 {
			fatal("usage: sailboat hook <event> [<socket> <session> <token>]")
		}
		runHook(args[0], args[1:])
		return
	case "statusline":
		runStatusline(args)
		return
	case "mcp":
		runMCP(args)
		return
	case "sail":
		// sailboat sail <spec>: a Docker mode session's terminal.
		if len(args) != 1 {
			fatal("usage: sailboat sail <spec>")
		}
		spec, err := sail.Read(args[0])
		if err != nil {
			fatal(err.Error())
		}
		os.Exit(sail.Run(spec))
	case sail.IdleCommand:
		sail.Idle()
		return
	case sail.DialCommand:
		os.Exit(sail.DialMain(args))
	case "pair":
		err = pair(args)
	case "devices":
		err = devices(args)
	case "status":
		err = status()
	case "reload":
		// The desktop app, after changing how devices reach this sailboat.
		err = call(ipc.OpReload, "", nil)
	case "tunnel":
		err = tunnelCmd(args)
	case "plugin":
		err = pluginCmd(args)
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
			fatal("usage: sailboat dev chat|screen|events [flags]")
		}
	case "version", "--version", "-v":
		fmt.Println("sailboat", version)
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
	fmt.Fprintln(os.Stderr, "sailboat: "+strings.TrimSpace(msg))
	os.Exit(1)
}
