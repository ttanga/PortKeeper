#!/usr/bin/env bash
# Run only inside the disposable, network-disabled fixture container.
set -euo pipefail
[[ -f /.dockerenv && -r /fixtures/portkeeper-v2.3.1 && ! -e /var/lib/portkeeper ]]
case "$(uname -m)" in aarch64) arch=arm64;; x86_64) arch=amd64;; *) exit 1;; esac
umask 077
app=/app/golang/PortKeeper
state=/var/lib/portkeeper
root=/var/lib/portkeeper-update
unit=/etc/systemd/system/portkeeper.service
install -d -m 0755 /opt/portkeeper-fixture/bin /etc/portkeeper /etc/systemd/system /app/golang /run/lock
export PATH=/opt/portkeeper-fixture/bin:$PATH

cat > /opt/portkeeper-fixture/bin/systemctl <<'SH'
#!/usr/bin/env bash
set -eu
app=/app/golang/PortKeeper
state=/var/lib/portkeeper
runtime=/run/portkeeper
pid=/run/portkeeper-fixture.pid
case "$1" in
  show)
    case "$*" in
      *LoadState*) printf '%s\n' loaded;;
      *ExecStart*) printf '{ path=%s/portkeeper ; }\n' "$app";;
      *) exit 1;;
    esac
    ;;
  stop)
    if [[ -e "$pid" ]]; then
      running=$(cat "$pid")
      kill "$running" 2>/dev/null || true
      for _ in {1..50}; do
        kill -0 "$running" 2>/dev/null || break
        sleep .02
      done
      rm -f "$pid" "$runtime/health.sock"
    fi
    ;;
  start)
    if [[ -e /run/portkeeper-interrupt-start ]]; then
      rm /run/portkeeper-interrupt-start
      printf '[]\n' > "$state/state.json"
      kill -KILL "$PPID"
      exit 1
    fi
    if [[ -e /run/portkeeper-fail-start ]]; then
      rm /run/portkeeper-fail-start
      printf '[]\n' > "$state/state.json"
      exit 1
    fi
    config="$app/config.yaml"
    [[ ! -f "$state/config/config.yaml" ]] || config="$state/config/config.yaml"
    install -d -o portkeeper -g portkeeper -m 0750 "$runtime"
    setpriv --reuid=portkeeper --regid=portkeeper --init-groups "$app/portkeeper" \
      -config "$config" -health-socket "$runtime/health.sock" 9>&- >> /run/portkeeper-fixture.log 2>&1 &
    printf '%s\n' "$!" > "$pid"
    ;;
  is-active) [[ -e "$pid" ]] && kill -0 "$(cat "$pid")" 2>/dev/null;;
  daemon-reload|enable|disable) ;;
  *) exit 1;;
esac
SH
cat > /opt/portkeeper-fixture/bin/curl <<'SH'
#!/usr/bin/env bash
set -eu
if [[ " $* " == *' --unix-socket '* ]]; then
  exec /usr/bin/curl "$@"
fi
base=https://github.com/ttanga/PortKeeper/releases
out= url=
while (($#)); do
  case "$1" in
    -o) out=$2; shift;;
    "$base"/*) url=$1;;
  esac
  shift
done
[[ -n "$out" && -n "$url" ]]
if [[ "$url" == "$base/latest" ]]; then
  printf '%s/tag/%s' "$base" "$(cat /releases/latest)"
  exit
fi
relative=${url#"$base/download/"}
[[ "$relative" =~ ^v[0-9]+[.][0-9]+[.][0-9]+/[a-z0-9.-]+$ ]]
cp -- "/releases/$relative" "$out"
SH
cat > /opt/portkeeper-fixture/bin/firewall <<'SH'
#!/usr/bin/env bash
printf '%s %s\n' "${0##*/}" "$*" >> /run/portkeeper-fixture-firewall
SH
chmod 0755 /opt/portkeeper-fixture/bin/{systemctl,curl,firewall}
for name in iptables ip6tables ipset; do
  ln -s firewall "/opt/portkeeper-fixture/bin/$name"
done

useradd --system --user-group --home-dir /nonexistent --shell /usr/sbin/nologin portkeeper
install -o portkeeper -g portkeeper -m 0600 /dev/null /run/portkeeper-fixture-firewall
install -d -o portkeeper -g portkeeper -m 0750 "$state"
install -d -o root -g portkeeper -m 0750 "$app"
install -o root -g portkeeper -m 0755 /fixtures/portkeeper-v2.3.1 "$app/portkeeper"
cat > "$unit" <<UNIT
[Service]
ExecStart=$app/portkeeper -config $app/config.yaml
UNIT
cat > "$app/config.yaml" <<'YAML'
listen_addr: 127.0.0.1:18787
state_file: /var/lib/portkeeper/state.json
default_ttl: 1h
access:
  - guid: fixture-linux-alias-one
    port: 443
    allowed_networks: [198.51.100.0/24]
  - guid: fixture-linux-alias-two
    port: 443
    allowed_networks: ['2001:db8:1::/64']
YAML
chown root:portkeeper "$app/config.yaml"
chmod 0640 "$app/config.yaml"
expiry=$(date -u -d '+30 minutes' '+%Y-%m-%dT%H:%M:%SZ')
printf '[{"port":443,"ip":"192.0.2.25","expires_at":"%s"}]\n' "$expiry" > "$state/state.json"
chown portkeeper:portkeeper "$state/state.json"
printf '%s\n' local-linux-fixture | "$app/portkeeper" -admin-create >/dev/null
admin_hash=$(sha256sum "$state/admin.json")

mkdir /releases
openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out /run/portkeeper-fixture-signing.pem
openssl pkey -in /run/portkeeper-fixture-signing.pem -pubout -out /etc/portkeeper/release-trust.pem
release() {
  local version=$1 binary=$2 work=/releases/$1/stage
  mkdir -p "$work"
  cp -- "$binary" "$work/portkeeper"
  cp /fixtures/config.example.yaml /fixtures/portkeeper.service /fixtures/portkeeper-update.{service,path,timer} "$work/"
  cp /fixtures/update-release.sh "$work/portkeeper-update"
  (
    cd "/releases/$version"
    tar -czf "portkeeper-linux-$arch.tar.gz" -C stage portkeeper config.example.yaml portkeeper.service \
      portkeeper-update portkeeper-update.service portkeeper-update.path portkeeper-update.timer
    printf '# version %s\n' "$version" > checksums.txt
    sha256sum "portkeeper-linux-$arch.tar.gz" >> checksums.txt
    openssl dgst -sha256 -sign /run/portkeeper-fixture-signing.pem -out checksums.txt.sig checksums.txt
  )
}
release v2.3.1 /fixtures/portkeeper-v2.3.1
release v2.3.2 /fixtures/portkeeper-v2.3.2
release v2.3.3 /bin/false
# Keep the archive signed and the binary otherwise intact, with the wrong ELF machine.
printf '\000\000' | dd of=/releases/v2.3.3/stage/portkeeper bs=1 seek=18 conv=notrunc status=none
mv /releases/v2.3.3/stage/portkeeper /run/wrong-arch
release v2.3.3 /run/wrong-arch

health() {
  local expected=$1
  for _ in {1..50}; do
    if [[ "$(curl --unix-socket /run/portkeeper/health.sock -fsS http://localhost/health 2>/dev/null || true)" == "$expected" ]]; then
      return
    fi
    sleep .1
  done
  cat /run/portkeeper-fixture.log
  return 1
}
assert_grant() {
  grep -Fq "\"expires_at\":\"$expiry\"" "$state/state.json"
  [[ "$(sha256sum "$state/admin.json")" == "$admin_hash" ]]
}
phase() {
  grep -Fq "\"phase\":\"$1\"" "$root/status/current.json"
}
update() {
  printf '%s\n' "$1" > "$root/requests/request"
  bash /usr/local/libexec/portkeeper-update
}
expect_failure() {
  if "$@"; then
    echo "Unexpected success in negative test" >&2
    exit 1
  fi
}

systemctl start portkeeper
health v2.3.1
sed 's/@RELEASE_TAG@/v2.3.1/g' /fixtures/install-release.sh > /run/install-fixture
touch /run/portkeeper-fail-start
expect_failure bash /run/install-fixture
health v2.3.1
test ! -e "$state/config/config.yaml"
test ! -e /usr/local/libexec/portkeeper-update
assert_grant
echo 'PASS migration restart failure restored the prior unit, binary and state'
bash /run/install-fixture
health v2.3.1
grep -Fqx 'version: 2' "$state/config/config.yaml"
test "$(grep -Fc 'port_id: tcp-443' "$state/config/config.yaml")" -eq 2
assert_grant
grep -Fq -- '-s 198.51.100.0/24 -j ACCEPT' /run/portkeeper-fixture-firewall
grep -Fq -- '-s 2001:db8:1::/64 -j ACCEPT' /run/portkeeper-fixture-firewall
grep -Fq 'ipset add pk_443_v4 192.0.2.25 timeout' /run/portkeeper-fixture-firewall
for alias in fixture-linux-alias-one fixture-linux-alias-two; do
  /usr/bin/curl -fsS --noproxy '*' "http://127.0.0.1:18787/$alias" >/dev/null
done
echo 'PASS migration, alias/IPv4/IPv6 rule restoration and original expiry'

echo v2.3.2 > /releases/latest
mv /etc/portkeeper/release-trust.pem /run/release-trust.pem
expect_failure update check
phase failed
mv /run/release-trust.pem /etc/portkeeper/release-trust.pem
chmod 0666 /etc/portkeeper/release-trust.pem
expect_failure update check
phase failed
chmod 0644 /etc/portkeeper/release-trust.pem
mv /releases/v2.3.2/checksums.txt.sig /run/checksums.txt.sig
printf 'invalid\n' > /releases/v2.3.2/checksums.txt.sig
expect_failure update check
phase failed
mv /run/checksums.txt.sig /releases/v2.3.2/checksums.txt.sig
update check
phase available
archive=/releases/v2.3.2/portkeeper-linux-$arch.tar.gz
cp "$archive" /run/good-archive
printf 'invalid\n' > "$archive"
expect_failure update 'start v2.3.2'
phase failed
mv /run/good-archive "$archive"
echo v2.3.3 > /releases/latest
expect_failure update 'start v2.3.3'
phase failed
health v2.3.1
echo 'PASS missing or writable trust key, invalid signature/checksum and wrong architecture'

echo v2.3.2 > /releases/latest
touch /run/portkeeper-fail-start
expect_failure update 'start v2.3.2'
phase rolled_back
health v2.3.1
assert_grant
echo 'PASS startup failure restored binary, state and browser credentials'

touch /run/portkeeper-interrupt-start
expect_failure update 'start v2.3.2'
test -f "$root/work/interrupted"
bash /usr/local/libexec/portkeeper-update
phase rolled_back
health v2.3.1
assert_grant
echo 'PASS interrupted update recovered on next worker invocation'

(
  flock -n 9
  expect_failure update check
  test -f "$root/requests/request"
) 9>/run/lock/portkeeper-install.lock
bash /usr/local/libexec/portkeeper-update
phase available
update 'start v2.3.2'
phase succeeded
health v2.3.2
assert_grant
grep -Fq '"phase":"rolled_back"' "$root/status/history.json"
grep -Fq '"phase":"succeeded"' "$root/status/history.json"
echo 'PASS worker lock, successful upgrade, preserved expiry and durable history'
