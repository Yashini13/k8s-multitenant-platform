#!/usr/bin/env bash
# Give the local accounts (alice, bob, carol, platform-admin) random passwords.
# Passwords are stored ONLY in users/argocd/<account>.password (git-ignored, mode 600), never in Git.
# Idempotent: an existing password file is re-applied, not regenerated.
set -euo pipefail
cd "$(dirname "$0")/.."
# shellcheck source=scripts/argocd-lib.sh
source scripts/argocd-lib.sh
trap argocd_pf_stop EXIT
argocd_pf_start
admin_pw="$(argocd_admin_password)"
token="$(argocd_login admin "$admin_pw")"
[ -n "$token" ] || { echo "admin login failed" >&2; exit 1; }
mkdir -p users/argocd; chmod 700 users/argocd
for acct in alice bob carol platform-admin; do
  f="users/argocd/$acct.password"
  [ -s "$f" ] || { umask 077; openssl rand -base64 18 | tr -d '/+=\n' > "$f"; }
  body="$(jq -n --arg n "$acct" --arg c "$admin_pw" --arg p "$(cat "$f")" '{name:$n,currentPassword:$c,newPassword:$p}')"
  out="$(argocd_api "$token" PUT /api/v1/account/password "$body")"
  code="${out##*$'\n'}"
  [ "$code" = 200 ] || { echo "setting password for $acct failed (HTTP $code): ${out%$'\n'*}" >&2; exit 1; }
  echo "password set for $acct -> $f"
done
