#!/usr/bin/env bash
set -euo pipefail
umask 077
[[ $EUID == 0 ]] || { echo "Run as root." >&2; exit 1; }
release_tag='@RELEASE_TAG@'
admin_host=$(hostname -f 2>/dev/null || true)
admin_port='8083'
open_admin_port=0
while (($#)); do
  case "$1" in
    --admin-host) (($# >= 2)) || { echo "Missing value for --admin-host." >&2; exit 2; }; admin_host=$2; shift 2 ;;
    --admin-port) (($# >= 2)) || { echo "Missing value for --admin-port." >&2; exit 2; }; admin_port=$2; shift 2 ;;
    --open-admin-port) open_admin_port=1; shift ;;
    *) echo "Unknown installer argument: $1" >&2; exit 2 ;;
  esac
done
[[ -n "$admin_host" && "$admin_host" != *[$'\r\n']* ]] || { echo "A valid --admin-host is required." >&2; exit 2; }
[[ "$admin_port" =~ ^[0-9]{1,5}$ ]] && ((10#$admin_port >= 1 && 10#$admin_port <= 65535)) || { echo "Invalid --admin-port." >&2; exit 2; }
progress() { printf 'PK_PROGRESS:%s\n' "$1"; }
progress "Checking server prerequisites"
[[ "$release_tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "Use install.sh from a pinned release." >&2; exit 1; }
case "$(uname -m)" in
  x86_64) arch=amd64 ;;
  aarch64|arm64) arch=arm64 ;;
  *) echo "Unsupported architecture." >&2; exit 1 ;;
esac
policy=/etc/portkeeper/verify-release
trust=/etc/portkeeper/release-trust.pem
verify_release=0
if [[ -e "$policy" || -L "$policy" ]]; then
  [[ -f "$policy" && ! -L "$policy" && $(stat -c '%u:%a' "$policy") == 0:600 ]]
  verify_release=$(cat "$policy")
  [[ "$verify_release" == 0 || "$verify_release" == 1 ]]
fi
verify_release=${PORTKEEPER_VERIFY_RELEASE:-$verify_release}
[[ "$verify_release" == 0 || "$verify_release" == 1 ]]
source_dir=$PWD
verify_key=$trust
if [[ "$verify_release" == 1 ]]; then
  if [[ "${PORTKEEPER_PREFETCHED:-0}" == 1 ]]; then
    verify_key=$source_dir/trusted.pem
  fi
  [[ -f "$verify_key" && ! -L "$verify_key" && $(stat -c %u "$verify_key") == 0 ]]
  (( (8#$(stat -c %a "$verify_key") & 022) == 0 ))
  openssl pkey -pubin -in "$verify_key" -noout
  if [[ -e "$trust" || -L "$trust" ]]; then
    [[ -f "$trust" && ! -L "$trust" && $(stat -c %u "$trust") == 0 ]]
    (( (8#$(stat -c %a "$trust") & 022) == 0 ))
    cmp -s "$verify_key" "$trust" || { echo "Existing release trust differs; migrate it explicitly." >&2; exit 1; }
  fi
fi
# Install firewall tooling when absent; these are runtime requirements,
# so a fresh server must not need manual preparation before enrollment.
missing_firewall=()
for program in ipset iptables ip6tables; do
  command -v "$program" >/dev/null 2>&1 || missing_firewall+=("$program")
done
if (("${#missing_firewall[@]}" > 0)); then
  echo "Installing missing firewall dependencies: ${missing_firewall[*]}"
  if command -v apt-get >/dev/null 2>&1; then
    export DEBIAN_FRONTEND=noninteractive
    apt-get update
    apt-get install -y ipset iptables
  elif command -v dnf >/dev/null 2>&1; then
    dnf install -y ipset iptables
  elif command -v yum >/dev/null 2>&1; then
    yum install -y ipset iptables
  elif command -v zypper >/dev/null 2>&1; then
    zypper --non-interactive install ipset iptables
  else
    echo "Cannot install firewall dependencies automatically: no supported package manager (apt-get, dnf, yum, zypper) was found." >&2
    exit 1
  fi
fi
for program in curl openssl sha256sum iptables ip6tables ipset flock systemctl runuser od tar; do
  command -v "$program" >/dev/null 2>&1 || { echo "Required command '$program' is still missing after dependency installation." >&2; exit 1; }
done
app=/apps/golang/PortKeeper
legacy=/app/golang/PortKeeper
state=/var/lib/portkeeper
updater=/var/lib/portkeeper-update
config=$state/config/config.yaml
unit=/etc/systemd/system/portkeeper.service
mode=install
exec 9>/run/lock/portkeeper-install.lock
flock -n 9 || { echo "Another PortKeeper installation or update is running." >&2; exit 1; }
load_state=$(systemctl show portkeeper.service -p LoadState --value)
if [[ "$load_state" == loaded ]]; then
  exec_start=$(systemctl show portkeeper.service -p ExecStart --value)
  case "$exec_start" in
    *"path=$app/portkeeper ;"*) ;;
    *"path=$legacy/portkeeper ;"*) app=$legacy ;;
    *) echo "Unsupported PortKeeper ExecStart." >&2; exit 1 ;;
  esac
  [[ -f "$app/portkeeper" && ! -L "$app/portkeeper" && -x "$app/portkeeper" && -f "$unit" && ! -L "$unit" ]] ||
    { echo "Unsupported installation layout." >&2; exit 1; }
  mode=migrate
elif [[ "$load_state" != not-found || -e "$app" || -e "$legacy" || -e "$state" || -e "$updater" ]]; then
  echo "Partial or unsupported installation state requires operator review." >&2
  exit 1
fi
previous_version=
if [[ "$mode" == migrate ]]; then
  previous_version=$(curl -q --unix-socket /run/portkeeper/health.sock --max-time 3 --noproxy '*' -fsS http://localhost/health || true)
fi
# Reuse a healthy managed installation of exactly this release.
reuse=0
if [[ "$mode" == migrate ]] && systemctl is-active --quiet portkeeper &&
  [[ "$(curl -q --unix-socket /run/portkeeper/health.sock --max-time 3 --noproxy '*' -fsS http://localhost/health || true)" == "$release_tag" ]] &&
  [[ -f "$config" && -x "$updater/work/worker" && -x /usr/local/libexec/portkeeper-update &&
     -f /etc/systemd/system/portkeeper-update.service && -f /etc/systemd/system/portkeeper-update.path &&
     -f /etc/systemd/system/portkeeper-update.timer && -f /etc/portkeeper/install-root ]] &&
  [[ "$(cat /etc/portkeeper/install-root)" == "$app" ]]; then
  reuse=1
fi
if [[ "$verify_release" == 1 ]]; then reuse=0; fi
if (( reuse )); then
  progress "PortKeeper $release_tag is already installed and healthy; skipping archive download and reinstall"
else
tmp=$(mktemp -d)
cleanup() { rm -rf -- "$tmp"; }
trap cleanup EXIT
base=https://github.com/ttanga/PortKeeper/releases/download/$release_tag
asset=portkeeper-linux-$arch.tar.gz
verify_arch() {
  local expected signature machine
  case "$arch" in amd64) expected='62 0';; arm64) expected='183 0';; esac
  signature=$(od -An -tu1 -N6 -- "$1" | xargs)
  machine=$(od -An -tu1 -j18 -N2 -- "$1" | xargs)
  [[ "$signature" == '127 69 76 70 2 1' && "$machine" == "$expected" ]]
}
source_dir=$PWD
cd "$tmp"
download() {
  local url="$1" attempt code
  shift
  for attempt in 1 2 3; do
    progress "Downloading ${url##*/} (attempt $attempt/3)"
    if curl -q --proto '=https' --proto-redir '=https' --fail --silent --show-error --location \
      --max-redirs 5 --connect-timeout 8 --max-time 90 -H 'Cache-Control: no-cache' "$url?pk_nonce=$(openssl rand -hex 12)" "$@"; then
      return 0
    else
      code=$?
    fi
    case "$code" in
      5|6|7|18|22|28|52|55|56) ;;
      *) break ;;
    esac
    [[ "$attempt" -lt 3 ]] || break
    sleep "$((attempt * 2))"
  done
  printf 'Release download failed after %s attempt(s) (curl exit %s): %s\n' "$attempt" "$code" "$url" >&2
  return "$code"
}
progress "Checking release manifest $release_tag"
if [[ "${PORTKEEPER_PREFETCHED:-0}" == 1 ]]; then
  cp -- "$source_dir/checksums.txt" .
else
  download "$base/checksums.txt" --max-filesize 32768 -o checksums.txt
fi
if [[ "$verify_release" == 1 ]]; then
  progress "Verifying release signature"
  if [[ "${PORTKEEPER_PREFETCHED:-0}" == 1 ]]; then
    cp -- "$source_dir/checksums.txt.sig" .
  else
    download "$base/checksums.txt.sig" --max-filesize 8192 -o checksums.txt.sig
  fi
  openssl dgst -sha256 -verify "$verify_key" -signature checksums.txt.sig checksums.txt
fi
grep -Fxq "# version $release_tag" checksums.txt
hash=$(awk -v asset="$asset" '$2 == asset {print $1}' checksums.txt)
[[ "$hash" =~ ^[0-9a-f]{64}$ ]]
download "$base/$asset" --max-filesize 67108864 -o "$asset"
printf '%s  %s\n' "$hash" "$asset" | sha256sum -c --strict -
progress "Release archive checksum verified"
for file in portkeeper config.example.yaml portkeeper.service portkeeper-update portkeeper-update.service portkeeper-update.path portkeeper-update.timer; do
  tar -xOzf "$asset" "$file" > "$file"
  test -s "$file"
done
verify_arch portkeeper
chmod 0755 portkeeper
id portkeeper >/dev/null 2>&1 || useradd --system --user-group --home-dir /nonexistent --shell /usr/sbin/nologin portkeeper
install -d -o root -g portkeeper -m 0750 "$app"
if [[ "$mode" == install ]]; then
  install -d -o portkeeper -g portkeeper -m 0750 "$state"
fi
[[ -d "$state" && ! -L "$state" && ! -L "$state/config" ]]
runuser -u portkeeper -- mkdir -p -m 0750 "$state/config"
install -d -o root -g root -m 0755 /etc/portkeeper /usr/local/libexec "$updater" "$updater/status"
install -d -o root -g root -m 0700 "$updater/work"
install -d -o root -g portkeeper -m 0770 "$updater/requests"
if [[ "$mode" == migrate ]]; then
  target="$app/portkeeper"
  progress "Preparing existing installation and preserving persistent data"
  was_running=0
  if systemctl is-active --quiet portkeeper; then was_running=1; fi
  source_config=$config
  if [[ ! -e "$source_config" ]]; then source_config=$app/config.yaml; fi
  [[ -f "$source_config" && ! -L "$source_config" ]]
  # Legacy configs with a customized persistent state path require the operator
  # to migrate their data explicitly before installing the managed updater.
  [[ "$(./portkeeper -config "$source_config" -managed-state-check)" == managed ]]
  install -d -m 0700 "$updater/work/migration"
  backup=$(mktemp -d "$updater/work/migration/backup.XXXXXXXX")
  cp -a -- "$target" "$unit" "$backup/"
  if (( was_running )); then systemctl stop portkeeper; fi
  # Browser credentials are root-owned and the installer leaves them in place.
  if ! runuser -u portkeeper -- tar --one-file-system --exclude='./admin.json' -cpf - -C "$state" . > "$backup/state.tar"; then
    if (( was_running )); then systemctl start portkeeper; fi
    exit 1
  fi
  restore() {
    local result=$?
    if (( result != 0 )); then
      echo "Migration failed, restoring the previous version." >&2
      systemctl stop portkeeper || true
      install -m 0755 "$backup/portkeeper" "$app/.portkeeper-restore"
      mv -fT "$app/.portkeeper-restore" "$target"
      install -m 0644 "$backup/portkeeper.service" "$unit"
      runuser -u portkeeper -- tar -xpf - -C "$state" < "$backup/state.tar"
      if [[ "$source_config" != "$config" ]]; then rm -f -- "$config"; fi
      systemctl daemon-reload
      if (( was_running )); then systemctl start portkeeper; fi
    fi
    cleanup
  }
  trap restore EXIT
  if [[ "$source_config" != "$config" ]]; then
    ./portkeeper -config "$source_config" -managed-migrate-config > migrated.yaml
    runuser -u portkeeper -- sh -c 'set -C; umask 027; cat > "$1"' portkeeper-config "$config" < migrated.yaml
  fi
else
  progress "Preparing a fresh PortKeeper installation"
  public_bind=0.0.0.0
  case "${admin_host,,}" in
    localhost|localhost.|127.*|::1|\[::1\]) public_bind=127.0.0.1 ;;
  esac
  cat > initial.yaml <<YAML
version: 2
listen_addr: "$public_bind:8082"
default_ttl: "24h"
state_file: "/var/lib/portkeeper/state.json"
rate_limit_requests: 10
rate_limit_window: "1m"
trusted_proxies: []
admin:
  enabled: true
  listen_addr: "127.0.0.1:8083"
  https: false
access: []
firewall:
  protected_interfaces: []
YAML
  # mktemp's private directory remains inaccessible to the service account.
  runuser -u portkeeper -- sh -c 'umask 027; cat > "$1"' portkeeper-config "$config" < initial.yaml
fi
install -o root -g portkeeper -m 0755 portkeeper "$app/.portkeeper-new"
mv -fT "$app/.portkeeper-new" "$app/portkeeper"
install -o root -g portkeeper -m 0640 config.example.yaml "$app/config.example.yaml"
sed "s|/app/golang/PortKeeper|$app|g" portkeeper.service > unit
install -m 0644 unit "$unit"
systemctl daemon-reload
if [[ "$mode" == migrate ]] && (( was_running )); then
  systemctl start portkeeper
  healthy=0
  for _ in {1..15}; do
    if systemctl is-active --quiet portkeeper && [[ "$(curl -q --unix-socket /run/portkeeper/health.sock --max-time 3 --noproxy '*' -fsS http://localhost/health || true)" == "$release_tag" ]]; then
      healthy=1
      break
    fi
    sleep 1
  done
  (( healthy )) || exit 1
fi
printf '%s\n' "$app" > /etc/portkeeper/install-root
# Keep the systemd entry point immutable to the sandboxed worker.
bash -n portkeeper-update
install -o root -g root -m 0700 portkeeper-update "$updater/work/.worker-new"
mv -fT "$updater/work/.worker-new" "$updater/work/worker"
cat > updater-launcher <<'LAUNCHER'
#!/usr/bin/env bash
set -euo pipefail
exec /var/lib/portkeeper-update/work/worker "$@"
LAUNCHER
install -o root -g root -m 0755 updater-launcher /usr/local/libexec/portkeeper-update.new
mv -fT /usr/local/libexec/portkeeper-update.new /usr/local/libexec/portkeeper-update
for extension in service path timer; do
  install -m 0644 "portkeeper-update.$extension" "/etc/systemd/system/portkeeper-update.$extension"
done
"$updater/work/worker" --initialize-status "$release_tag"
systemctl daemon-reload
fi
# Provision browser credentials without exposing the password in arguments or output.
if [[ ! -e "$state/admin.json" && ! -L "$state/admin.json" ]]; then
  progress "Creating browser administrator"
  password_file=/root/portkeeper-admin.txt
  if [[ -e "$password_file" || -L "$password_file" ]]; then
    [[ -f "$password_file" && ! -L "$password_file" && $(stat -c '%u:%a' "$password_file") == 0:600 ]] || { echo "Unsafe administrator password file; operator review required." >&2; exit 1; }
  else
    (set -C; umask 077; openssl rand -hex 16 > "$password_file")
  fi
  "$app/portkeeper" -admin-create -admin-user admin < "$password_file"
fi
# A fresh unit may not have a loaded runtime state yet. Reset only a failed unit.
if systemctl is-failed --quiet portkeeper.service; then
  systemctl reset-failed portkeeper.service
fi
progress "Checking the administration HTTPS configuration"
bootstrap_info=$("$app/portkeeper" -config "$config" -bootstrap-info)
if ! grep -Eq '"admin_enabled"[[:space:]]*:[[:space:]]*true' <<<"$bootstrap_info"; then
  echo "The PortKeeper administration listener is disabled; enable it before mobile enrollment." >&2
  exit 1
fi
if ! grep -Eq '"direct_https"[[:space:]]*:[[:space:]]*true' <<<"$bootstrap_info"; then
  progress "Generating the self-signed TLS certificate for $admin_host"
  "$app/portkeeper" -config "$config" -bootstrap-tls-host "$admin_host" -bootstrap-admin-port "$admin_port"
  progress "Enabling the HTTPS administration listener"
  systemctl enable portkeeper.service
  systemctl restart portkeeper.service
else
  progress "Keeping the existing HTTPS certificate"
  systemctl enable portkeeper.service
  systemctl restart portkeeper.service
fi
healthy=0
for _ in {1..20}; do
  if systemctl is-active --quiet portkeeper && [[ "$(curl -q --unix-socket /run/portkeeper/health.sock --max-time 3 --noproxy '*' -fsS http://localhost/health || true)" == "$release_tag" ]]; then
    healthy=1
    break
  fi
  sleep 1
done
(( healthy )) || { echo "PortKeeper failed its local health check after HTTPS setup. Inspect: journalctl -u portkeeper.service -n 50 --no-pager" >&2; exit 1; }
bootstrap_info=$("$app/portkeeper" -config "$config" -bootstrap-info)
admin_listen_port=$(sed -nE 's/.*"listen_addr"[[:space:]]*:[[:space:]]*"[^"]*:([0-9]+)".*/\1/p' <<<"$bootstrap_info")
[[ "$admin_listen_port" =~ ^[0-9]{1,5}$ ]] && ((10#$admin_listen_port >= 1 && 10#$admin_listen_port <= 65535 )) || {
  echo "Could not determine the configured HTTPS administration port." >&2
  exit 1
}
if (( open_admin_port )); then
  if command -v ufw >/dev/null 2>&1; then
    ufw_status=$(LC_ALL=C ufw status 2>&1) || { echo "Could not inspect UFW status: $ufw_status" >&2; exit 1; }
    if grep -q '^Status: active$' <<<"$ufw_status"; then
      progress "Opening HTTPS administration TCP port $admin_listen_port to the Internet in UFW"
      ufw allow "$admin_listen_port/tcp"
      ufw_status=$(LC_ALL=C ufw status 2>&1) || { echo "Could not verify UFW rules: $ufw_status" >&2; exit 1; }
      grep -Eq "^$admin_listen_port/tcp[[:space:]]+ALLOW([[:space:]]+IN)?[[:space:]]+Anywhere[[:space:]]*$" <<<"$ufw_status" || {
        echo "UFW did not confirm public access to TCP port $admin_listen_port." >&2
        exit 1
      }
      echo "UFW allows TCP $admin_listen_port from Anywhere (IPv4; IPv6 follows the UFW IPv6 setting)."
    else
      progress "UFW is inactive; leaving host firewall state unchanged"
    fi
  else
    progress "UFW is not installed; leaving host firewall state unchanged"
  fi
else
  progress "Public UFW rule not requested; leaving host firewall unchanged"
fi
if (( ! reuse )) && [[ "$mode" == migrate && "$previous_version" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ && "$previous_version" != "$release_tag" ]]; then
  "$updater/work/worker" --record-install "$release_tag"
fi
printf 'PK_CLI:%s -config %s\n' "$app/portkeeper" "$config"
printf 'PK_RESULT:%s\n' "$bootstrap_info"
progress "HTTPS is ready; returning the public certificate"
if [[ "$verify_release" == 1 && ! -e "$trust" ]]; then
  install -o root -g root -m 0644 "$verify_key" "$trust"
fi
policy_tmp=$(mktemp /etc/portkeeper/.verify-release.XXXXXXXX)
printf '%s\n' "$verify_release" > "$policy_tmp"
chmod 0600 "$policy_tmp"
mv -fT "$policy_tmp" "$policy"
systemctl enable --now portkeeper-update.path portkeeper-update.timer
progress "Server installation and HTTPS bootstrap completed"
echo "Installed PortKeeper $release_tag. Configuration: $config"
if [[ -f /root/portkeeper-admin.txt && ! -L /root/portkeeper-admin.txt ]]; then
  echo "Initial browser administrator password: /root/portkeeper-admin.txt (root only; remove after retrieval)."
fi
