#!/usr/bin/env bash
set +x
set -euo pipefail

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

[[ $# == 2 && $1 =~ ^[a-zA-Z0-9_-]+$ && $2 =~ ^[a-zA-Z0-9_-]+$ ]] ||
  fail 'Usage: eds-authorization.sh <org> <site>'
command -v jq >/dev/null || fail 'Install jq before running this script.'
config="https://admin.hlx.page/config/$1/sites/$2"

admin_token=${EDS_ADMIN_TOKEN:-}
unset EDS_ADMIN_TOKEN
if [[ -z "$admin_token" ]]; then
  if [[ -t 0 ]]; then
    # Readline can accept a pasted token longer than the terminal's line buffer.
    IFS= read -res -p 'Paste EDS admin token, then press Enter: ' admin_token ||
      fail 'Could not read the EDS admin token.'
    printf '\n' >&2
  else
    admin_token=$(cat) || fail 'Could not read the EDS admin token from stdin.'
  fi
fi
admin_token=${admin_token%$'\r'}
[[ -n "$admin_token" ]] || fail 'Provide EDS_ADMIN_TOKEN in the environment or pipe the token to stdin.'
[[ "$admin_token" != *[$'\r\n']* ]] || fail 'Copy only the token value, on one line.'

admin_request() {
  printf 'x-auth-token: %s\n' "$admin_token" |
    curl -q --silent --show-error --connect-timeout 10 --max-time 30 --header @- "$@"
}

tmp_dir=$(mktemp -d)
trap 'rm -f -- "$tmp_dir/access.json" "$tmp_dir/token.json"; rmdir -- "$tmp_dir"' EXIT
access_file="$tmp_dir/access.json"
access_url="$config/access/site.json"
status=$(admin_request --output "$access_file" --write-out '%{http_code}' "$access_url") ||
  fail 'Could not read site access settings.'
case "$status" in
  200) ;;
  404) printf '{}\n' > "$access_file" ;;
  *) fail "Reading site access settings returned HTTP $status." ;;
esac
jq -e 'type == "object" and ((.secretId // []) | type == "array")' "$access_file" >/dev/null ||
  fail 'The site access response was not a supported JSON object.'

status=$(admin_request --output "$tmp_dir/token.json" --write-out '%{http_code}' --request POST "$config/secrets.json") ||
  fail 'Could not confirm token creation. Check the site before retrying.'
[[ "$status" == 2[0-9][0-9] ]] || fail "Creating the site token returned HTTP $status."
token=$(< "$tmp_dir/token.json")
token_id=$(jq -er '.id | strings | select(length > 0)' <<< "$token") || fail 'The response did not contain a token ID.'
token_value=$(jq -er '.value | strings | select(length > 0)' <<< "$token") || fail 'The response did not contain a token value.'
access=$(jq -ce --arg id "$token_id" '.secretId = ((.secretId // []) + [$id] | unique)' "$access_file")

# The value is only returned at creation. Keep it available even if activation fails.
printf '%s\n' "$token_value"
status=$(admin_request --output /dev/null --write-out '%{http_code}' --request POST \
  --header 'Content-Type: application/json' --data "$access" "$access_url") ||
  fail "Created token $token_id, but could not confirm activation. Check site access before retrying."
[[ "$status" == 2[0-9][0-9] ]] || fail "Created token $token_id, but activation returned HTTP $status."
printf 'Enabled EDS site token %s for %s/%s. Check preview and live for any tier-specific overrides.\n' "$token_id" "$1" "$2" >&2
