# Shared by the smoke test and the standalone cache reset after loading config.sh.
fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

check_front_origin() {
  [[ ${FRONT_URL:-} =~ ^https://[^/?#@[:space:]]+/?$ ]] || fail 'Set FRONT_URL to the front Worker HTTPS origin.'
  origin=${FRONT_URL%/}
}

read_test_auth() {
  local password=${PASSWORD:-}
  unset PASSWORD
  if [[ -z "$password" ]]; then
    [[ -t 0 ]] || fail 'Set PASSWORD when running without an interactive terminal.'
    if ! IFS= read -rs -p 'Test password: ' password; then
      printf '\n' >&2
      fail 'Could not read the test password.'
    fi
    printf '\n' >&2
    [[ -n "$password" ]] || fail 'The test password must not be empty.'
  fi
  auth=$(printf 'tester:%s' "$password" | base64 | tr -d '\r\n')
}

test_curl() {
  local access=$1
  shift
  local opts=(-q --silent --show-error --connect-timeout 10 --max-time 30)
  if [[ "$access" == authenticated ]]; then
    # Keep credentials out of curl's arguments and diagnostics.
    printf 'header = "Authorization: Basic %s"\n' "$auth" |
      curl "${opts[@]}" --config - "$@"
  else
    curl "${opts[@]}" "$@"
  fi
}

purge_test_cache() {
  test_curl authenticated --request POST --header 'X-CDN-Test-Purge: 1' "$@" -- "$origin/__cdn-test/purge"
}
