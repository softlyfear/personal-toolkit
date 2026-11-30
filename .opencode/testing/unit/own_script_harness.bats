#!/usr/bin/env bats

load helper.bash

setup() {
  source_script .opencode/testing/own-script/lib.sh
  RESULTS_DIR="${BATS_TEST_TMPDIR}"
  RUN_ID="test"
  SCENARIO_FILTER=""
  args=()
  prompts=()
  build_target_image() { return 0; }
  start_target_container() { return 0; }
  wait_for_boot() { return 0; }
  remove_resource() { return 0; }
  run_interactive() { printf 'dialog\n' >> "${RESULTS_DIR}/calls"; }
}

@test "filter mismatches leave the result and resource registries empty" {
  SCENARIO_FILTER='*'

  run_heavy_scenario TEST ubuntu:latest 0 - - args prompts

  assert_equal "${#RESULTS_ROWS[@]}" 0
  assert_equal "${#CREATED_CONTAINERS[@]}" 0
  assert_equal "${#CREATED_IMAGES[@]}" 0
  [[ ! -e "${RESULTS_DIR}/calls" ]]
}

@test "target start failure is reported without running the dialog" {
  start_target_container() { return 1; }

  run_heavy_scenario TEST ubuntu:latest 0 - - args prompts

  assert_equal "${RESULTS_ROWS[0]}" 'TEST|FAIL|docker run failed'
  [[ ! -e "${RESULTS_DIR}/calls" ]]
  assert_equal "${#CREATED_CONTAINERS[@]}" 0
  assert_equal "${#CREATED_IMAGES[@]}" 0
}

@test "presetup failure cannot become an expected script rejection" {
  presetup() { return 1; }

  run_heavy_scenario TEST ubuntu:latest 1 - presetup args prompts

  assert_equal "${RESULTS_ROWS[0]}" "TEST|FAIL|presetup failed, see ${RESULTS_DIR}/TEST.log"
  [[ ! -e "${RESULTS_DIR}/calls" ]]
}

@test "a failed first verification stops the idempotency rerun" {
  verify() { return 1; }

  run_heavy_scenario TEST ubuntu:latest 0 verify - args prompts 2

  assert_equal "${RESULTS_ROWS[0]}" "TEST|FAIL|verify failed, see ${RESULTS_DIR}/TEST_run1.log"
  assert_equal "$(< "${RESULTS_DIR}/calls")" dialog
}

@test "failed resource removal stays registered for EXIT cleanup" {
  remove_resource() { [[ "$1" != container ]]; }

  run_heavy_scenario TEST ubuntu:latest 0 - - args prompts

  assert_equal "${!CREATED_CONTAINERS[*]}" cfgsrv-test-test-test
  assert_equal "${#CREATED_IMAGES[@]}" 0
}
