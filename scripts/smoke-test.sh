#!/usr/bin/env bash
set +x
set -euo pipefail

script_dir=.
if [[ ${BASH_SOURCE[0]} == */* ]]; then script_dir=${BASH_SOURCE[0]%/*}; fi
source "$script_dir/config.sh"
source "$script_dir/test-http.sh"

check_front_origin
[[ ${FIXTURE_PATH:-} == /live/* && ${MISSING_PATH:-} == /live/* &&
   "$FIXTURE_PATH" != "$MISSING_PATH" ]] || fail 'Set distinct FIXTURE_PATH and MISSING_PATH values under /live/.'
for path in "$FIXTURE_PATH" "$MISSING_PATH"; do
  [[ "$path" != *[?#[:space:]]* ]] || fail 'Fixture paths must not include a query, fragment, or whitespace.'
done
case ${ALLOW_WARM_CACHE:-0} in
  0|1) ;;
  *) fail 'ALLOW_WARM_CACHE must be 0 or 1.' ;;
esac
case ${RESET_CACHE:-0} in
  0|1) ;;
  *) fail 'RESET_CACHE must be 0 or 1.' ;;
esac

read_test_auth

tmp_dir=$(mktemp -d)
trap 'rm -rf -- "$tmp_dir"' EXIT
response_headers="$tmp_dir/headers"
body="$tmp_dir/body"

header() {
  awk -v name="$1" '
    /^HTTP\// { value = "" }
    tolower(substr($0, 1, length(name) + 1)) == tolower(name ":") {
      value = substr($0, length(name) + 2)
      sub(/\r$/, "", value)
      sub(/^[[:space:]]+/, "", value)
    }
    END { print value }
  ' "$response_headers"
}

send() {
  local access=$1 url=$2
  : > "$body"
  test_curl "$access" --dump-header "$response_headers" --output "$body" --write-out '%{http_code}' -- "$url"
}

check_client_headers() {
  local label=$1 name
  [[ "$(header Cache-Control)" == no-store ]] || fail "$label: response must be no-store for the client."
  for name in CDN-Cache-Control Cloudflare-CDN-Cache-Control Cache-Tag X-Cache-Tag; do
    [[ -z "$(header "$name")" ]] || fail "$label: $name must not reach the client."
  done
}

check_fixture() {
  local label=$1 path=$2 expected_status=$3 status cache
  local url="$origin$path"

  status=$(send authenticated "$url") || fail "$label: first authenticated request failed."
  [[ "$status" == "$expected_status" ]] || fail "$label: expected HTTP $expected_status, got $status."
  cache=$(header X-Test-Cache)
  if [[ "$cache" == HIT && ${ALLOW_WARM_CACHE:-0} != 1 ]]; then
    fail "$label: first request hit a warm cache. Wait for expiry or set ALLOW_WARM_CACHE=1 to check reuse only."
  fi
  [[ "$cache" == MISS || "$cache" == HIT ]] || fail "$label: expected MISS or HIT, got ${cache:-no X-Test-Cache header}."
  check_client_headers "$label first request"
  local content_type
  content_type=$(header Content-Type)
  [[ "$content_type" == application/json || "$content_type" == application/json\;* ]] || fail "$label: response is not JSON."
  node -e 'try { const data = JSON.parse(require("node:fs").readFileSync(process.argv[1], "utf8")); if (!data || typeof data !== "object" || (process.argv[2] === "404" && typeof data.error !== "string")) process.exit(1); } catch { process.exit(1); }' \
    "$body" "$expected_status" || fail "$label: unexpected JSON body."
  cp "$body" "$tmp_dir/first-body"

  status=$(send authenticated "$url") || fail "$label: second authenticated request failed."
  [[ "$status" == "$expected_status" && "$(header X-Test-Cache)" == HIT ]] ||
    fail "$label: expected HTTP $expected_status and HIT on the second request; got HTTP $status, cache ${cache:-unknown} on the first and $(header X-Test-Cache) on the second."
  check_client_headers "$label cache hit"
  cmp -s "$tmp_dir/first-body" "$body" || fail "$label: cached body differs from the first response."

  status=$(send anonymous "$url") || fail "$label: anonymous request failed."
  [[ "$status" == 401 ]] || fail "$label: expected HTTP 401 without credentials, got $status."
  [[ "$(header WWW-Authenticate)" == 'Basic realm="da-sc cache test"' &&
     "$(header Cache-Control)" == no-store && -z "$(header X-Test-Cache)" &&
     "$(cat "$body")" == 'Sign-in required' ]] || fail "$label: expected the front Worker's login response, not cached content."

  printf 'PASS: %s — HTTP %s %s → HIT; anonymous 401\n' "$label" "$expected_status" "$cache"
}

if [[ ${RESET_CACHE:-0} == 1 ]]; then
  status=$(purge_test_cache --output "$body" --write-out '%{http_code}') ||
    fail 'Local cache reset request failed.'
  [[ "$status" == 200 ]] || fail "Local cache reset: expected HTTP 200, got $status."
  node -e 'try { const { entries } = JSON.parse(require("node:fs").readFileSync(process.argv[1], "utf8")); if (!Array.isArray(entries) || entries.length !== 2 || !process.argv.slice(2).every(path => entries.some(entry => entry.path === path && typeof entry.deleted === "boolean"))) process.exit(1); } catch { process.exit(1); }' \
    "$body" "$FIXTURE_PATH" "$MISSING_PATH" || fail 'Local cache reset returned unexpected fixture paths.'
  printf 'PASS: local cache reset completed\n'
fi

check_fixture 'Published fixture' "$FIXTURE_PATH" 200
check_fixture 'Missing fixture' "$MISSING_PATH" 404
