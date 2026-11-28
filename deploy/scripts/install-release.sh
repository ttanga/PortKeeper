#!/usr/bin/env bash
set -euo pipefail
[[ $EUID == 0 ]] || { echo "Run as root"; exit 1; }
case "$(uname -m)" in
  x86_64) arch=amd64 ;;
  aarch64|arm64) arch=arm64 ;;
  *) echo "Unsupported architecture"; exit 1 ;;
esac
release_tag='@RELEASE_TAG@'
[[ "$release_tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "Use install.sh from a published release." >&2; exit 1; }
app=/apps/golang/PortKeeper
legacy=/app/golang/PortKeeper
mode=install
exec 9>/run/lock/portkeeper-install.lock
flock -n 9 || { echo "Another PortKeeper installation/update is running." >&2; exit 1; }
load_state=$(systemctl show portkeeper.service -p LoadState --value)
if [[ "$load_state" == loaded ]]; then
  exec_start=$(systemctl show portkeeper.service -p ExecStart --value)
  case "$exec_start" in
    *"path=$app/portkeeper ;"*) ;;
    *"path=$legacy/portkeeper ;"*) app=$legacy ;;
    *) echo "Unsupported PortKeeper ExecStart; refusing to modify installation." >&2; exit 1 ;;
  esac
  [[ -f "$app/portkeeper" && ! -L "$app/portkeeper" && -x "$app/portkeeper" && -s "$app/config.yaml" ]] || { echo "Incomplete installation; refusing update." >&2; exit 1; }
  mode=update
elif [[ "$load_state" != not-found || -e "$app" || -e "$legacy" || -e /var/lib/portkeeper ]]; then
  echo "Partial or unsupported installation detected; refusing to overwrite." >&2
  exit 1
fi
if [[ "$mode" == install ]]; then
  apt-get update
  apt-get install -y curl ca-certificates iptables ipset openssl
fi
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
base=https://github.com/ttanga/PortKeeper/releases/download/$release_tag
asset=portkeeper-linux-$arch.tar.gz
cd "$tmp"
curl -fsSL "$base/$asset" -o "$asset"
curl -fsSL "$base/checksums.txt" -o checksums.txt
grep -F "  $asset" checksums.txt | sha256sum -c -
tar -xzf "$asset"
test -x portkeeper
if [[ "$mode" == update ]]; then
  target="$app/portkeeper"
  backup="$target.previous"
  new=$(mktemp "$app/.portkeeper.new.XXXXXX")
  trap 'rm -rf "$tmp"; rm -f "$new"' EXIT
  cp -a -- "$target" "$new"
  cat portkeeper > "$new"
  chmod --reference="$target" "$new"
  chown --reference="$target" "$new"
  backup_tmp=$(mktemp "$app/.portkeeper.backup.XXXXXX")
  cp -a -- "$target" "$backup_tmp"
  mv -fT -- "$backup_tmp" "$backup"
  mv -fT -- "$new" "$target"
  if systemctl restart portkeeper && sleep 3 && systemctl is-active --quiet portkeeper; then
    echo "PortKeeper $release_tag updated successfully."
    exit 0
  fi
  echo "Update failed; restoring previous binary." >&2
  mv -fT -- "$backup" "$target"
  if ! systemctl restart portkeeper || ! systemctl is-active --quiet portkeeper; then
    echo "Rollback restart failed; inspect journalctl -u portkeeper." >&2
  fi
  journalctl -u portkeeper -n 30 --no-pager >&2 || true
  exit 1
fi
id portkeeper >/dev/null 2>&1 || useradd --system --user-group --home-dir /nonexistent --shell /usr/sbin/nologin portkeeper
install -d -o root -g portkeeper -m 0750 "$app"
install -d -o portkeeper -g portkeeper -m 0750 /var/lib/portkeeper
install -o root -g portkeeper -m 0755 portkeeper "$app/portkeeper"
install -o root -g portkeeper -m 0640 config.example.yaml "$app/config.example.yaml"
if [[ ! -e "$app/config.yaml" ]]; then
  umask 077
  cat > "$app/config.yaml" <<EOF
listen_addr: "127.0.0.1:8787"
default_ttl: "24h"
state_file: "/var/lib/portkeeper/state.json"
rate_limit_requests: 10
rate_limit_window: "1m"

# Trusted reverse proxies (optional). Empty means ignore X-Real-IP.
trusted_proxies: []
# Example for local Nginx (replace the empty list):
# trusted_proxies:
#   - "127.0.0.1/32"
#   - "::1/128"
admin:
  enabled: true
  listen_addr: "127.0.0.1:8083"
  https: false
access:
  - guid: "$(openssl rand -hex 16)"
    port: 8090
firewall:
  protected_interfaces: []
EOF
fi
chown root:portkeeper "$app/config.yaml"
chmod 0660 "$app/config.yaml"
sed 's|/app/golang/PortKeeper|/apps/golang/PortKeeper|g' portkeeper.service > unit
install -m 0644 unit /etc/systemd/system/portkeeper.service
systemctl daemon-reload
echo "Installed. Review $app/config.yaml before starting."
echo "Create administrator: $app/portkeeper -config $app/config.yaml -admin-create -admin-user admin"
echo "Then: systemctl enable --now portkeeper"
echo "Listeners are loopback-only by default; configure secure external access explicitly."
