# shellcheck shell=bash
# configuring_server.sh fixtures and scenario entry point.
set -euo pipefail

readonly SUITE_PREFIX=cfgsrv
readonly TARGET_FILES=(server-scripts/configuring_server.sh)
# shellcheck source=../docker.sh
source "${BASH_SOURCE[0]%/*}/../docker.sh"

sshd_effective() { docker exec "$1" sshd -T 2> /dev/null | tr '[:upper:]' '[:lower:]'; }

generate_fixture_keys() {
  local fixture_dir
  fixture_dir="$(mktemp -d "${RESULTS_DIR}/keys.XXXXXXXXXX")"
  ssh-keygen -t ed25519 -N '' -C 'test-harness' -f "${fixture_dir}/id_ed25519" > /dev/null
  ssh-keygen -t rsa -b 2048 -N '' -C 'test-harness-rsa' -f "${fixture_dir}/id_rsa" > /dev/null
  # shellcheck disable=SC2034 # consumed by scenarios.sh
  FIXTURE_ED25519_PUB="$(< "${fixture_dir}/id_ed25519.pub")"
  # shellcheck disable=SC2034 # consumed by scenarios.sh
  FIXTURE_RSA_PUB="$(< "${fixture_dir}/id_rsa.pub")"
}

run_heavy_scenario() {
  [[ "$2" == ubuntu:latest ]] || return 1
  run_script_scenario "$1" "/opt/repo/${TARGET_FILES[0]}" "${@:3}"
}
