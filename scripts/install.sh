#!/bin/sh
# Installs rcld for the current user: builds it, fetches cloudflared if
# needed, and registers a systemd user service.
#   ./scripts/install.sh            build from this checkout and install
#   ./scripts/install.sh --no-service
set -eu

root=$(cd "$(dirname "$0")/.." && pwd)
if [ "$(id -u)" = 0 ]; then
  bindir=${RCLD_BINDIR:-/usr/local/bin}
else
  bindir=${RCLD_BINDIR:-$HOME/.local/bin}
fi
service=1
for arg in "$@"; do
  case $arg in
    --no-service) service=0 ;;
    *) echo "unknown option: $arg" >&2; exit 2 ;;
  esac
done

if ! command -v claude >/dev/null 2>&1; then
  echo "warning: claude is not in PATH. Install Claude Code and log in before starting sessions." >&2
fi

if ! command -v go >/dev/null 2>&1; then
  if [ -x /usr/local/go/bin/go ]; then
    PATH=$PATH:/usr/local/go/bin
  else
    echo "Go 1.24+ is needed to build rcld: https://go.dev/dl/" >&2
    exit 1
  fi
fi

echo "==> building rcld"
mkdir -p "$bindir"
version=$(git -C "$root" describe --tags --always --dirty 2>/dev/null || echo dev)
(cd "$root/server" && CGO_ENABLED=0 go build -trimpath -ldflags "-s -w -X main.version=$version" -o "$bindir/rcld" ./cmd/rcld)
echo "    installed $bindir/rcld ($version)"

case ":$PATH:" in
  *":$bindir:"*) ;;
  *) echo "    note: add $bindir to your PATH" ;;
esac

if ! command -v cloudflared >/dev/null 2>&1 && [ ! -x "${XDG_DATA_HOME:-$HOME/.local/share}/rcld/bin/cloudflared" ]; then
  echo "==> installing cloudflared"
  "$bindir/rcld" install-cloudflared
fi

if [ "$service" = 1 ] && command -v systemctl >/dev/null 2>&1; then
  if systemctl --user show-environment >/dev/null 2>&1; then
    echo "==> installing the systemd user service"
    "$bindir/rcld" service install >/dev/null
    systemctl --user daemon-reload
    systemctl --user enable --now rcld
    systemctl --user restart rcld
  elif [ "$(id -u)" = 0 ]; then
    # No user session bus (a root shell on a server): use a system unit.
    echo "==> installing the systemd system service"
    "$bindir/rcld" service install --system >/dev/null
    systemctl daemon-reload
    systemctl enable --now rcld
    systemctl restart rcld
  else
    echo "    no systemd user session; run 'rcld serve' yourself, or as root: rcld service install --system" >&2
  fi
  sleep 3
fi

echo "==> checking"
"$bindir/rcld" doctor || true

cat <<MSG

Next:
  rcld pair        show a QR code / link to pair the app (valid 5 minutes)
  rcld status      see the public URL and running sessions
MSG

if [ "$(id -u)" != 0 ]; then
  echo
  echo "To keep rcld running while you are logged out:"
  echo "  loginctl enable-linger $USER"
fi
