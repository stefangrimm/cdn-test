#!/usr/bin/env bash
set +x
set -euo pipefail

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

script_dir=.
if [[ ${BASH_SOURCE[0]} == */* ]]; then script_dir=${BASH_SOURCE[0]%/*}; fi
source "$script_dir/config.sh"

[[ $# == 0 || ( $# == 1 && $1 == --public ) ]] || fail 'Usage: e2e-test.sh [--public]'

if [[ $# == 0 ]]; then
  [[ "$PROTECTED_EDS_FIXTURE_URL" =~ ^https://[a-zA-Z0-9-]+\.aem\.live/[^?#[:space:]]+$ ]] ||
    fail 'Set PROTECTED_EDS_FIXTURE_URL to the direct .aem.live URL of the published HTML fixture.'
  bash "$script_dir/smoke-test.sh"
  unset PASSWORD
  status=$(curl -q --silent --show-error --connect-timeout 10 --max-time 30 \
    --output /dev/null --write-out '%{http_code}' -- "$PROTECTED_EDS_FIXTURE_URL") ||
    fail 'Protected EDS fixture: direct anonymous request failed.'
  [[ "$status" == 401 ]] || fail "Protected EDS fixture: expected HTTP 401 without a token, got $status."
  printf 'PASS: protected EDS HTML fixture — direct anonymous HTTP 401\n'
  printf 'SKIP: direct da-sc header checks — public-fixture mode only\n'
  exit 0
fi

[[ ${DA_SC_ORIGIN:-} =~ ^https://[^/?#@[:space:]]+/?$ ]] || fail 'Set DA_SC_ORIGIN to the public HTTPS origin of da-sc-cdn-test.'
[[ ${EXPECTED_CDN_TTL:-300} =~ ^[1-9][0-9]*$ ]] || fail 'EXPECTED_CDN_TTL must be a positive number of seconds.'
[[ -z ${REDIRECT_PATH:-} && -z ${REDIRECT_LOCATION:-} ||
   ${REDIRECT_PATH:-} == /live/* && -n ${REDIRECT_LOCATION:-} ]] ||
  fail 'Set both REDIRECT_PATH and REDIRECT_LOCATION, or leave both unset.'

bash "$script_dir/smoke-test.sh"
unset PASSWORD

front_host=${FRONT_URL#https://}
front_host=${front_host%/}
origin=${DA_SC_ORIGIN%/}
ttl=${EXPECTED_CDN_TTL:-300}
tmp_dir=$(mktemp -d)
trap 'rm -rf -- "$tmp_dir"' EXIT
response_headers="$tmp_dir/headers"
body="$tmp_dir/body"

header() {
  awk -v name="$1" '
    /^HTTP\// { value = "" }
    tolower(substr($0, 1, length(name) + 1)) == tolower(name ":") {
      part = substr($0, length(name) + 2)
      sub(/\r$/, "", part)
      sub(/^[[:space:]]+/, "", part)
      value = value ? value ", " part : part
    }
    END { print value }
  ' "$response_headers"
}

has_directive() {
  printf '%s\n' "$1" | tr -d '[:blank:]' | grep -iqE "(^|,)$2(,|$)"
}

expect_status() {
  local label=$1 expected=$2 path=$3 status
  shift 3
  # curl may leave an existing output file untouched on a bodyless response.
  : > "$body"
  status=$(curl -q --silent --show-error --connect-timeout 10 --max-time 30 \
    --dump-header "$response_headers" --output "$body" --write-out '%{http_code}' \
    --header 'X-BYO-CDN-Type: cloudflare' --header "X-Forwarded-Host: $front_host" \
    "$@" -- "$origin$path") || fail "$label: request failed."
  [[ "$status" == "$expected" ]] || fail "$label: expected HTTP $expected, got $status."
}

expect_policies() {
  local label=$1 cc cdn
  cc=$(header Cache-Control)
  cdn=$(header CDN-Cache-Control)
  has_directive "$cc" 'max-age=[1-9][0-9]*' || fail "$label: missing positive browser max-age."
  ! has_directive "$cc" '(s-maxage|private|no-store|no-cache)(=[^,]+)?' || fail "$label: unexpected browser cache directive."
  has_directive "$cdn" "max-age=$ttl" || fail "$label: expected CDN-Cache-Control max-age=$ttl."
  ! has_directive "$cdn" '(private|no-store|no-cache)(=[^,]+)?' || fail "$label: CDN policy forbids caching."
}

expect_tags() {
  [[ -n "$(header Cache-Tag)" || -n "$(header X-Cache-Tag)" ]] ||
    fail "$1: neither Cloudflare purge tag header survived the response."
}

expect_json() {
  local type
  type=$(header Content-Type)
  [[ "$type" == application/json || "$type" == application/json\;* ]] || fail "$1: expected JSON Content-Type."
}

expect_status 'Origin published fixture' 200 "$FIXTURE_PATH"
expect_json 'Origin published fixture'
expect_policies 'Origin published fixture'
expect_tags 'Origin published fixture'
has_directive "$(header Access-Control-Expose-Headers)" 'etag' || fail 'Origin published fixture: ETag is not exposed to browsers.'
[[ -z "$(header Last-Modified)" ]] || fail 'Origin published fixture: unexpected Last-Modified validator.'
etag=$(header ETag)
expected_etag=$(node -e 'const hash = require("node:crypto").createHash("sha256").update(require("node:fs").readFileSync(process.argv[1])).digest("hex"); console.log(`W/"${hash}"`);' "$body")
[[ "$etag" == "$expected_etag" ]] || fail 'Origin published fixture: ETag is not the weak SHA-256 of the response body.'
cp "$body" "$tmp_dir/published"
printf 'PASS: origin 200 — JSON, browser and CDN policies, purge tags, JSON ETag\n'

expect_status 'Matching validator' 304 "$FIXTURE_PATH" --header "If-None-Match: $etag"
[[ ! -s "$body" ]] || fail 'Matching validator: 304 must be bodyless.'
[[ "$(header ETag)" == "$etag" ]] || fail 'Matching validator: 304 did not preserve the ETag.'
expect_policies 'Matching validator'

expect_status 'Nonmatching validator' 200 "$FIXTURE_PATH" --header 'If-None-Match: "cdn-test-nonmatching"'
[[ "$(header ETag)" == "$etag" ]] && cmp -s "$tmp_dir/published" "$body" ||
  fail 'Nonmatching validator: expected the unchanged body and ETag; check that the fixture stayed stable.'
printf 'PASS: origin revalidation — matching ETag returns bodyless 304; nonmatch returns 200\n'

expect_status 'Origin missing fixture' 404 "$MISSING_PATH" --header 'If-None-Match: *'
expect_json 'Origin missing fixture'
expect_policies 'Origin missing fixture'
expect_tags 'Origin missing fixture'
[[ -z "$(header ETag)" ]] || fail 'Origin missing fixture: unexpected ETag.'
node -e 'try { if (JSON.parse(require("node:fs").readFileSync(process.argv[1], "utf8")).error !== "404 Not Found") process.exit(1); } catch { process.exit(1); }' "$body" ||
  fail 'Origin missing fixture: expected da-sc JSON error.'
printf 'PASS: origin 404 — expected JSON error, cache policies, purge tags, no validator\n'

expect_status 'Unsupported method' 405 "$FIXTURE_PATH" --request POST
has_directive "$(header Cache-Control)" 'no-store' || fail 'Unsupported method: expected no-store.'
[[ -z "$(header CDN-Cache-Control)" ]] || fail 'Unsupported method: unexpected CDN cache policy.'
expect_status 'CORS preflight' 204 "$FIXTURE_PATH" --request OPTIONS \
  --header 'Origin: https://example.com' --header 'Access-Control-Request-Method: GET' \
  --header 'Access-Control-Request-Headers: If-None-Match'
[[ "$(header Access-Control-Allow-Origin)" == '*' ]] &&
  has_directive "$(header Access-Control-Allow-Headers)" 'if-none-match' || fail 'CORS preflight: If-None-Match must be allowed.'
printf 'PASS: origin method guard and CORS preflight\n'

if [[ -n ${REDIRECT_PATH:-} ]]; then
  expect_status 'Redirect fixture' 301 "$REDIRECT_PATH"
  [[ "$(header Location)" == "$REDIRECT_LOCATION" && ! -s "$body" ]] ||
    fail 'Redirect fixture: expected the configured Location and an empty body.'
  printf 'PASS: origin 301 — mapped Location and no body\n'
else
  printf 'SKIP: origin 301 — set REDIRECT_PATH and REDIRECT_LOCATION to check a real redirect fixture\n'
fi
