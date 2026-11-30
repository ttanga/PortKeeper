# PortKeeper Mobile v2 progress

## Scope and compatibility

Resumed the existing implementation on `develop` at `21dfbed`. The initial handoff had Go API, React, Flutter and managed deployment changes in the working tree. The previous sandbox blocked registry access, a localhost listener, parts of the build caches and Git index writes. The earlier local SSH stub was only in an isolated copy. The application imports and locks the real DartSSH2 4.2.0 dependency, and the simulator integration exercises its SSH connection.

- Existing browser sign-in, YAML-backed administration, JSON transfer, single-port current-IP grants, countdowns, service links, CIDRs, rate limits, proxy settings and firewall apply were reviewed against the baseline. The compatibility API continues to accept old browser requests. The React editor sends a revision precondition to prevent overwriting changes from another browser or device.
- The public listener keeps Legacy links with per-alias opt-in, allowlist and rotation controls. Existing aliases on one TCP port acquire the same persisted port identity during migration. Digest and signed administrator keys use separate stores and authentication. Manual grants share the existing persistent temporary port/IP state and preserve a later expiry.
- React covers manual grants, permissions from the port and client views, one-time curl credentials, devices, audit and updates. Flutter covers parallel profiles, favorites and quick access, SSH enrollment, native device keys, the same administrative resources and a native curl config file share. A new install over SSH requires a verified installer hash and a provisioned release trust key.
- The updater validates signed version-bound checksums and ELF architecture, uses a fixed request protocol, checks the actual daemon over its local health socket and can recover after a failed start or interruption. The browser credential file remains in place and retains its root ownership.
- The review fixed iOS PEM certificate loading and checks the returned leaf against the SSH-derived pin. It also bounded SSH command output and installer download size, made browser credential creation use a securely created temporary file, added audit coverage, and moved Vite to patched 6.4.6 within the same major version. [Dart TLS trust implementation](https://github.com/dart-lang/sdk/blob/main/runtime/bin/security_context.cc)

## Verification on the local Mac

Used Go 1.26.4, Node 26.13.1, npm 11.20.0, Flutter 3.50.1, Dart 3.14.0, Xcode 26.2, the booted iPhone 16e simulator and the existing Unity Android SDK with Java 17.0.18. Dependency restoration used the project caches and lockfiles. No host SDK or runtime was upgraded.

| Check | Actual result |
| --- | --- |
| `npm ci --ignore-scripts`, `npm audit --ignore-scripts`, `npm run build` | Passed with the committed npm lockfile and Vite 6.4.6. The registry audit reported zero known vulnerabilities. |
| `flutter pub get`, `dart format --output=none --set-exit-if-changed lib test integration_test`, `flutter analyze --no-pub`, `flutter test --no-pub` | Real DartSSH2 and the other locked dependencies restored. Formatting, analysis and five Dart/Flutter unit and widget tests passed. |
| `go test -race -count=1 -v ./...`, `go vet ./...` | Passed with all 32 Go tests and both integration drivers enabled. Coverage includes manual grant rollback, Legacy behavior, concurrent Digest replay, signed replay after restart, revocation, permission revisions, CSRF and updater request serialization. |
| `TestCurlDigestSHA256` | Real macOS curl 8.7.1 negotiated SHA‑256 Digest on loopback HTTPS. The grant succeeded, and resubmitting the Authorization header returned HTTP 401. |
| `TestReactBrowserIntegration` | Headless Chrome tested login/logout, IPv4 and IPv6 manual grants, CIDR rejection, renew/revoke, audit, client creation, curl download, permission edits from the port view and rejection of a stale browser save against the real Go handler. |
| `TestFlutterLocalIntegration` | Passed on the iPhone 16e simulator. Real DartSSH2 rejected an incorrect host fingerprint and enrolled through a loopback SSH server with fixture command responses. The app signed requests with the simulator Keychain key and used pinned HTTPS against two independent Go instances. Wrong TLS pin, wrong server ID and revoked device were rejected. The test also covered manual grant UI validation, open/renew/revoke, IPv6 API grants, profile diagnostics and server isolation. OpenSSH independently matched the SSH fixture's advertised host fingerprint. |
| `flutter build apk --debug --no-pub`, `apksigner verify --verbose` | Passed. The 177.4 MB APK verified with Android APK Signature Scheme v2. |
| `flutter build ios --simulator --no-codesign --no-pub`, `xcrun simctl install`, `xcrun simctl launch` | Passed. The arm64/x86_64 simulator app installed and launched on the iPhone 16e simulator. |
| `GOOS=linux GOARCH=amd64/arm64 CGO_ENABLED=0 go build -trimpath`, `bash -n` on deployment scripts and harness | Both Linux architectures compiled with the built React bundle embedded. Shell syntax passed. |
| `deploy/tests/managed-linux.sh` in Ubuntu 24.04 | Passed with networking disabled. The real installer and updater ran with a signed fixture archive, actual Linux daemon and Unix health socket, and fixture release downloads, systemd and firewall commands. Verified v1 config migration, both Legacy aliases, permanent IPv4/IPv6 rule commands, original expiry, migration/worker startup failure recovery, missing/writable trust key, invalid signature/checksum, wrong architecture, lock contention, killed worker recovery, successful update and durable history. |

## Artifacts

| Artifact | Local path |
| --- | --- |
| Android debug APK | `mobile/build/app/outputs/flutter-apk/app-debug.apk` |
| iOS simulator application | `mobile/build/ios/iphonesimulator/Runner.app` |
| Linux binaries with embedded React | `/private/tmp/portkeeper-v2-linux.wyfytQ32/portkeeper-linux-amd64` and `/private/tmp/portkeeper-v2-linux.wyfytQ32/portkeeper-linux-arm64` |

Android APK SHA-256 `f56099ff153254b160549683a8dbb4b7c802a577f4cf4c1b2c382d8e0749ff58`.

## Remaining release gates

- Install the debug APK on the test Android device. Confirm Android Keystore enrollment, multiple servers, favorites, service links and sharing the curl config file. Repeat the manual end-to-end scenarios on the iOS simulator using an isolated Linux host. The simulator integration used fixture SSH command responses. Physical iOS Secure Enclave behavior requires a separate signed device test.
- Exercise real systemd, iptables, ip6tables and ipset packet handling and the mobile updater's reconnect flow against a disposable Linux VM. The Docker harness verifies shell, on-disk state and the actual daemon but substitutes command-level fixtures for those privileged services. Verify expired certificate handling, provider-specific prerequisites, runtime firewall ordering and rollback in that environment.
- Provision the operator-controlled release signing key and distribute the verification trust root independently. No publication, production deployment, real VPS connection or host firewall change was part of this work. Release readiness remains open.

Use the [manual acceptance checklist](OPERATIONS.md#manual-acceptance-in-a-disposable-environment) and [reproducible integration commands](TESTING.md#reproduce-the-local-integration-checks).

## Implementation commits

- `d6a9f25` v2 access and administration APIs.
- `b6b9231` React administration and browser integration.
- `f29bdd9` Android and iOS Flutter client.
- `afad115` signed packaging and managed Linux migration and rollback.
- `0c4bb17` integration and security review fixes.
- `d10af1f` server diagnostics and update availability in Flutter.

### Managed updater self-update
Implemented fixed launcher and atomic activation of the signed worker after application commit. Previous worker retained for manual recovery. Existing deployments require one-time verified migration. Unit/timer changes still require installer. Pending: isolated integration tests including interruption during activation and rollback, shell syntax/build checks, and operator acceptance. No live deployment performed.
