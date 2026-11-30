#!/usr/bin/env bash
set +x
set -euo pipefail

script_dir=.
if [[ ${BASH_SOURCE[0]} == */* ]]; then script_dir=${BASH_SOURCE[0]%/*}; fi
source "$script_dir/config.sh"
source "$script_dir/test-http.sh"

check_front_origin
read_test_auth
purge_test_cache --fail-with-body || fail 'Could not purge the local fixture cache.'
printf '\n'
