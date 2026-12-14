# shellcheck shell=bash
set -euo pipefail

readonly SUITE_PREFIX=sysupdate
readonly TARGET_FILES=(server-scripts/install_sysupdate.sh server-scripts/update_system_all.sh)
# shellcheck source=../docker.sh
source "${BASH_SOURCE[0]%/*}/../docker.sh"
# shellcheck source=../installer.sh
source "${BASH_SOURCE[0]%/*}/../installer.sh"

run_install_sysupdate() { run_installer "$@"; }

run_update_system_all() {
  local name="$1" log_file="$2"
  shift 2
  docker exec "$@" "${name}" bash "/opt/repo/${TARGET_FILES[1]}" >> "${log_file}" 2>&1
}
