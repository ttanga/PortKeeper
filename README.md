# PortKeeper

> The installation and systemd examples below describe the older release layout. For Mobile v2, use the [installer, managed configuration and enrollment instructions](docs/mobile-v2/OPERATIONS.md).


PortKeeper temporarily allows TCP access to configured VPS ports for the source IP that calls a configured GUID endpoint.

This README describes installation, manual release updates, and recovery on Ubuntu VPS.

## Mobile v2: automatic browser administrator and startup recovery

The managed release installer (`install.sh`) creates the browser administrator
`admin` when `/var/lib/portkeeper/admin.json` is absent. It generates a
32-character hexadecimal password (128 bits of randomness), or reuses a
previously saved bootstrap password if present with safe ownership and permissions.
Existing administrator credentials are preserved on reinstall or update.

Retrieve the initial password over SSH as root:

```sh
sudo cat /root/portkeeper-admin.txt
```

The initial password file is root-owned, mode `0600`, and contains plaintext.
Store the password securely and remove the file after retrieval:

```sh
sudo rm -f /root/portkeeper-admin.txt
```

The installer does not print the password in its output. The application stores
the password hash and session-signing secret separately in
`/var/lib/portkeeper/admin.json`. The bootstrap password file is not a live
credential store and may become stale after a manual password reset.

To create or reset the browser administrator manually on a managed installation:

```sh
sudo /apps/golang/PortKeeper/portkeeper -admin-create -admin-user admin
sudo systemctl restart portkeeper
```

Use the actual executable path from `systemctl cat portkeeper` on legacy hosts.
The managed configuration is `/var/lib/portkeeper/config/config.yaml`.

### Browser administration returns HTTP 404

If browser credentials are missing, the device API remains available but the
browser UI is not registered. PortKeeper logs a local diagnostic at startup;
external clients receive a generic 404 without internal configuration details.

```sh
sudo ls -l /var/lib/portkeeper/admin.json
sudo journalctl -u portkeeper -n 50 --no-pager
curl -k -s -o /dev/null -w '%{http_code}\n' https://127.0.0.1:8083/
```

The local HTTPS check should return 200 when the browser UI is available.
Use the configured administration port if different. The `-k` option is only
for this local diagnostic, not normal remote access.

### Restart limits and recovery

The managed systemd unit uses:

```ini
[Unit]
StartLimitIntervalSec=300
StartLimitBurst=5

[Service]
Restart=on-failure
RestartSec=10s
```

Systemd permits at most five starts within a five-minute window before rate
limiting further starts. Failed services are not retried indefinitely in a
rapid crash loop. Inspect the local journal and correct the underlying problem
before clearing the limit:

```sh
sudo systemctl status portkeeper --no-pager
sudo journalctl -u portkeeper -n 50 --no-pager
sudo systemctl reset-failed portkeeper
sudo systemctl start portkeeper
```

**Update limitation:** the managed release installer provisions missing browser
credentials and installs the updated systemd unit when installing a new release.
The in-app updater currently replaces the binary without applying these
installer changes. Re-running the installer for an already healthy identical
release can also skip unit replacement. Verify effective settings with
`systemctl show portkeeper -p StartLimitIntervalUSec -p StartLimitBurst -p RestartUSec`.
These changes require a release containing the updated installer and unit;
older published releases are unchanged.

## 1. Releases

GitHub Actions builds and tests release binaries for amd64 and arm64. It does not connect to VPS hosts. Publish a version using Actions → PortKeeper Release → Run workflow on main. No deployment SSH keys or VPS secrets are required.

## 2. Requirements

Ubuntu 24.04 or compatible Debian/Ubuntu, root access, and control of the provider firewall.

## 3. Install or update on a VPS

```sh
curl -fsSL https://github.com/ttanga/PortKeeper/releases/latest/download/install.sh -o /tmp/portkeeper-install.sh
sudo bash /tmp/portkeeper-install.sh
```

The same script installs or updates PortKeeper. Each published installer is pinned to its own release tag; the latest URL selects the latest published installer. On a new VPS it installs dependencies and registers the service. On an existing supported installation it updates only the binary, verifies the archive checksum, preserves configuration and state, and rolls back if the service fails to start.

## 4. Configure

Edit /apps/golang/PortKeeper/config.yaml. Both listeners default to loopback; configure secure external access explicitly. Older installations may use /app/golang/PortKeeper instead; inspect systemctl cat portkeeper and use the actual path throughout this README.

## 5. Runtime configuration

Example:

```yaml
listen_addr: "0.0.0.0:8082"
public_base_url: "https://portkeeper.example.com:8082"
default_ttl: "24h"
state_file: "/var/lib/portkeeper/state.json"

rate_limit_requests: 10
rate_limit_window: "1m"

# Optional trusted reverse proxy CIDRs. Empty disables X-Real-IP trust.
trusted_proxies: []
# For local Nginx, replace the empty list with:
# trusted_proxies:
#   - "127.0.0.1/32"
#   - "::1/128"

access:
  - guid: "REPLACE-WITH-A-UNIQUE-GUID"
    port: 8080
  - guid: "REPLACE-WITH-ANOTHER-UNIQUE-GUID"
    port: 8090
```

Configure the following:

- `listen_addr` — HTTP address and port for the API. Use `0.0.0.0:8082` to listen on all IPv4 interfaces. If the API should only be reached through a local reverse proxy, use `127.0.0.1:8082` instead.
- `public_base_url` — externally reachable API base URL used by the admin UI to generate `GET /<GUID>` links. Include the public scheme, hostname and external port if non-standard, e.g. `https://portkeeper.example.com:8082`. Do not include a path, query, fragment or trailing slash. If omitted, the copy-link buttons remain unavailable.
- `default_ttl` — how long an IP remains allowed after a successful request.
- `state_file` — persistent state file. Keep it under `/var/lib/portkeeper`.
- `rate_limit_requests` and `rate_limit_window` — per-source-IP sliding-window rate limit.
- `trusted_proxies` — CIDR list of trusted reverse proxies (IPv4/IPv6). Default `[]`: ignore `X-Real-IP` and use the TCP peer address. For local Nginx, use `127.0.0.1/32` and/or `::1/128` as appropriate, and configure `proxy_set_header X-Real-IP $remote_addr;` in Nginx. Only configured peers can supply the client IP; a missing or invalid header from a trusted peer is rejected. The resolved IP is used for access grants and rate limiting, including admin login. Leave the list empty for direct connections. Editable in Administration → Settings → Trusted proxies; changes saved there apply immediately. See section 11 for security considerations.
- `access` — each GUID maps to the TCP port that should be temporarily opened. Replace every example GUID with a unique, unguessable value.

Do not commit the real `config.yaml` or its GUIDs to Git. The repository contains only the example configuration.

The setup script installs the service unit and enables it. Start PortKeeper after the runtime config is ready:

```sh
sudo systemctl start portkeeper
sudo systemctl status portkeeper --no-pager
sudo journalctl -u portkeeper -n 50 --no-pager
```

To verify the installed unit has the required capabilities:

```sh
sudo systemctl show portkeeper -p User -p AmbientCapabilities -p CapabilityBoundingSet
```

It should show user `portkeeper` and both `CAP_NET_ADMIN` and `CAP_NET_RAW`.

## 6. Network and firewall configuration

At the VPS provider level, allow inbound SSH (normally TCP 22) and the configured PortKeeper API listener port (TCP 8082 in the example) if the API is intended to be reachable directly from the Internet.

If UFW is enabled, check its current rules before changing them. For a directly exposed API listener on port 8082, the corresponding UFW rule is:

```sh
sudo ufw allow 8082/tcp
```

If using Nginx as a reverse proxy, the application can listen on `127.0.0.1:8082`; expose the Nginx listener instead.

PortKeeper manages its own `PORTKEEPER` iptables/ip6tables chains and ipset sets for the configured target ports. Do not add permanent broad allow rules for those target ports: that could defeat the purpose of temporary access. If UFW or another firewall manager is active, verify the actual packet path and rules on the new VPS before relying on the service.

## Permanent CIDR access alongside temporary PortKeeper grants

Each `access` rule may include an optional `service_name` label (up to 120 characters),
shown above the GUID in the admin UI. New GUIDs generated by the UI are 32 uppercase
hexadecimal characters without hyphens; existing GUIDs are not rewritten.

Each `access` rule may include `allowed_networks` (IPv4 or IPv6 CIDR).
These networks are permanently allowed to reach that TCP port, in addition
to the existing temporary source-IP grants made through its GUID. Network
entries are canonicalized and validated at configuration load and via the admin UI.

```yaml
access:
  - guid: "REPLACE-WITH-SECRET-GUID-443"
    port: 443
    allowed_networks:
      - "160.79.104.0/21"
      - "153.61.208.0/20"
```

PortKeeper adds these CIDR ACCEPT rules before the per-port temporary
`hash:ip` ipset ACCEPT rule and the final DROP. No change to the
temporary grant TTL (24h by default) is needed. IPv6 is processed
separately; with no IPv6 permanent networks, only temporary IPv6 grants
are accepted. If several GUID rules target one port, their permanent
networks are combined and deduplicated.

These example networks are not updated automatically. Verify the current
Anthropic published outbound CIDRs before enabling them and review changes
as provider address ranges evolve.

**Update warning:** manual updates replace the binary, not
the VPS `config.yaml`. After deploying the new binary, add the 443 rule
through the PortKeeper admin UI (which applies the configuration) or edit
the VPS config and explicitly apply/restart PortKeeper. Verify the
`PORTKEEPER` chain and test both the cloud and temporary-GUID paths.
Do not remove general UFW 443 access before verifying the configured
PortKeeper rule and its persistence across restart. Never add a temporary
DROP above the CIDR ACCEPT entries. PortKeeper's INPUT jump is evaluated
before UFW rules on the documented host, so UFW CIDR allowances alone
cannot bypass PortKeeper's per-port DROP.

## 7. Publish a release

Run the PortKeeper Release workflow on main with a new semantic version. Wait for publication in GitHub Releases.

## 8. Update to a specific release

Download and run the installer for the desired release (example version; replace with a published version containing the unified installer):

```sh
curl -fsSL https://github.com/ttanga/PortKeeper/releases/download/v1.1.2/install.sh -o /tmp/portkeeper-install.sh
sudo bash /tmp/portkeeper-install.sh
```

The script detects the installed binary using systemd, supports both /apps/golang/PortKeeper and the legacy /app/golang/PortKeeper, and refuses ambiguous or incomplete installations. It checks the release archive checksum before replacing the binary atomically, keeps portkeeper.previous, restarts the service and rolls back on startup failure. It does not replace the configuration, service unit, credentials or state. Updating restarts the service even if it was stopped. Selecting an older release can downgrade the binary; compatibility with older configuration is not guaranteed. Check service logs after updating. Older published installers retain their original behavior.

### Update the application and set/reset the admin password

For a new installation, or when intentionally resetting the password, create the administrator on the VPS. This is not required for updates:

```sh
sudo /app/golang/PortKeeper/portkeeper -admin-create -admin-user admin
```

Enter the password when prompted and press Enter. **The password is hidden while typing**; the terminal restores its normal input mode afterward. The password is not placed in shell history or process arguments. Any non-empty password is accepted; there are no complexity or minimum-length requirements.

Restart the service so it reloads the new credentials:

```sh
sudo systemctl restart portkeeper
sudo systemctl status portkeeper --no-pager
```

Run the account-creation command again whenever you need to replace the password. Replacing credentials invalidates existing admin sessions.

### Applying a changed systemd unit

If `deploy/systemd/portkeeper.service` changes, apply it on the VPS explicitly:

```sh
sudo install -o root -g root -m 0644 \
  deploy/systemd/portkeeper.service \
  /etc/systemd/system/portkeeper.service
sudo systemctl daemon-reload
sudo systemctl restart portkeeper
sudo systemctl status portkeeper --no-pager
```

Run these commands from a checkout containing the updated repository files. The current unit grants `CAP_NET_ADMIN` and `CAP_NET_RAW`; both are needed by the iptables/ipset integration on the tested Ubuntu host.

## 9. Backup and restore / move to another VPS

Keep secure backups of at least:

- `/app/golang/PortKeeper/config.yaml` — contains the GUIDs and port mappings;
- `/var/lib/portkeeper/state.json` — contains persisted temporary-access expiration state;\n- `/var/lib/portkeeper/admin.json` — contains the password hash and session-signing secret for the admin UI.

The config contains credentials in the form of access GUIDs. Store backups encrypted and restrict access.

Create a backup archive on the current VPS:

```sh
sudo tar -czf /root/portkeeper-backup.tar.gz \
  /app/golang/PortKeeper/config.yaml \
  /var/lib/portkeeper/state.json
sudo chmod 0600 /root/portkeeper-backup.tar.gz
```

Copy the archive securely to the new VPS or a trusted backup location. After running the bootstrap script on the new VPS, restore the files and fix ownership/permissions:

```sh
sudo tar -xzf /root/portkeeper-backup.tar.gz -C /
sudo chown root:portkeeper /app/golang/PortKeeper/config.yaml
sudo chmod 0660 /app/golang/PortKeeper/config.yaml
sudo chown -R portkeeper:portkeeper /var/lib/portkeeper
sudo systemctl start portkeeper
sudo systemctl status portkeeper --no-pager
```

Only restore `state.json` if its unexpired access entries should remain valid on the new server. Otherwise, restore only `config.yaml` and let PortKeeper create a fresh state file. No GitHub deployment credentials are required after migration.

## 10. API

Call:

```http
GET /<GUID>
```

The caller's source IP is temporarily allowed to reach the TCP port mapped to that GUID. Repeating the request refreshes the timeout. IPv4 and IPv6 are supported.

The service persists expiration timestamps and restores unexpired entries after restart. It manages the `PORTKEEPER` chains in iptables and ip6tables, plus one ipset per configured port and address family.

## 11. Nginx reverse proxy

By default, PortKeeper ignores X-Real-IP and uses the TCP peer address for API grants, admin current-IP grants/status and rate limiting. To enable forwarding, configure trusted proxy CIDRs in config.yaml:

```yaml
# Trusted reverse proxies (optional). Empty means ignore X-Real-IP.
trusted_proxies: []
# Example for local Nginx (replace the empty list):
# trusted_proxies:
#   - "127.0.0.1/32"
#   - "::1/128"
```

For local Nginx replace the empty list with the commented example, bind the backend listeners to loopback and restart PortKeeper. Only trust addresses controlled by you; any process able to connect from a trusted address can assert a client IP. Nginx must overwrite X-Real-IP with $remote_addr, never pass the incoming header unchanged. A trusted peer must supply exactly one valid IP header; otherwise the request is rejected. Untrusted peers cannot override their TCP address. The setting is editable in Administration → Settings → Trusted proxies (one CIDR per line). The grey local Nginx example is a placeholder, not an active setting. Saving applies the policy immediately. Clearing the field disables trust. Older JSON imports without trusted_proxies preserve the existing setting; explicit empty lists clear it. Configure Nginx to overwrite the header before enabling trust.

For future Fail2ban integration, direct connections can be banned on the respective PortKeeper listener. Behind Nginx, bans must instead be enforced at the public proxy listener or at the proxy application layer; a firewall ban on the backend listener cannot match the original client. Shared proxy ports may affect other applications.



When running behind Nginx, pass the actual client address:

```nginx
location / {
    proxy_pass http://127.0.0.1:8082;
    proxy_set_header X-Real-IP $remote_addr;
}
```

The application listener can then be bound to `127.0.0.1:8082`, rather than exposed directly.

## 12. Build and test manually

From the repository root:

```sh
go test ./...
CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -trimpath -ldflags="-s -w" -o portkeeper ./cmd/portkeeper
```


## 13. Local React administration UI

PortKeeper can serve a React administration UI from the same Go binary. It manages only the local instance; there is no central controller or remote-server connection.

The admin listener defaults to TCP **8083** and is configured separately from the public GUID API listener:

```yaml
admin:
  enabled: true
  listen_addr: "0.0.0.0:8083"
  https: false
  tls_cert_file: ""
  tls_key_file: ""
```

The example config enables the admin listener. Existing runtime configs are not overwritten by deployment; add this section manually to an existing `config.yaml` to enable it. The admin account must be created before starting the service with admin enabled.

### Create or reset the administrator

Run on the VPS as root:

```sh
sudo /app/golang/PortKeeper/portkeeper -admin-create -admin-user admin
```

Enter the password at the prompt and press Enter. Terminal echo is disabled while you type, so neither characters nor asterisks are displayed. The original terminal settings are restored after input. Any non-empty password is accepted; PortKeeper does not enforce password length or complexity.

The password is read directly from the terminal and is not passed as a command-line argument. The command stores a PBKDF2-HMAC-SHA256 password hash and a random session-signing secret in `/var/lib/portkeeper/admin.json`, owned by `root:portkeeper` with mode `0640`. Running it again replaces the credentials. Restart PortKeeper afterward; the new credentials are loaded at startup and all existing sessions are invalidated.

### Enable and expose the admin UI

Make sure the runtime config is writable by the service group (the setup script does this for an existing config):

```sh
sudo chown root:portkeeper /app/golang/PortKeeper/config.yaml
sudo chmod 0660 /app/golang/PortKeeper/config.yaml
```

The service must also be allowed to write to this file by its systemd sandbox. The unit uses `ProtectSystem=strict`, which makes the filesystem read-only inside the service except for paths listed in `ReadWritePaths`. The installed unit should include both `/var/lib/portkeeper` and `/app/golang/PortKeeper/config.yaml`.

Check the effective settings:

```sh
sudo systemctl show portkeeper -p User -p Group -p ProtectSystem -p ReadWritePaths
```

If `ReadWritePaths` lists only `/var/lib/portkeeper`, add the config file using a systemd drop-in:

```sh
sudo env SYSTEMD_EDITOR=/usr/bin/vi systemctl edit portkeeper
```

Add:

```ini
[Service]
ReadWritePaths=/app/golang/PortKeeper/config.yaml
```

Save and close the editor, then reload systemd and restart PortKeeper:

```sh
sudo systemctl daemon-reload
sudo systemctl restart portkeeper
sudo systemctl show portkeeper -p ReadWritePaths
```

The resulting `ReadWritePaths` must include both paths. The drop-in adds the config file to the existing writable paths; do not clear the existing `ReadWritePaths` list. If `vi` is installed at a different location, replace `/usr/bin/vi` with the path returned by `command -v vi`.

Correct ownership and mode on `config.yaml` are still required: `root:portkeeper` and `0660`. The service account must also have execute (directory traversal) permission on every parent directory. A successful `sudo -u portkeeper test -w ...` check alone does not test systemd's filesystem sandbox.

Open TCP 8083 in the VPS provider firewall and, if enabled, UFW:

```sh
sudo ufw allow 8083/tcp
```

Then install the updated systemd unit and restart:

```sh
sudo install -o root -g root -m 0644 deploy/systemd/portkeeper.service /etc/systemd/system/portkeeper.service
sudo systemctl daemon-reload
sudo systemctl restart portkeeper
sudo systemctl status portkeeper --no-pager
```

Open `http://YOUR_VPS_HOST:8083/` in a browser. **Plain HTTP is not safe for an admin interface exposed to the Internet:** credentials and session cookies can be intercepted. Use HTTPS as soon as possible.

### Enable HTTPS for both API and admin

The existing `admin.https`, `admin.tls_cert_file` and `admin.tls_key_file` settings now apply to both listeners, even when the admin listener is disabled. When enabling HTTPS, set `public_base_url` to the HTTPS API origin (for example `https://datapasa.top:8082`) and update any existing HTTP clients. Restart the service to apply TLS changes. Existing reverse proxies must use HTTPS upstream when native TLS is enabled.

Install a certificate and private key readable by the `portkeeper` group. For Let's Encrypt, copy the current files into a dedicated directory (renewal automation must refresh these copies):

```sh
sudo install -d -o root -g portkeeper -m 0750 /etc/portkeeper/tls
sudo install -o root -g portkeeper -m 0640 /etc/letsencrypt/live/YOUR_DOMAIN/fullchain.pem /etc/portkeeper/tls/fullchain.pem
sudo install -o root -g portkeeper -m 0640 /etc/letsencrypt/live/YOUR_DOMAIN/privkey.pem /etc/portkeeper/tls/privkey.pem
```

Set the admin section in `config.yaml`:

```yaml
admin:
  enabled: true
  listen_addr: "0.0.0.0:8083"
  https: true
  tls_cert_file: "/etc/portkeeper/tls/fullchain.pem"
  tls_key_file: "/etc/portkeeper/tls/privkey.pem"
```

Restart PortKeeper. If HTTPS is enabled and the certificate or key is missing/invalid, PortKeeper fails to start the admin listener rather than silently falling back to HTTP. The admin UI will then be available at `https://YOUR_DOMAIN:8083/`.

### What the admin UI can do

- Log in using the local admin account; the browser receives an HttpOnly, SameSite=Strict session cookie.
- View and edit TTL, rate-limit settings and GUID-to-port access rules.
- Generate GUIDs and add/remove access rules.
- Copy a complete public `GET /<GUID>` URL for each access rule. Configure `public_base_url` to the externally reachable API address; it is separate from the admin UI address/port.
- Save config changes with a backup of the previous config.
- Apply/rebuild the PortKeeper iptables/ip6tables and ipset rules with **Apply firewall rules**.

The firewall action does **not** expose configured target ports to every Internet address. It reapplies the PortKeeper allowlist: only source IPs that have successfully called the corresponding GUID endpoint are accepted for the configured TCP port; other source IPs are dropped by the PortKeeper chain.

The admin UI keeps the main API listener, state-file path and admin listener address read-only. The HTTPS toggle and certificate/key paths are editable in the UI; saving a TLS change validates the certificate and marks that a service restart is required. The main API listener, state-file path and admin listener address remain configurable in `config.yaml`. Saving access rules, TTL and rate limits updates the live service without restarting it.

The React source is in `web/admin`. The release workflow installs Node.js dependencies, builds the frontend into the embedded assets directory, and then builds the single Go binary. Build locally with:

```sh
cd web/admin
npm ci --ignore-scripts
npm run build
cd ../..
go test ./...
go build -o portkeeper ./cmd/portkeeper
```

### Protected interfaces

Set `firewall.protected_interfaces: ["eth0"]` (or use the admin Settings page) to restrict PortKeeper policy to the named ingress interfaces. An empty list preserves legacy behavior. Other interfaces fall through to the host firewall. Existing PORTKEEPER rules are flushed and rebuilt with interface matches for IPv4 and IPv6; the INPUT jump remains a dispatcher. Verify host firewall policy before enabling this option. Interface names must exist on the host.

#### Internal HTTPS from Docker (UFW)

When PortKeeper protects only the external interface (for example `eth0`), configure internal access separately in UFW. For the Mod CRM deployment, inspect the Docker network and host interfaces first:

```bash
docker inspect modcrm-api-1 --format '{{json .NetworkSettings.Networks}}'
ip -br addr
````

Example for the current VPS (replace interface, subnet and destination IP for other deployments):

```bash
ufw allow in on br-fd7401dbc329 \\
  from 172.18.0.0/16 \\
  to 187.7.203.205 port 443 proto tcp \\
  comment 'ModCRM internal HTTPS'
````

This persistent UFW rule does not grant public HTTPS access. Keep external Telegram CIDRs in PortKeeper. Update the UFW rule if the Docker bridge, subnet or destination changes. Verify from the API network namespace:

```bash
docker run --rm --network container:modcrm-api-1 \\
  curlimages/curl:latest -v --connect-timeout 5 --max-time 15 \\
  -H 'Content-Type: application/json' -d '{}' \\
  'https://datapasa.ddns.net/telegram/prod'
````

Expected: HTTP 401 without the webhook secret (not a TCP timeout). Then run the CRM Telegram diagnostics to verify authenticated access. Do not add internal Docker CIDRs to PortKeeper's external client allowlist.

### Admin login protection

Login requests are limited to five per IP per sliding minute. Five invalid credential submissions within five minutes block login for that IP for ten minutes. Successful login clears failures; malformed requests and HTTP 429 responses do not count as credential failures. Active blocks return HTTP 429 with Retry-After. Counters are in memory and reset on service restart. The GUID API limiter is unchanged. No Fail2ban dependency is required.

## Mobile v2 development

See [Mobile v2 operations](docs/mobile-v2/OPERATIONS.md) for enrollment, signing, migration and isolated acceptance steps, [API v2](docs/mobile-v2/API_V2.md) for protocol details, and [progress](docs/mobile-v2/PROGRESS.md) for implementation evidence and remaining release gates.

### Release signing secrets

Server release signature verification is optional and off by default. Mobile enrollment Advanced settings can enable it and select an optional PEM public key (otherwise the built-in key). The installer persists the policy in root-owned /etc/portkeeper/verify-release; subsequent updates enforce it. HTTPS and SHA-256 checksums are always required. The release workflow still signs when the existing secret is configured. Older clients and workers must be upgraded before relying on unsigned releases. Android APK signing remains mandatory for distribution.


Run locally with authenticated GitHub CLI (`gh auth login`), OpenSSL, Python 3 (server), and JDK keytool (Android):

```bash
bash scripts/signing/server.sh
bash scripts/signing/android.sh
```

Both scripts check repository Actions secrets and require typing OVERWRITE if any target exists. They reuse local keys rather than overwrite them. Optional first argument selects the local key directory. Android defaults to ~/.portkeeper-signing; server defaults to ~/.portkeeper-signing/server. Keep private keys and passwords outside Git and back them up securely. Server generation stops before uploading if the public key differs from deploy/release-trust.pem or the embedded mobile enrollment key. Rotation requires a coordinated trust migration on existing VPS installations and mobile clients; do not replace the production key casually. Android rotation prevents in-place updates of existing installations. GitHub secret writes are not transactional; if a write fails, rerun with the same local key files.
