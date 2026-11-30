# Mobile v2 operations and acceptance

The mobile client runs the signed installer through SSH after confirming the server host-key fingerprint. The installer installs or updates the signed release, provisions HTTPS when it is not already enabled, starts and health-checks the service, and returns only public TLS certificate metadata. The app verifies that certificate against the HTTPS endpoint and pins it in the local profile. The TLS private key never leaves the server. The app supports parallel profiles with different device keys and server identities. Publications and production deployments are outside this change.

## Release signing and installation

Provision an operator-controlled ECDSA or RSA signing key for the release workflow. The workflow expects `PORTKEEPER_RELEASE_SIGNING_KEY` and signs the version-bound archive and installer checksums with OpenSSL SHA‑256. Provision the corresponding public PEM at `/etc/portkeeper/release-trust.pem` using an independent trusted channel. Restrict the trust directory and key file to operator writes. The release verification key and Apple/Android signing assets are separate. No production key was created or used for this implementation.

For any installer obtained outside a previously verified trust chain, verify its SHA‑256 against a separately authenticated value before executing it. The installer verifies the release manifest signature, exact release tag, archive checksum and binary architecture before replacing files. The managed layout expects the original default state location `/var/lib/portkeeper/state.json`. Existing installations with a custom state location require a reviewed operator migration. Edit the managed config with `vi /var/lib/portkeeper/config/config.yaml`.

For an existing installation, copy its config, state and local administrator credentials securely before migration. The installer writes the validated settings as schema v2 in the managed config location and preserves the existing state directory. Old aliases for the same TCP port get the same stable ID and independent Legacy modes. Protected port, IP and expiration data remain in the existing state schema. New data is stored in separate owner-only registries in the state directory. Config backups also contain Legacy GUIDs and need the same protection as the active config.

A newly installed server is configured for loopback listeners until the signed installer provisions a self-signed certificate for the HTTPS hostname and starts the admin HTTPS listener. Existing HTTPS certificates are preserved. The mobile enrollment form includes an explicit “Open HTTPS port in UFW” switch. When enabled, and only then, the installer adds an allow rule for the configured HTTPS admin TCP port from Anywhere (UFW applies it to IPv4 and, when enabled in UFW, IPv6). Leave it off when the public HTTPS address is served by Nginx or another reverse proxy; the proxy's public listener is managed separately. If UFW is inactive or absent, the installer does not change host firewall settings. The VPS provider firewall/security group is not managed by the installer; allow the same TCP port there if inbound traffic is filtered. The mobile SSH flow streams installer progress, receives the public certificate over the host-key-verified SSH channel, verifies it against the HTTPS endpoint and pins it in the app profile. The flow leaves public automation bound to localhost until separately configured. For a public CA reverse proxy, have the proxy preserve the public `Host` and overwrite `X-Real-IP` and `X-Forwarded-Proto` on every request. Browser password provisioning still uses `-admin-create -admin-user admin`. Restart the managed service after creating the account to enable browser sessions.

## Verified SSH enrollment and recovery

Verify an OpenSSH SHA-256 host fingerprint out of band before entering credentials in the mobile form. A mismatch aborts authentication. Only a supported authorized root SSH session can run the enrollment commands. The server receives the mobile public key. A successful signed `info` response is required before the profile is saved.

The recovery commands below are for an authorized operator inside a disposable test host or on their authorized managed host. Adjust the compiled binary path for the older supported layout.

```sh
/apps/golang/PortKeeper/portkeeper -config /var/lib/portkeeper/config/config.yaml -device list
/apps/golang/PortKeeper/portkeeper -config /var/lib/portkeeper/config/config.yaml -device revoke -device-id '<device-id>'
```

If the pinned certificate changes, establish trust over SSH again, enroll a fresh key and revoke the old profile. Never use a TLS-bypass option. A trusted reverse proxy needs restricted access to the PortKeeper listeners. For Nginx, use a separate location for the public listener and disable access logging there (`access_log off;`), so Legacy credentials never appear in URL logs. Do not log Authorization or cookie headers. Review other proxies, CDNs and diagnostics for the same disclosure path.

## Managed updates

The application queues a release check or an explicitly confirmed install into a dedicated requests directory. A root-owned systemd oneshot claims one request while holding the same installation lock. The request contains only an action and, for install, the stable version previously reported. The worker uses a fixed GitHub repository, pinned public key and signed archive. It saves a binary and persistent state backup, checks the restarted daemon over its local Unix health socket and attempts rollback on failure. The root-owned browser credentials stay in place throughout an update or rollback. A systemd timer processes interrupted operations. History and current status are retained outside the daemon. Browser sessions expire on daemon restart. Sign in again to read the result. Unit, trust-key and custom-schema upgrades require an operator-reviewed installer migration.

## Manual acceptance in a disposable environment

Use `adb install -r mobile/build/app/outputs/flutter-apk/app-debug.apk` for the test Android device. For an already booted iOS simulator, use `xcrun simctl install booted mobile/build/ios/iphonesimulator/Runner.app` and `xcrun simctl launch booted com.portkeeper.portkeeperMobile`. See [Progress](PROGRESS.md) for verified build paths and [Testing](TESTING.md) for the automated fixtures.

1. Populate a v1 config with multiple GUID aliases on one port, distinct permanent IPv4/IPv6 CIDRs and unexpired temporary grants. Install the verified v2 release. Confirm the aliases, CIDR union and prior expiry still apply.
2. Verify old and required-ID Legacy links. Rotate and disable one alias. Check the other alias and existing grants. Verify an untrusted forwarded IP or protocol cannot affect HTTPS grants.
3. Create and rotate a Digest client. Use a SHA‑256-capable curl over verified HTTPS with the generated config. Test one allowed and one denied port, revoked authentication and attempted replay. Check both permission editors with simultaneous edits.
4. Manually open IPv4 and IPv6 grants in React and Flutter. Restart, list, renew with a shorter duration and revoke. Check another user sharing the target IP and a permanent CIDR. Verify unsigned and cross-origin requests are denied.
5. From physical Android and the iOS simulator, add two independently provisioned servers. Run wrong fingerprint, wrong certificate, revoked device and expired certificate cases. Verify favorites, server switching, countdowns, server settings, service links and recovery. A physical iOS Secure Enclave test remains separate.
6. With the isolated Linux worker, test unknown or missing key, invalid signature/checksum, wrong architecture, concurrent requests, power interruption, restart failure, rollback and retained grants. Verify the app reconnects and the history reports the outcome.

### Managed updater transition
The installer provisions a fixed systemd launcher at /usr/local/libexec/portkeeper-update and a root-only worker at /var/lib/portkeeper-update/work/worker. Existing installations need a one-time verified installer migration (or equivalent verified launcher provisioning). Subsequent signed application updates stage the next worker, validate Bash syntax, and activate it atomically only after application health checks and commit. The previous worker is retained at work/backup/previous-updater for operator recovery. The systemd unit, timer and launcher remain fixed; changes to those require a verified installer run. No additional writable system directories are granted to the worker. Worker runtime compatibility is not established by syntax validation; recovery of a faulty new worker requires operator action.
