GO ?= $(shell command -v go || echo /usr/local/go/bin/go)
VERSION ?= $(shell git describe --tags --always --dirty 2>/dev/null || echo dev)
LDFLAGS := -s -w -X main.version=$(VERSION)

.PHONY: rcld test test-server test-client release darwin clean

rcld:
	cd server && CGO_ENABLED=0 $(GO) build -trimpath -ldflags "$(LDFLAGS)" -o rcld ./cmd/rcld

test: test-server test-client

test-server:
	cd server && $(GO) vet ./... && $(GO) test -race ./...

# The interop tests drive a freshly built rcld.
test-client: rcld
	cd client && flutter analyze --no-fatal-infos && RCLD_BIN=$(CURDIR)/server/rcld flutter test

release:
	mkdir -p dist
	cd server && for arch in amd64 arm64; do \
		CGO_ENABLED=0 GOOS=linux GOARCH=$$arch $(GO) build -trimpath -ldflags "$(LDFLAGS)" -o ../dist/rcld-linux-$$arch ./cmd/rcld; \
	done

# The rcld the macOS app bundles (client/macos/bundle_rcld.sh uses these
# when Go is not installed on the Mac that builds the app).
darwin:
	mkdir -p dist
	cd server && for arch in amd64 arm64; do \
		CGO_ENABLED=0 GOOS=darwin GOARCH=$$arch $(GO) build -trimpath -ldflags "$(LDFLAGS)" -o ../dist/rcld-darwin-$$arch ./cmd/rcld; \
	done

clean:
	rm -rf dist server/rcld client/build
