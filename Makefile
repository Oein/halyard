GO ?= $(shell command -v go || echo /usr/local/go/bin/go)
VERSION ?= $(shell git describe --tags --always --dirty 2>/dev/null || echo dev)
LDFLAGS := -s -w -X main.version=$(VERSION)

.PHONY: sailboat rcld web test test-server test-client release darwin clean

sailboat:
	cd server && CGO_ENABLED=0 $(GO) build -trimpath -ldflags "$(LDFLAGS)" -o sailboat ./cmd/sailboat

# The app built for the web, which the server shows guests at /share (a
# shared session or project opened in a browser). It goes into the server
# as files to embed, so build it before sailboat: "make web sailboat". A
# server built without it serves a small stand-in page instead. Only what a
# browser loads is kept, compressed.
WEBAPP := server/internal/api/web/app
web:
	cd client && flutter build web --release --base-href /share/ --no-web-resources-cdn --no-wasm-dry-run $$(../scripts/app_version.sh)
	rm -rf $(WEBAPP)
	mkdir -p $(WEBAPP)/canvaskit/chromium
	cd client/build/web && cp -r index.html flutter_bootstrap.js flutter.js main.dart.js manifest.json favicon.png version.json icons assets $(CURDIR)/$(WEBAPP)/
	cd client/build/web/canvaskit && cp canvaskit.js canvaskit.wasm $(CURDIR)/$(WEBAPP)/canvaskit/ && cp chromium/canvaskit.js chromium/canvaskit.wasm $(CURDIR)/$(WEBAPP)/canvaskit/chromium/
	find $(WEBAPP) -type f \( -name '*.js' -o -name '*.wasm' -o -name '*.json' -o -name '*.ttf' -o -name '*.otf' -o -name '*.bin' -o -name '*.frag' \) -size +1k -exec gzip -9 {} +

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
	rm -rf dist server/sailboat server/rcld client/build $(WEBAPP)
