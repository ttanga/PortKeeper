#!/usr/bin/env bash
set -euo pipefail
umask 077
repo=ttanga/PortKeeper
red() { printf '\033[31m%s\033[0m\n' "$*" >&2; }
check_secrets() {
  local existing name found=0 answer
  existing=$(gh secret list --repo "$repo" --app actions --json name --jq '.[].name') || { red "Cannot check GitHub secrets; aborting."; exit 1; }
  for name in "$@"; do
    if grep -Fxq "$name" <<< "$existing"; then
      red "Existing GitHub secret: $name"
      found=1
    fi
  done
  if [[ $found == 1 ]]; then
    red "$risk"
    red "Continuing may overwrite existing secrets. GitHub cannot recover their old values."
    read -r -p "Type OVERWRITE to continue: " answer
    [[ "$answer" == OVERWRITE ]] || exit 1
  fi
}
put_secret() { gh secret set "$1" --repo "$repo" --app actions < "$2"; }
