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

run_headers=()
if [[ ${RESET_CACHE:-0} == 1 ]]; then
  run_id=$(node -e 'console.log(require("node:crypto").randomBytes(16).toString("hex"))')
  run_headers=(--header "X-CDN-Test-Run: $run_id")
fi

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

cache_location() {
  local ray=$1
  if [[ "$ray" =~ -([A-Z]{3})$ ]]; then printf '%s' "${BASH_REMATCH[1]}"; fi
}

send() {
  local access=$1 url=$2
  shift 2
  : > "$body"
  test_curl "$access" --dump-header "$response_headers" --output "$body" --write-out '%{http_code}' ${run_headers[@]+"${run_headers[@]}"} "$@" -- "$url"
}

check_client_headers() {
  local label=$1 name
  [[ "$(header Cache-Control)" == no-store ]] || fail "$label: response must be no-store for the client."
  for name in CDN-Cache-Control Cloudflare-CDN-Cache-Control Cache-Tag X-Cache-Tag; do
    [[ -z "$(header "$name")" ]] || fail "$label: $name must not reach the client."
  done
}

check_fixture() {
  local label=$1 path=$2 expected_status=$3 status cache attempt first_ray first_location next_ray next_location next_cache
  local url="$origin$path"

  if [[ ${RESET_CACHE:-0} == 1 ]]; then
    status=$(send authenticated "$url" --header 'X-CDN-Test-Reset: 1') || fail "$label: reset request failed."
  else
    status=$(send authenticated "$url") || fail "$label: first authenticated request failed."
  fi
  [[ "$status" == "$expected_status" ]] || fail "$label: expected HTTP $expected_status, got $status."
  cache=$(header X-Test-Cache)
  first_ray=$(header CF-Ray)
  first_location=$(cache_location "$first_ray")
  if [[ ${RESET_CACHE:-0} == 1 && ( "$cache" != MISS || "$(header X-Test-Cache-Reset)" != 1 ||
     "$(header X-Test-Cache-Run)" != "$run_id" ) ]]; then
    fail "$label: expected a confirmed reset and MISS for this run, got ${cache:-no cache header} (CF-Ray=${first_ray:-unknown}). Check the deployed front Worker and upstream cache policy."
  fi
  if [[ "$cache" == HIT && ${ALLOW_WARM_CACHE:-0} != 1 ]]; then
    fail "$label: first request hit a warm cache (CF-Ray=${first_ray:-unknown}). Use RESET_CACHE=1 or set ALLOW_WARM_CACHE=1 to check reuse only."
  fi
  [[ "$cache" == MISS || "$cache" == HIT ]] || fail "$label: expected MISS or HIT, got ${cache:-no X-Test-Cache header}."
  check_client_headers "$label first request"
  local content_type
  content_type=$(header Content-Type)
  [[ "$content_type" == application/json || "$content_type" == application/json\;* ]] || fail "$label: response is not JSON."
  node -e 'try { const data = JSON.parse(require("node:fs").readFileSync(process.argv[1], "utf8")); if (!data || typeof data !== "object" || (process.argv[2] === "404" && typeof data.error !== "string")) process.exit(1); } catch { process.exit(1); }' \
    "$body" "$expected_status" || fail "$label: unexpected JSON body."
  cp "$body" "$tmp_dir/first-body"

  for attempt in 1 2 3 4; do
    status=$(send authenticated "$url") || fail "$label: cache verification request failed."
    next_cache=$(header X-Test-Cache)
    next_ray=$(header CF-Ray)
    next_location=$(cache_location "$next_ray")
    [[ "$status" == "$expected_status" && ( "$next_cache" == MISS || "$next_cache" == HIT ) ]] ||
      fail "$label: expected HTTP $expected_status and HIT, got HTTP $status and ${next_cache:-no cache header} (CF-Ray=${next_ray:-unknown})."
    check_client_headers "$label cache verification"
    cmp -s "$tmp_dir/first-body" "$body" || fail "$label: response body changed between requests."
    if [[ ${RESET_CACHE:-0} == 1 ]]; then
      [[ "$(header X-Test-Cache-Run)" == "$run_id" ]] || fail "$label: the front Worker did not confirm the cache run ID."
      if [[ "$next_cache" == HIT ]]; then break; fi
    fi
    if [[ -n "$first_location" && -n "$next_location" && "$first_location" != "$next_location" ]]; then
      printf 'NOTE: %s routed from %s to %s (%s); retrying cache verification.\n' "$label" "$first_location" "$next_location" "$next_cache" >&2
      if [[ "$next_cache" == MISS ]]; then
        cache=$next_cache
        first_location=$next_location
        first_ray=$next_ray
      fi
      continue
    fi
    [[ "$next_cache" == HIT ]] ||
      fail "$label: $cache → MISS with no observed location change (CF-Ray=${first_ray:-unknown} → ${next_ray:-unknown}); the cache did not return the stored response."
    break
  done
  [[ "$next_cache" == HIT && ( ${RESET_CACHE:-0} == 1 || -z "$first_location" || -z "$next_location" || "$first_location" == "$next_location" ) ]] ||
    fail "$label: could not verify a cache hit at the warmed location after $attempt requests."

  status=$(send anonymous "$url") || fail "$label: anonymous request failed."
  [[ "$status" == 401 ]] || fail "$label: expected HTTP 401 without credentials, got $status."
  [[ "$(header WWW-Authenticate)" == 'Basic realm="da-sc cache test"' &&
     "$(header Cache-Control)" == no-store && -z "$(header X-Test-Cache)" &&
     "$(cat "$body")" == 'Sign-in required' ]] || fail "$label: expected the front Worker's login response, not cached content."

  printf 'PASS: %s — HTTP %s %s → HIT; anonymous 401\n' "$label" "$expected_status" "$cache"
}

check_fixture 'Published fixture' "$FIXTURE_PATH" 200
check_fixture 'Missing fixture' "$MISSING_PATH" 404
