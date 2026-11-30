#!/bin/bash

script_dir=.
if [[ ${BASH_SOURCE[0]} == */* ]]; then script_dir=${BASH_SOURCE[0]%/*}; fi
source "$script_dir/config.sh" || exit 1

curl -si -u tester "$FRONT_URL$FIXTURE_PATH" # 200, X-Test-Cache: MISS
curl -si -u tester "$FRONT_URL$FIXTURE_PATH" # 200, X-Test-Cache: HIT
curl -si           "$FRONT_URL$FIXTURE_PATH" # 401, no JSON

curl -si -u tester "$FRONT_URL$MISSING_PATH" # 404, X-Test-Cache: MISS
curl -si -u tester "$FRONT_URL$MISSING_PATH" # 404, X-Test-Cache: HIT
curl -si           "$FRONT_URL$MISSING_PATH" # 401, no JSON
