#!/bin/sh
# Installs sailboat for the current user: builds it, fetches cloudflared if
# needed, and registers a systemd user service.
#   ./scripts/install.sh            build from this checkout and install
#   ./scripts/install.sh --no-service
set -eu

root=$(cd "$(dirname "$0")/.." && pwd)
if [ "$(id -u)" = 0 ]; then
  bindir=${SAILBOAT_BINDIR:-${RCLD_BINDIR:-/usr/local/bin}}
else
  bindir=${SAILBOAT_BINDIR:-${RCLD_BINDIR:-$HOME/.local/bin}}
fi
service=1
for arg in "$@"; do
  case $arg in
    --no-service) service=0 ;;
    *) echo "unknown option: $arg" >&2; exit 2 ;;
  esac
done

if ! command -v claude >/dev/null 2>&1; then
  echo "note: claude is not in PATH. Claude Code sessions need it; other agents (Codex, ...) work without it." >&2
fi

if ! command -v go >/dev/null 2>&1; then
  if [ -x /usr/local/go/bin/go ]; then
    PATH=$PATH:/usr/local/go/bin
  else
    echo "Go 1.24+ is needed to build sailboat: https://go.dev/dl/" >&2
    exit 1
  fi
fi

echo "==> building sailboat"
mkdir -p "$bindir"
version=$(git -C "$root" describe --tags --always --dirty 2>/dev/null || echo dev)
(cd "$root/server" && CGO_ENABLED=0 go build -trimpath -ldflags "-s -w -X main.version=$version" -o "$bindir/sailboat" ./cmd/sailboat)
echo "    installed $bindir/sailboat ($version)"
if [ "$(uname -s)" = Darwin ]; then
  # Docker mode's containers are Linux: the sailboat that runs in them.
  for arch in arm64 amd64; do
    (cd "$root/server" && CGO_ENABLED=0 GOOS=linux GOARCH=$arch go build -trimpath -ldflags "-s -w -X main.version=$version" -o "$bindir/sailboat-linux-$arch" ./cmd/sailboat)
  done
fi

case ":$PATH:" in
  *":$bindir:"*) ;;
  *) echo "    note: add $bindir to your PATH" ;;
esac

if ! command -v cloudflared >/dev/null 2>&1 && [ ! -x "${XDG_DATA_HOME:-$HOME/.local/share}/rcld/bin/cloudflared" ]; then
  echo "==> installing cloudflared"
  "$bindir/sailboat" install-cloudflared
fi

wait_for_sailboat() {
  for attempt in 1 2 3 4 5; do
    if "$bindir/sailboat" status >/dev/null 2>&1; then
      return 0
    fi
    sleep 1
  done
  echo "Sailboat did not become ready. Check the service log." >&2
  return 1
}

start_service() {
  systemctl "$@" daemon-reload
  legacy=0
  if systemctl "$@" cat rcld.service >/dev/null 2>&1; then
    legacy=1
    systemctl "$@" stop rcld.service
  fi
  if systemctl "$@" enable sailboat.service && systemctl "$@" restart sailboat.service && wait_for_sailboat; then
    if [ "$legacy" = 1 ]; then
      systemctl "$@" disable rcld.service
    fi
  else
    systemctl "$@" disable --now sailboat.service || true
    if [ "$legacy" = 1 ]; then
      systemctl "$@" start rcld.service
    fi
    return 1
  fi
}

if [ "$service" = 1 ] && command -v systemctl >/dev/null 2>&1; then
  if systemctl --user show-environment >/dev/null 2>&1; then
    echo "==> installing the systemd user service"
    "$bindir/sailboat" service install >/dev/null
    start_service --user
  elif [ "$(id -u)" = 0 ]; then
    # No user session bus (a root shell on a server): use a system unit.
    echo "==> installing the systemd system service"
    "$bindir/sailboat" service install --system >/dev/null
    start_service
  else
    echo "    no systemd user session; run 'sailboat serve' yourself, or as root: sailboat service install --system" >&2
  fi
fi

echo "==> checking"
"$bindir/sailboat" doctor || true

cat <<MSG

Next:
  sailboat pair        show a QR code / link to pair the app (valid 5 minutes)
  sailboat status      see the public URL and running sessions
MSG

if [ "$(id -u)" != 0 ]; then
  echo
  echo "To keep sailboat running while you are logged out:"
  echo "  loginctl enable-linger $USER"
fi
