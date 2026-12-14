# shellcheck shell=bash
# Shared entry point, sourced by the suite's run.sh after lib.sh and scenarios.sh.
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

# shellcheck disable=SC2034 # consumed by start_target_container in docker.sh
readonly REPO_MOUNT_SRC="${HOST_REPO_PATH}"
# Deliberately inside the container: scenario logs are working files, not artefacts,
# and are discarded with the container instead of accumulating in the repo.
umask 077
RESULTS_DIR="$(mktemp -d /tmp/toolkit-test.XXXXXXXXXX)"
RUN_ID="${RESULTS_DIR##*.}"
RUN_ID="${RUN_ID,,}"
readonly RESULTS_DIR RUN_ID

# The systemd image's "latest" can be an interim release. Match the official
# ubuntu:latest driver instead of hard-coding a release in every suite.
# shellcheck source=/dev/null
source /etc/os-release
[[ "${ID:-}" == ubuntu && "${VERSION:-}" == *LTS* && "${VERSION_ID:-}" =~ ^[0-9]+\.[0-9]+$ ]] || {
  err_ "Expected an Ubuntu LTS driver"
  exit 1
}
# shellcheck disable=SC2034 # consumed by build_target_image in docker.sh
readonly JREI_TAG="${VERSION_ID}"

trap full_teardown EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Scenario logs live only in this container, so anything a failure needs must be on
# stderr before it exits.
dump_failed_logs() {
  local row id status _note log
  # shellcheck disable=SC2154 # docker.sh owns the result registry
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
  # shellcheck disable=SC2154 # each suite sets its own resource prefix
  info "${SUITE_PREFIX}: starting run"
  sep

  if ! docker info > /dev/null 2>&1; then
    err_ "No access to the Docker daemon (check /var/run/docker.sock mount)"
    exit 1
  fi

  CREATED_VOLUME="${SUITE_PREFIX}-test-aptcache-${RUN_ID}"
  docker volume create "${CREATED_VOLUME}" > /dev/null

  if declare -F generate_fixture_keys > /dev/null; then
    generate_fixture_keys
  fi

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
