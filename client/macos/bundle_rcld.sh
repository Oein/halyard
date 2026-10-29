#!/bin/sh
# Xcode build phase: puts rcld (both architectures) in the app's Resources
# for "이 Mac에서 실행". Builds it with Go when Go is installed, otherwise
# uses dist/rcld-darwin-* from "make darwin".
root="$PROJECT_DIR/../.."
dest="$BUILT_PRODUCTS_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH"
go=$(command -v go || ls /opt/homebrew/bin/go /usr/local/go/bin/go /usr/local/bin/go 2>/dev/null | head -n 1)
version=$(git -C "$root" describe --tags --always --dirty 2>/dev/null || echo dev)
mkdir -p "$dest"
for arch in arm64 amd64; do
  out="$dest/rcld-darwin-$arch"
  if [ -n "$go" ]; then
    (cd "$root/server" && CGO_ENABLED=0 GOOS=darwin GOARCH=$arch "$go" build -trimpath \
      -ldflags "-s -w -X main.version=$version" -o "$out" ./cmd/rcld) || exit 1
  elif [ -f "$root/dist/rcld-darwin-$arch" ]; then
    cp "$root/dist/rcld-darwin-$arch" "$out"
  else
    echo "warning: rcld-darwin-$arch not bundled; install Go or run make darwin"
  fi
done
