# shellcheck shell=bash
set -euo pipefail

readonly SUITE_PREFIX=svcctl
readonly TARGET_FILES=(server-scripts/install_svcctl.sh server-scripts/service-manager.sh)
# shellcheck source=../docker.sh
source "${BASH_SOURCE[0]%/*}/../docker.sh"
# shellcheck source=../installer.sh
source "${BASH_SOURCE[0]%/*}/../installer.sh"

run_install_svcctl() { run_installer "$@"; }

run_svcctl() {
  local name="$1" log_file="$2"
  shift 2
  docker exec "${name}" bash "/opt/repo/${TARGET_FILES[1]}" "$@" >> "${log_file}" 2>&1
}

run_simple_scenario() {
  local scen_id="$1" expected_exit="$2" verify_fn="$3" presetup_fn="$4"
  shift 4
  local log_file="${RESULTS_DIR}/${scen_id}.log" tag cname rc=0
  # shellcheck disable=SC2310 # setup failures are recorded by the helper
  start_scenario_container "${scen_id}" tag cname "${presetup_fn}" || return 1
  # shellcheck disable=SC2310 # compare the script's exact exit code
  run_svcctl "${cname}" "${log_file}" "$@" || rc=$?
  # shellcheck disable=SC2094 # verifier appends checks to the transcript
  if [[ "${rc}" != "${expected_exit}" ]]; then
    record_result "${scen_id}" FAIL "exit=${rc}, expected ${expected_exit}"
  elif [[ "${verify_fn}" != "-" ]] && ! "${verify_fn}" "${cname}" "${log_file}" >> "${log_file}" 2>&1; then
    record_result "${scen_id}" FAIL "verify failed"
  else
    record_result "${scen_id}" PASS
  fi
  cleanup_scenario "${cname}" "${tag}"
}
