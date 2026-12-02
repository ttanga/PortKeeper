#!/usr/bin/env bash
set -euo pipefail
umask 077
[[ $EUID == 0 ]] || exit 1
root=/var/lib/portkeeper-update
status=$root/status
job=$root/work
state=/var/lib/portkeeper
health=/run/portkeeper/health.sock
base=https://github.com/ttanga/PortKeeper/releases
publish_policy() {
  local value=0 fingerprint='' tmp
  if [[ -f /etc/portkeeper/verify-release ]]; then value=$(cat /etc/portkeeper/verify-release); fi
  if [[ -f /etc/portkeeper/release-trust.pem ]]; then
    fingerprint=$(openssl pkey -pubin -in /etc/portkeeper/release-trust.pem -outform DER 2>/dev/null | sha256sum | cut -d' ' -f1) || fingerprint=''
  fi
  tmp=$(mktemp "$status/.policy.XXXXXXXX")
  printf '{"verify_signature":%s,"fingerprint":"%s"}\n' "$([[ "$value" == 1 ]] && echo true || echo false)" "$fingerprint" > "$tmp"
  chmod 0644 "$tmp"
  mv -fT "$tmp" "$status/release-policy.json"
}
# Shared writer. The installer already holds the installation lock.
write_status() {
  local binary
  binary=$(cat /etc/portkeeper/install-root)
  case "$binary" in /app/golang/PortKeeper|/apps/golang/PortKeeper) ;; *) return 1;; esac
  "$binary/portkeeper" -update-write-status -- "$@"
}
if [[ "${1:-}" == --record-install ]]; then
  [[ $# == 2 && "$2" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || exit 2
  publish_policy
  write_status succeeded "$2" "$2" 'The installer completed and passed local health checks.' ''
  exit
fi
if [[ "${1:-}" == --initialize-status ]]; then
  [[ $# == 2 && "$2" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || exit 2
  publish_policy
  [[ -e "$status/current.json" ]] || write_status idle "$2" '' '' ''
  exit
fi
install_root=$(cat /etc/portkeeper/install-root)
case "$install_root" in /app/golang/PortKeeper|/apps/golang/PortKeeper) ;; *) exit 1;; esac
case "$(uname -m)" in x86_64) arch=amd64;; aarch64|arm64) arch=arm64;; *) exit 1;; esac
asset=portkeeper-linux-$arch.tar.gz
verify_arch() {
  local expected signature machine
  case "$arch" in amd64) expected='62 0';; arm64) expected='183 0';; esac
  signature=$(od -An -tu1 -N6 -- "$1" | xargs)
  machine=$(od -An -tu1 -j18 -N2 -- "$1" | xargs)
  [[ "$signature" == '127 69 76 70 2 1' && "$machine" == "$expected" ]]
}
exec 9>/run/lock/portkeeper-install.lock
flock -n 9 || exit 1
# Public read-only lock: the API can distinguish a live worker from stale JSON.
touch "$status/worker.lock"
chmod 0644 "$status/worker.lock"
exec 8<"$status/worker.lock"
flock -x 8
# Cover failures before the normal transaction trap is installed.
early_failure() {
  local rc=$?
  if (( rc != 0 )); then
    echo "PortKeeper updater exited before completing request (exit $rc)." >&2
    write_status failed "${installed:-}" "${previous_available:-}" "Updater interrupted or failed (exit $rc)." '' || true
  fi
}
trap early_failure EXIT
trap 'exit 124' TERM INT

# Publish policy before discovery throttling, including after upgrading an older worker.
publish_policy

updater_status() {
  write_status "$1" "$installed" "$available" "$2" "$notes"
}

request() {
  local url="${@: -1}" attempt code request_url
  local -a args=("${@:1:$#-1}")
  # Calls with URL first are also supported.
  if [[ "$1" == https://* ]]; then
    url=$1
    shift
    args=("$@")
  fi
  for attempt in 1 2 3; do
    request_url=$url
    case "$url" in
      */releases/download/*) request_url="$url?pk_nonce=$(openssl rand -hex 12)" ;;
    esac
    if curl -q --proto '=https' --proto-redir '=https' --connect-timeout 8 --max-time 90 \
      --fail --silent --show-error --location --max-redirs 5 -H 'Cache-Control: no-cache' "${args[@]}" "$request_url"; then
      return 0
    else
      code=$?
    fi
    printf 'Release request failed (attempt %s/3, curl exit %s): %s\n' "$attempt" "$code" "$url" >&2
    case "$code" in 5|6|7|18|22|28|52|55|56) ;; *) break ;; esac
    [[ "$attempt" -lt 3 ]] || break
    sleep "$attempt"
  done
  return "$code"
}

running_version() {
  curl -q --unix-socket "$health" --max-time 3 --noproxy '*' --fail --silent http://localhost/health
}

healthy() {
  local want=$1
  for _ in {1..15}; do
    if systemctl is-active --quiet portkeeper.service && [[ "$(running_version || true)" == "$want" ]]; then
      return 0
    fi
    sleep 1
  done
  return 1
}

rollback() {
  updater_status recovering 'Restoring the previous binary and persistent data.'
  if ! systemctl stop portkeeper.service; then
    updater_status failed 'Rollback could not stop the service.'
    return 1
  fi
  install -o root -g portkeeper -m 0755 "$job/backup/portkeeper" "$install_root/.rollback"
  mv -fT "$install_root/.rollback" "$install_root/portkeeper"
  if [[ "$(cat "$job/interrupted")" == replaced ]]; then
    if ! runuser -u portkeeper -- tar -xpf - -C "$state" < "$job/backup/state.tar"; then
      updater_status failed 'Rollback could not restore persistent data.'
      return 1
    fi
  fi
  if systemctl start portkeeper.service && healthy "$installed"; then
    rm -f "$job/interrupted"
    updater_status rolled_back 'The previous version was restored and passed local health checks.'
  else
    updater_status failed 'Rollback requires operator recovery.'
    return 1
  fi
}

complete_install() {
  # The stable launcher runs the root-owned worker from the managed work directory.
  # Activate only after the application has passed health checks and committed.
  if [[ -f "$job/backup/next-updater" ]]; then
    if [[ -f "$job/worker" ]]; then
      install -m 0700 "$job/worker" "$job/backup/previous-updater.new"
      if [[ ! -f "$job/backup/previous-updater" ]]; then
        mv -fT "$job/backup/previous-updater.new" "$job/backup/previous-updater"
      else
        rm -f "$job/backup/previous-updater.new"
      fi
    fi
    install -o root -g root -m 0700 "$job/backup/next-updater" "$job/.worker-new"
    mv -fT "$job/.worker-new" "$job/worker"
    sync -f "$job"
    "$job/worker" --initialize-status "$available"
  fi
  installed=$available
  updater_status succeeded 'The new version started and passed local health checks.'
  sync -f "$status"
  rm -f "$job/interrupted"
}

installed=$(running_version || true)
[[ "$installed" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || installed=
available=
notes=
# Preserve the last verified release on transient discovery failures.
previous_available=$(sed -n 's/.*"available":"\(v[0-9]*\.[0-9]*\.[0-9]*\)".*/\1/p' "$status/current.json" 2>/dev/null || true)
if [[ -f "$job/interrupted" ]]; then
  if [[ "$(cat "$job/interrupted")" == committed ]]; then
    available=$(cat "$job/backup/target-version")
    [[ "$available" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]
    complete_install
  else
    installed=$(cat "$job/backup/version")
    rollback
  fi
  exit
fi
incoming=$root/requests/request
# Recover an interrupted TLS operation before processing unrelated requests.
# A still-queued TLS request must be processed normally.
tls_journal=$state/config/config.yaml.tls-active.json
if [[ -e "$tls_journal" ]] && ! { [[ -f "$incoming" && ! -L "$incoming" ]] && [[ "$(stat -c '%s' "$incoming")" -le 128 ]] && grep -Fxq tls-apply "$incoming"; }; then
  available=$previous_available
  updater_status recovering 'Recovering interrupted TLS transaction.'
  if systemctl stop portkeeper.service &&
     { [[ ! -e "$tls_journal" ]] || runuser -u portkeeper -- "$install_root/portkeeper" -tls-local-change rollback; } &&
     systemctl start portkeeper.service; then
    if [[ -z "$installed" ]]; then
      for _ in {1..15}; do
        installed=$(running_version || true)
        [[ "$installed" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] && break
        sleep 1
      done
    fi
    if [[ "$installed" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] && healthy "$installed"; then
      runuser -u portkeeper -- rm -f -- "$tls_journal"
      updater_status rolled_back 'Interrupted TLS transaction recovered.'
      exit 0
    fi
  fi
  updater_status failed 'Interrupted TLS transaction requires recovery.'
  exit 1
fi
if [[ ! -e "$incoming" && ! -L "$incoming" ]]; then
  if grep -Eq '"phase":"(checking|installing|recovering)"' "$status/current.json"; then
    updater_status failed 'An interrupted operation did not change the running release.'
  fi
  # Five-minute discovery shares the worker lock and never installs automatically.
  if [[ -z "$installed" ]]; then
    echo 'PortKeeper updater: local health socket unavailable; release check skipped.' >&2
    exit 1
  fi
  # Recover stale status before the periodic discovery throttle.
  if grep -Eq '"phase":"(checking|installing|recovering|queued)"' "$status/current.json"; then
    available=$previous_available
    updater_status failed 'Previous updater operation was interrupted. Retry is available.'
  fi
  now=$(date +%s)
  last=0
  if [[ -f "$job/last-check" ]]; then read -r last < "$job/last-check" || last=0; fi
  [[ "$last" =~ ^[0-9]{1,12}$ ]] || last=0
  if (( now >= last && now - last < 300 )); then exit 0; fi
  intent=check
  updater_status checking 'Fetching and verifying the stable release manifest.'
else
# Leave the public request present during phase setup so concurrent submissions
# see either one queued request or an active operation.
available=$previous_available
updater_status queued 'Processing updater request.'
mv -fT -- "$incoming" "$job/request"
if [[ -L "$job/request" || ! -f "$job/request" ]] || [[ $(stat -c '%s' "$job/request") -gt 24000 ]]; then
  updater_status failed 'Malformed update request.'
  exit 1
fi
IFS= read -r intent < "$job/request"
rm -f "$job/request"
fi
# TLS rotation uses only the fixed service-account helper. Keep the journal
# until confirmation/recovery has been implemented by the transaction API.
if [[ "$intent" == tls-apply ]]; then
  available=$previous_available
  [[ -n "$installed" ]] || { updater_status failed 'TLS rotation requires a healthy service.'; exit 1; }
  tls_helper() {
    runuser -u portkeeper -- "$install_root/portkeeper" -tls-local-change "$1"
  }
  updater_status installing 'Applying TLS transaction.'
  if systemctl stop portkeeper.service && tls_helper apply && systemctl start portkeeper.service && healthy "$installed"; then
    # Confirmation removes the active journal. The helper checks the
    # persisted deadline rather than starting a second independent timer.
    while tls_helper pending; do sleep 1; done
    if [[ ! -e "$state/config/config.yaml.tls-active.json" ]]; then
      updater_status current 'TLS transaction confirmed.'
      exit 0
    fi
  fi
  updater_status recovering 'Restoring previous TLS configuration.'
  if systemctl stop portkeeper.service && { [[ ! -e "$tls_journal" ]] || tls_helper rollback; } && systemctl start portkeeper.service && healthy "$installed"; then
    runuser -u portkeeper -- rm -f -- "$state/config/config.yaml.tls-active.json"
    updater_status rolled_back 'Previous TLS configuration restored.'
  else
    updater_status failed 'TLS rollback requires operator recovery.'
    exit 1
  fi
  exit 0
fi
# A fixed restart request shares the release worker lock. No caller-supplied
# arguments or paths are passed to the privileged systemctl invocation.
if [[ "$intent" == restart ]]; then
  available=$previous_available
  if [[ -z "$installed" ]]; then
    updater_status failed 'Restart refused: local health socket unavailable.'
    exit 1
  fi
  if systemctl restart portkeeper.service && healthy "$installed"; then
    updater_status current 'PortKeeper restarted and passed local health checks.'
    exit 0
  fi
  updater_status failed 'PortKeeper restart failed local health verification.'
  exit 1
fi
if [[ "$intent" =~ ^policy\ (true|false)\ ([A-Za-z0-9+/=]*)$ ]]; then
  enabled=${BASH_REMATCH[1]}
  encoded=${BASH_REMATCH[2]}
  available=$previous_available
  keytmp=$(mktemp "$job/key.XXXXXXXX")
  policy_finish() {
    local rc=$?
    rm -f -- "$keytmp" || true
    if (( rc != 0 )); then
      updater_status failed "Release policy could not be saved (exit $rc). See updater journal." || true
    fi
  }
  trap policy_finish EXIT
  if [[ -n "$encoded" ]]; then
    if ! printf '%s' "$encoded" | base64 -d > "$keytmp" || ! openssl pkey -pubin -in "$keytmp" -noout; then
      updater_status failed 'Invalid release public key.'
      exit 1
    fi
  elif [[ "$enabled" == true ]] && ! openssl pkey -pubin -in /etc/portkeeper/release-trust.pem -noout; then
    updater_status failed 'A valid release public key is required.'
    exit 1
  fi
  if [[ -n "$encoded" ]]; then
    install -m 0644 "$keytmp" /etc/portkeeper/.release-trust.new
    mv -fT /etc/portkeeper/.release-trust.new /etc/portkeeper/release-trust.pem
  fi
  printf '%s\n' "$([[ "$enabled" == true ]] && echo 1 || echo 0)" > /etc/portkeeper/.verify-release.new
  chmod 0600 /etc/portkeeper/.verify-release.new
  mv -fT /etc/portkeeper/.verify-release.new /etc/portkeeper/verify-release
  publish_policy
  echo "PortKeeper release policy changed: $enabled"
  if [[ -n "$available" && "$available" != "$installed" && "$(printf '%s\n' "$installed" "$available" | sort -V | tail -1)" == "$available" ]]; then
    updater_status available 'Release verification policy saved.'
  else
    updater_status current 'Release verification policy saved.'
  fi
  exit 0
fi
updater_status checking 'Fetching and verifying the stable release manifest.'
override=
if [[ "$intent" =~ ^start\ (v[0-9]+\.[0-9]+\.[0-9]+)\ (true|false)$ ]]; then
  override=${BASH_REMATCH[2]}
  intent="start ${BASH_REMATCH[1]}"
fi
if [[ $intent != check && ! $intent =~ ^start\ v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  updater_status failed 'Malformed update request.'
  exit 1
fi

finish() {
  local result=$?
  if (( result != 0 )); then
    if [[ -f "$job/interrupted" && "$(cat "$job/interrupted")" != committed ]]; then
      rollback || true
    elif [[ ! -f "$job/interrupted" ]]; then
      available=$previous_available
      updater_status failed "Release verification or preparation failed (exit $result)."
    fi
  fi
  if [[ -n "${scratch:-}" ]]; then rm -rf -- "$scratch"; fi
}
trap finish EXIT
[[ -n "$installed" ]]
policy=/etc/portkeeper/verify-release
trust=/etc/portkeeper/release-trust.pem
verify_release=0
if [[ -e "$policy" || -L "$policy" ]]; then
  [[ -f "$policy" && ! -L "$policy" && $(stat -c '%u:%a' "$policy") == 0:600 ]]
  verify_release=$(cat "$policy")
  [[ "$verify_release" == 0 || "$verify_release" == 1 ]]
fi
if [[ "$override" == true ]]; then verify_release=1; elif [[ "$override" == false ]]; then verify_release=0; fi
publish_policy
if [[ "$intent" != check && "$verify_release" == 1 ]]; then
  [[ -f "$trust" && ! -L "$trust" && $(stat -c %u "$trust") == 0 ]]
  (( (8#$(stat -c %a "$trust") & 022) == 0 ))
fi
scratch=$(mktemp -d "$job/download.XXXXXXXX")
trap 'exit 1' TERM INT
tag_url=$(request -o /dev/null -w '%{url_effective}' "$base/latest")
[[ "$tag_url" == "$base/tag/"* ]]
available=${tag_url#"$base/tag/"}
if [[ ! $available =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  available=
  exit 1
fi
download=$base/download/$available
request "$download/checksums.txt" --max-filesize 32768 -o "$scratch/checksums.txt"
if [[ "$intent" != check && "$verify_release" == 1 ]]; then
  request "$download/checksums.txt.sig" --max-filesize 8192 -o "$scratch/checksums.txt.sig"
  openssl dgst -sha256 -verify "$trust" -signature "$scratch/checksums.txt.sig" "$scratch/checksums.txt" >/dev/null
fi
# Check version and checksum in both verification modes.
grep -Fxq "# version $available" "$scratch/checksums.txt"
hash=$(awk -v asset="$asset" '$2 == asset {print $1}' "$scratch/checksums.txt")
[[ "$hash" =~ ^[0-9a-f]{64}$ ]]
notes_hash=$(awk '$2 == "release-notes.txt" {print $1}' "$scratch/checksums.txt")
if [[ -n "$notes_hash" ]]; then
  [[ "$notes_hash" =~ ^[0-9a-f]{64}$ ]]
  request "$download/release-notes.txt" --max-filesize 16384 -o "$scratch/release-notes.txt"
  (cd "$scratch" && printf '%s  release-notes.txt\n' "$notes_hash" | sha256sum -c --strict -)
  notes=$(cat "$scratch/release-notes.txt")
fi
printf '%s\n' "$(date +%s)" > "$job/last-check"
printf '%s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" > "$status/.last-successful-check"
chmod 0644 "$status/.last-successful-check"
mv -fT "$status/.last-successful-check" "$status/last-successful-check"
if [[ "$available" == "$installed" || "$(printf '%s\n' "$installed" "$available" | sort -V | tail -1)" != "$available" ]]; then
  updater_status current 'The installed version already meets or exceeds the stable release.'
  exit
fi
if [[ "$intent" == check ]]; then
  updater_status available 'A newer stable release is available. Signature verification occurs during installation.'
  exit
fi
[[ "$intent" == "start $available" ]]
request "$download/$asset" --max-filesize 67108864 -o "$scratch/$asset"
(cd "$scratch" && printf '%s  %s\n' "$hash" "$asset" | sha256sum -c --strict -)
# Extract only the named binary as bytes, without applying archive metadata.
tar -xOzf "$scratch/$asset" portkeeper > "$scratch/portkeeper"
verify_arch "$scratch/portkeeper"
tar -xOzf "$scratch/$asset" portkeeper-update > "$scratch/next-updater"
test -s "$scratch/next-updater"
bash -n "$scratch/next-updater"
updater_status installing 'Taking a backup and installing the verified binary.'
mkdir -p "$job/backup"
rm -f "$job/backup/state.tar" "$job/backup/previous-updater" "$job/backup/next-updater"
install -m 0700 "$scratch/next-updater" "$job/backup/next-updater"
install -m 0755 "$install_root/portkeeper" "$job/backup/portkeeper"
printf '%s\n' "$installed" > "$job/backup/version"
printf '%s\n' "$available" > "$job/backup/target-version"
printf 'preparing\n' > "$job/interrupted"
sync -f "$job"
systemctl stop portkeeper.service
# Archive as the service user so file traversal has no root privileges.
# The worker leaves the root-owned browser credentials in place.
runuser -u portkeeper -- tar --one-file-system --exclude='./admin.json' -cpf - -C "$state" . > "$job/backup/state.tar"
printf 'replaced\n' > "$job/interrupted.new"
mv -fT "$job/interrupted.new" "$job/interrupted"
sync -f "$job"
install -o root -g portkeeper -m 0755 "$scratch/portkeeper" "$install_root/.portkeeper-new"
mv -fT "$install_root/.portkeeper-new" "$install_root/portkeeper"
systemctl start portkeeper.service
healthy "$available"
sync -f "$install_root"
sync -f "$state"
printf 'committed\n' > "$job/interrupted.new"
mv -fT "$job/interrupted.new" "$job/interrupted"
sync -f "$job"
complete_install
