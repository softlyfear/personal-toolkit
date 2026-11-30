#!/usr/bin/env bash
# .opencode/testing/own-script/run.sh — entry point for the configuring_server.sh test harness.
# Must run INSIDE the driver container (images/driver.Dockerfile) with /var/run/docker.sock
# mounted. Launched by .opencode/skills/docker-suite/scripts/run-suite.sh.
#
# HOST_REPO_PATH is required: the repo path AS SEEN BY THE DOCKER DAEMON (normally the same
# as "$(pwd)" on the host) — NOT a path inside the driver container. Bind mounts for scenario
# containers are resolved by the daemon relative to the host, not the calling process
# (the docker-outside-of-docker trap).
set -euo pipefail
IFS=$'\n\t'

: "${HOST_REPO_PATH:?HOST_REPO_PATH is not set — run via .opencode/skills/docker-suite/scripts/run-suite.sh}"

readonly TESTING_DIR="/work/repo/.opencode/testing/own-script" # path inside the driver container
readonly REPO_MOUNT_SRC="${HOST_REPO_PATH}"                    # path as seen by the daemon
# Deliberately inside the container: scenario logs are working files, not artefacts,
# and are discarded with the container instead of accumulating in the repo.
umask 077
RESULTS_DIR="$(mktemp -d /tmp/cfgsrv-test.XXXXXXXXXX)"
RUN_ID="${RESULTS_DIR##*.}"
RUN_ID="${RUN_ID,,}"
readonly RESULTS_DIR RUN_ID

# shellcheck source=./lib.sh
source "${TESTING_DIR}/lib.sh"
# shellcheck source=./scenarios.sh
source "${TESTING_DIR}/scenarios.sh"

trap full_teardown EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Scenario logs live only in this container, so anything a failure needs must be on
# stderr before it exits.
dump_failed_logs() {
  local row id status _note log
  for row in "${RESULTS_ROWS[@]}"; do
    IFS='|' read -r id status _note <<< "${row}"
    if [[ "${status}" == "PASS" ]]; then
      continue
    fi
    sep
    for log in "${RESULTS_DIR}/${id}"*.log; do
      [[ -f "${log}" ]] || continue
      err_ "${log##*/} — errors and last 25 lines (passwords redacted):"
      sed -E 's/\x1b\[[0-9;]*m//g; s/(Password:).*/\1 [redacted]/' "${log}" \
        | awk '/\[ERROR\]/ { print NR ": " $0 } { tail[NR % 25] = $0 } END { for (i = (NR > 25 ? NR - 24 : 1); i <= NR; i++) print tail[i % 25] }' >&2
    done
  done
}

main() {
  sep
  info "own-script: starting run"
  sep

  if ! docker info > /dev/null 2>&1; then
    err_ "No access to the Docker daemon (check /var/run/docker.sock mount)"
    exit 1
  fi

  CREATED_VOLUME="cfgsrv-test-aptcache-${RUN_ID}"
  docker volume create "${CREATED_VOLUME}" > /dev/null

  info "Generating disposable test SSH keys (mktemp, never committed)..."
  generate_fixture_keys

  run_all_scenarios

  if ((${#RESULTS_ROWS[@]} == 0)); then
    err_ "No scenarios matched filter '${SCENARIO_FILTER:-}'"
    exit 1
  fi
  local overall_rc=0
  # shellcheck disable=SC2310 # summary returns nonzero when any scenario failed
  print_summary >&2 || overall_rc=$?

  sep
  if [[ "${overall_rc}" -eq 0 ]]; then
    ok "All scenarios passed"
  else
    dump_failed_logs
    err_ "Some scenarios failed (logs above)"
  fi
  sep

  exit "${overall_rc}"
}

main "$@"
