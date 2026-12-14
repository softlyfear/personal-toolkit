# shellcheck shell=bash
# Both desktops use the same expect dialog runner.
set -euo pipefail

readonly SUITE_PREFIX=xrdp
readonly TARGET_FILES=(server-scripts/add_xfce_xrdp.sh server-scripts/add_gnome_xrdp.sh)
: "${TARGET_MEMORY:=3g}"
# shellcheck source=../docker.sh
source "${BASH_SOURCE[0]%/*}/../docker.sh"

run_heavy_scenario() {
  # shellcheck disable=SC2034 # passed by name to the shared runner
  local -a no_args=()
  # The desktop install can take over 20 minutes between prompts.
  run_script_scenario "${@:1:5}" no_args "$6" 1 2700
}
