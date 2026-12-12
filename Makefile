GO ?= $(shell command -v go || echo /usr/local/go/bin/go)
VERSION ?= $(shell git describe --tags --always --dirty 2>/dev/null || echo dev)
LDFLAGS := -s -w -X main.version=$(VERSION)

.PHONY: sailboat rcld test test-server test-client release darwin clean

sailboat:
	cd server && CGO_ENABLED=0 $(GO) build -trimpath -ldflags "$(LDFLAGS)" -o sailboat ./cmd/sailboat

# Compatibility for existing service update scripts.
rcld: sailboat
	cp server/sailboat server/rcld

test: test-server test-client

test-server:
	cd server && $(GO) vet ./... && $(GO) test -race ./...

# The interop tests drive a freshly built sailboat.
test-client: sailboat
	cd client && flutter analyze --no-fatal-infos && SAILBOAT_BIN=$(CURDIR)/server/sailboat flutter test

release:
	mkdir -p dist
	cd server && for arch in amd64 arm64; do \
		CGO_ENABLED=0 GOOS=linux GOARCH=$$arch $(GO) build -trimpath -ldflags "$(LDFLAGS)" -o ../dist/sailboat-linux-$$arch ./cmd/sailboat || exit 1; \
	done

# The sailboat the macOS app bundles (client/macos/bundle_sailboat.sh uses these
# when Go is not installed on the Mac that builds the app), with the Linux
# builds Docker mode runs in its containers there.
darwin: release
	mkdir -p dist
	cd server && for arch in amd64 arm64; do \
		CGO_ENABLED=0 GOOS=darwin GOARCH=$$arch $(GO) build -trimpath -ldflags "$(LDFLAGS)" -o ../dist/sailboat-darwin-$$arch ./cmd/sailboat || exit 1; \
	done

clean:
	rm -rf dist server/sailboat server/rcld client/build
