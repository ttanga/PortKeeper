#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
risk="WARNING: a different Android signing key prevents updating previously installed APKs."
check_secrets PORTKEEPER_ANDROID_KEYSTORE_BASE64 PORTKEEPER_ANDROID_STORE_PASSWORD PORTKEEPER_ANDROID_KEY_ALIAS PORTKEEPER_ANDROID_KEY_PASSWORD
dir="${1:-$HOME/.portkeeper-signing}"
mkdir -p "$dir"
chmod 700 "$dir"
key="$dir/portkeeper-release.jks"
password="$dir/password.txt"
if [[ ! -e "$key" && ! -e "$password" ]]; then
  openssl rand -hex 24 > "$password"
  export PK_SIGN_PASSWORD=$(cat "$password")
  keytool -genkeypair -keystore "$key" -storetype JKS -alias portkeeper -keyalg RSA -keysize 4096 -validity 10000 -storepass:env PK_SIGN_PASSWORD -keypass:env PK_SIGN_PASSWORD -dname "CN=PortKeeper, O=PortKeeper"
  unset PK_SIGN_PASSWORD
fi
[[ -f "$key" && -s "$password" ]] || { red "Incomplete local key backup; aborting."; exit 1; }
chmod 600 "$key" "$password"
export PK_SIGN_PASSWORD=$(cat "$password")
keytool -list -keystore "$key" -storepass:env PK_SIGN_PASSWORD -alias portkeeper >/dev/null
unset PK_SIGN_PASSWORD
base64 < "$key" | tr -d '\n' | gh secret set PORTKEEPER_ANDROID_KEYSTORE_BASE64 --repo "$repo" --app actions
put_secret PORTKEEPER_ANDROID_STORE_PASSWORD "$password"
printf '%s' portkeeper | gh secret set PORTKEEPER_ANDROID_KEY_ALIAS --repo "$repo" --app actions
put_secret PORTKEEPER_ANDROID_KEY_PASSWORD "$password"
echo "Android secrets uploaded. Back up $key and $password securely."
