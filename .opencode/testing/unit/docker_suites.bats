#!/usr/bin/env bats

load helper

# Fail every build without contacting a daemon. The driver must retain one
# failure per scenario, even when the setup function returns early.
failed_build_matrix() {
  local suite="$1" expected="$2"
  local TESTING_DIR="${REPO_ROOT}/.opencode/testing/${suite}"
  local RESULTS_DIR="${BATS_TEST_TMPDIR}" RUN_ID=test
  local SCENARIO_FILTER=""
  docker() { return 1; }
  source_script ".opencode/testing/${suite}/lib.sh"
  source_script ".opencode/testing/${suite}/scenarios.sh"
  build_target_image() { return 1; }
  run_all_scenarios
  assert_equal "${#RESULTS_ROWS[@]}" "${expected}"
  run print_summary
  assert_failure 1
  refute_output --partial '| PASS |'
}

@test "svcctl: a failed setup cannot disappear in a subshell" {
  failed_build_matrix svcctl 11
}

@test "sysupdate: a failed setup cannot disappear in a subshell" {
  failed_build_matrix sysupdate 9
}

@test "devsetup: every build failure reaches the report" {
  failed_build_matrix devsetup 16
}

@test "xrdp: every build failure reaches the report" {
  failed_build_matrix xrdp 11
}

@test "installer setup stops at the first error and cleanup only targets this run" {
  local RUN_ID=unique RESULTS_DIR="${BATS_TEST_TMPDIR}" tag cname
  source_script .opencode/testing/sysupdate/lib.sh
  build_target_image() { return 0; }
  start_target_container() { return 0; }
  wait_for_boot() { return 0; }
  setup_error() { return 1; }
  unexpected() { touch "${RESULTS_DIR}/ran"; }
  docker() { printf '%s\n' "$*" >> "${RESULTS_DIR}/docker"; }
  start_scenario_container TEST tag cname setup_error unexpected && return 1
  [[ ! -e "${RESULTS_DIR}/ran" ]]
  assert_equal "${RESULTS_ROWS[0]}" "TEST|FAIL|presetup failed, see ${RESULTS_DIR}/TEST.log"
  assert_equal "$(< "${RESULTS_DIR}/docker")" $'container rm -f sysupdate-test-unique-test\nimage rm -f sysupdate-test:unique-test'
  assert_equal "${#CREATED_CONTAINERS[@]}" 0
  assert_equal "${#CREATED_IMAGES[@]}" 0
}

@test "each run builds one LTS base and cleans up individual scenario tags" {
  local RUN_ID=unique RESULTS_DIR="${BATS_TEST_TMPDIR}" TESTING_DIR=fixture JREI_TAG=fixture-lts
  source_script .opencode/testing/sysupdate/lib.sh
  docker() { printf '%s\n' "$*" >> "${RESULTS_DIR}/docker"; }
  build_target_image first
  cleanup_scenario target first
  build_target_image second
  assert_equal "$(grep -c '^build ' "${RESULTS_DIR}/docker")" 1
  grep -q 'JREI_TAG=fixture-lts' "${RESULTS_DIR}/docker"
  grep -qx 'tag sysupdate-test:unique-base second' "${RESULTS_DIR}/docker"
  grep -qx 'image rm -f first' "${RESULTS_DIR}/docker"
  [[ -n "${CREATED_IMAGES[sysupdate-test:unique-base]}" ]]
}
