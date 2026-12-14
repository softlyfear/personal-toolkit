#!/usr/bin/env bash
# Run inside the sysupdate driver via run-suite.sh.
set -euo pipefail
IFS=$'\n\t'

readonly TESTING_DIR="/work/repo/.opencode/testing/sysupdate"
# shellcheck source=./lib.sh
source "${TESTING_DIR}/lib.sh"
# shellcheck source=./scenarios.sh
source "${TESTING_DIR}/scenarios.sh"
# shellcheck source=../driver.sh
source "${TESTING_DIR}/../driver.sh"
