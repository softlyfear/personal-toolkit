# shellcheck shell=bash
# install-dev-tools.sh uses expect only for --interactive.
set -euo pipefail

readonly SUITE_PREFIX=devsetup
readonly TARGET_FILES=(dev-tools/install-dev-tools.sh)
# shellcheck source=../docker.sh
source "${BASH_SOURCE[0]%/*}/../docker.sh"

run_scenario() {
  # shellcheck disable=SC2034 # passed by name to the shared runner
  local -a no_prompts=()
  run_script_scenario "$1" "/opt/repo/${TARGET_FILES[0]}" "$2" "$3" "$4" "$5" "${6:-no_prompts}" "${7:-1}" 900
}
