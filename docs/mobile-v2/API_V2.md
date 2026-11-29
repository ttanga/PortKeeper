# PortKeeper API v2

The public listener serves Legacy and the Digest grant endpoint. The admin listener serves signed device requests under `/api/v2/admin/`, and browser sessions use equivalent routes under `/api/v2/browser/`. v2 requires HTTPS. A configured trusted reverse proxy must replace both `X-Real-IP` and `X-Forwarded-Proto` and preserve the original request target. PortKeeper ignores forwarded headers from other peers. All v2 responses are JSON and include `Cache-Control: no-store`.

## Public grant endpoints

| Request | Authentication | Success |
| --- | --- | --- |
| `POST /api/v2/automation/grant/{port_id}` | SHA-256 Digest, qop=auth | `ip`, `port`, `expires_at`, `expires_in` |
| `GET /{guid}[?client_id={id}]` | Legacy link, optionally a self-asserted client ID | Existing `status`, `ip`, `port`, `expires_in` |

Digest requires an empty POST and a literal request target without a query string. The realm is `PortKeeper` and each nonce is valid for one minute and one verified request. It is bound to the resolved source IP and target and is lost after restart. Invalid or missing credentials receive a 401 challenge, verified credentials without permission receive 403, and rate limiting receives 429 plus `Retry-After`. SHA-256-sess, MD5, and duplicate authorization fields are rejected. SHA-256 Digest support depends on the curl build.

Use `curl --config /path/to/portkeeper.curl` with owner-only permissions. On PowerShell use `curl.exe --config C:\path\to\portkeeper.curl` and restrict access to the file with Windows ACLs. The generated curl config has the following shape. The angle-bracket values are placeholders.

```text
digest
request = "POST"
user = "<client-id>:<one-time-secret>"
url = "https://automation.example.test:8787/api/v2/automation/grant/tcp-443"
```

Legacy mode applies per existing GUID alias. Optional accepts an absent ID. Required checks the exact case-sensitive ID against that alias's allowlist. IDs are 1–64 ASCII letters, digits, underscores or hyphens. The query may contain only one `client_id`. Anyone who holds an enabled Legacy link can use it. The ID is self-asserted. Plaintext Legacy exposes the link in transit. Proxy access logs must exclude these request paths and authorization headers. Neither public endpoint accepts a target IP or TTL override.

## Administrator authentication

`GET /api/v2/admin/challenge` over verified HTTPS returns `server_id`, `boot_id` and `server_time`. Obtain the expected server ID during the privileged local enrollment over verified SSH. Match it against the challenge before signing. Every other signed request uses these six headers.

| Header | Value |
| --- | --- |
| `X-PortKeeper-Server` | Enrolled server ID |
| `X-PortKeeper-Boot` | Boot ID from the HTTPS challenge |
| `X-PortKeeper-Device` | Enrolled device ID |
| `X-PortKeeper-Time` | Decimal Unix seconds from a clock within 60 seconds of the server |
| `X-PortKeeper-Nonce` | Fresh random 24 bytes in unpadded base64url |
| `X-PortKeeper-Signature` | DER-encoded P-256 ECDSA/SHA-256 signature in unpadded base64url |

Sign UTF‑8 bytes of the following lines separated by LF, without a trailing LF. Method is uppercase. The request target is the exact escaped path followed by the original query (including '?') when present. The body digest is lowercase hexadecimal SHA-256 over the exact transmitted bytes.

```text
PK-SIGN-2
<server ID>
<boot ID>
<device ID>
GET
/api/v2/admin/audit?port=443&method=legacy
e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855
<Unix seconds>
<nonce>
```

A verified device nonce cannot be used a second time during its timestamp window. A restart changes `boot_id`, so an older signature cannot be replayed after restart. The client must re-fetch the challenge after restarting or retrying. Revoked device IDs cannot authenticate. Browser requests require the existing session cookie. Browser POST, PUT and DELETE also require the same-origin `Origin` and `X-PortKeeper-Request: 1`.

## Admin resources

All resource paths below are relative to the admin or browser v2 prefix.

| Method and resource | Request and response |
| --- | --- |
| GET `info` | Server ID, version, time and capabilities |
| GET `ports` | `{revision,rules,public_base_url}`. Rules include `port`, `port_id`, `service_name`, `path`, `allowed_networks`, `guid`, `legacy_mode`, `legacy_clients` |
| POST `ports` | `{revision,rules:[rule]}`. Creates a port with Legacy disabled. The server allocates its stable ID. Optional `initial_clients` and `client_revision` seed automation assignments |
| PUT `ports/{id}` | `{revision,rules:[...]}`. Replaces the identified port's rules in alias order. Editing Legacy mode may generate an initial GUID |
| DELETE `ports/{id}` | `{revision}`. Removes all the port's rules |
| POST `ports/{id}/rotate` | `{revision,rules:[{guid}]}`. Rotates the identified Legacy alias |
| GET `clients` | `{revision,clients}`. Each entry includes ID, name, assigned stable port IDs, revocation state and last successful source IP/time when available |
| POST `clients` | `{revision,name,ports}`. Returns a client and its one-time secret |
| PUT `clients/{id}` | `{revision,name,ports}`. Replaces assignments and name |
| DELETE `clients/{id}` | `{revision}`. Revokes the credential and clears assignments |
| POST `clients/{id}/rotate` | `{revision}`. Returns the new one-time secret |
| GET / PUT `ports/{id}/clients` | Returns the client registry revision and view. PUT accepts `{revision,clients:[id,...]}` |
| GET `devices` | `{devices}` with public registration details |
| DELETE `devices/{id}` | Revokes an administrator device |
| GET / POST `access` | GET returns current source IP, temporary entries and server time. POST accepts `{port}` for the current source IP |
| GET `grants/{tcp-port}` | `{entries,max_ttl_seconds}` for active temporary port/IP pairs |
| POST `grants/{tcp-port}` | `{ip,ttl_seconds?,comment?}`. Zero or omitted TTL selects the default |
| POST `grants/{tcp-port}/renew` | Same body as POST, existing active pair required |
| DELETE `grants/{tcp-port}` | `{ip}`. Revokes the shared temporary pair |
| GET / PUT `settings` | `{revision,config}`. Config conditionally updates settings and excludes the protected rule data |
| GET / PUT `transfer` | `{revision,config}`. Portable rules and settings without credentials. Import preserves the destination listener settings and existing matching alias GUIDs |
| POST `firewall` | Reapplies the saved rule set |
| GET `audit` | Accepts unique `limit` (1–100), `before`, `port`, `actor`, `method`, `result`. Returns `{events,next_before}` |
| GET `update/status`, `update/history` | Durable managed updater snapshot and recent history |
| POST `update/check`, `update/start` | Empty body. Queues one fixed updater action. Start requires a previously verified available stable version |

Versioned mutations report HTTP 409 on stale revisions. Reload before retrying. Malformed input returns 400, missing resources 404 and internal apply/persist failures 500 with `{"error":"code"}`. Update returns 503 when the managed updater layout is unavailable. Grant and audit timestamps use UTC RFC 3339. Grants are shared by TCP port and canonical IP. A shorter grant or renewal preserves the existing later expiry. Revoke removes that temporary pair, including access shared behind NAT. Permanent CIDRs remain independent. Rotation and revocation of an automation client stop future grants and leave existing grants until expiry or an administrator revokes the temporary pair.

The grant audit keeps up to 2,048 events for up to 30 days. Normal Digest challenges and rate-limited public requests skip durable audit writes. Unknown Legacy link denials are sampled at most once per second per process with no path or GUID recorded. The authenticated compatibility `/api/config` endpoint still delivers Legacy GUIDs for the existing browser editor. Treat its responses as credentials and avoid recording them. It supplies an `ETag`; the React editor sends it in `If-Match` and receives HTTP 412 if the configuration changed. The React portable export omits GUIDs. The v2 settings resource omits aliases, and automation verifiers, browser secrets, TLS private keys and mobile private keys never enter either config payload.
