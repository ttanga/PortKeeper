# Acceptance gates
Baseline existing Go and React tests/build before changes; record failures. Go unit/integration/race tests where supported; actual curl SHA-256 challenge, replay and concurrent replay, expiry/restart, wrong secret/URI/method, revoked client, unauthorized port, malformed headers, proxy spoofing, IPv4/IPv6, rate limit, no admin access using Digest or Legacy. Test legacy old URLs, optional/required IDs, duplicate IDs, rotation/disable, migration preserving GUIDs and active grants, duplicate port aliases, permanent CIDRs and rollback. Test atomic permission updates from both views, concurrent edits, restart persistence, no secret logging. Signed admin tests for canonicalization, tamper, replay, cross-server, revocation, TLS validation. Installer/updater tests in isolated Linux VM/container or fake systemd/firewall harness; distinguish mocks from real privileged tests; bad signature/checksum, wrong arch, interrupted update, concurrent start, restart failure, rollback, migration and retained grants. Never touch host firewall or production VPS. React tests/build and UI regression; Flutter format/analyze/test, widget tests, mocked transport, integration tests against local test server, Android debug build and iOS simulator build/run where available. Verify actual wireless device only if already connected and safe; no signing prompts. Test multi-server isolation, onboarding failures, quick access, permission edits, audit, update reconnect. Document manual acceptance checklist and actual results. No release-ready claim with failed or unexecuted critical security tests; explicitly list remaining device/VPS verification and release signing prerequisites.

Test manual grants IPv4/IPv6, invalid IP/CIDR, TTL bounds, persistence, renewal, revocation, shared IP, permanent CIDRs unaffected, rollback, audit, signed/browser auth and crafted Digest/Legacy requests; mobile and React UI.

## Reproduce the local integration checks

From the checkout root, build the embedded React bundle before compiling the Go browser fixture. Set the executable path to an installed Chromium browser. The fixture starts the real browser admin handler on loopback HTTPS with an isolated browser profile.

```sh
npm --prefix web/admin ci --ignore-scripts
npm --prefix web/admin run build
PORTKEEPER_TEST_CHROME='/Applications/Google Chrome.app/Contents/MacOS/Google Chrome' \
  go test -race -count=1 -v ./...
go vet ./...
```

Restore Flutter dependencies with `flutter pub get` from `mobile/`. Run `flutter analyze --no-pub` and `flutter test --no-pub` there. From the checkout root, set the Flutter executable and a booted simulator UUID to run native integration. The Go fixture provides loopback SSH and HTTPS, and the test uses the app's real platform key operations. The SSH fixture simulates the fixed remote shell output. The managed Linux fixture separately exercises the real scripts.

```sh
xcrun simctl list devices booted
PORTKEEPER_TEST_FLUTTER=/path/to/flutter/bin/flutter PORTKEEPER_TEST_IOS='<simulator-uuid>' \
  go test -count=1 -v -run TestFlutterLocalIntegration ./internal/portkeeper
```

## Reproduce managed Linux migration and rollback

Use an Ubuntu 24.04 Docker Desktop test image with `openssl` and `curl` installed from the Ubuntu package repositories. The harness uses real Linux binaries, filesystem ownership, OpenSSL verification and Unix-socket health checks. The local fixtures replace release downloads, systemd and firewall commands. Run it in an ephemeral container without networking, host firewall capabilities or a Docker socket mount. On Apple Silicon, build the arm64 binaries as shown.

```sh
docker build -t portkeeper-v2-test:ubuntu24.04 - <<'DOCKERFILE'
FROM ubuntu@sha256:562111b88caa79c71391c0c4d3c2114a7d5c35915c20561fd893cb1e07929e6b
RUN apt-get update && apt-get install -y --no-install-recommends openssl curl ca-certificates
DOCKERFILE
fixture=$(mktemp -d /private/tmp/portkeeper-v2-linux.XXXXXXXX)
cp deploy/tests/managed-linux.sh deploy/scripts/{install-release,update-release}.sh \
  deploy/systemd/{portkeeper.service,portkeeper-update.service,portkeeper-update.path,portkeeper-update.timer} \
  configs/config.example.yaml "$fixture/"
for version in v2.3.1 v2.3.2; do
  CGO_ENABLED=0 GOOS=linux GOARCH=arm64 go build -trimpath \
    -ldflags="-X github.com/ttanga/PortKeeper/internal/portkeeper.BuildVersion=$version" \
    -o "$fixture/portkeeper-$version" ./cmd/portkeeper
done
docker run --rm --init --network none --cap-drop NET_RAW \
  --mount "type=bind,src=$fixture,dst=/fixtures,readonly" \
  portkeeper-v2-test:ubuntu24.04 bash /fixtures/managed-linux.sh
```
