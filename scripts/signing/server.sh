#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
risk="WARNING: changing the server signing key breaks existing installers and server updates until trust is migrated."
check_secrets PORTKEEPER_RELEASE_SIGNING_KEY
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
dir="${1:-$HOME/.portkeeper-signing/server}"
mkdir -p "$dir"
chmod 700 "$dir"
key="$dir/release-signing.pem"
pub="$dir/release-trust.pem"
if [[ ! -e "$key" ]]; then
  [[ ! -e "$pub" ]] || { red "Public key already exists without private key; aborting."; exit 1; }
  openssl ecparam -name prime256v1 -genkey -noout -out "$key"
fi
chmod 600 "$key"
openssl pkey -in "$key" -pubout -out "$pub"
printf 'Private key: %s\nPublic key: %s\n' "$key" "$pub"
# Never publish a key that the checked-out clients cannot verify.
if ! cmp -s "$pub" "$root/deploy/release-trust.pem" || ! python3 - "$pub" "$root/mobile/lib/enrollment.dart" <<'PY'
import pathlib, sys
sys.exit(0 if pathlib.Path(sys.argv[1]).read_text().strip() in pathlib.Path(sys.argv[2]).read_text() else 1)
PY
then
  red "New key does not match repository trust. GitHub secret was NOT changed."
  red "Review and migrate deploy/release-trust.pem, mobile enrollment trust, and existing VPS trust before rerunning."
  exit 1
fi
put_secret PORTKEEPER_RELEASE_SIGNING_KEY "$key"
echo "Server signing secret uploaded."
