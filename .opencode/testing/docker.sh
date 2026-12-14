# shellcheck shell=bash
# Shared Docker driver helpers. Sourced by each suite's lib.sh.
set -euo pipefail

info() { echo -e "\033[35m[INFO]  $1\033[0m" >&2; }
ok() { echo -e "\033[32m[OK]    $1\033[0m" >&2; }
warn() { echo -e "\033[33m[WARN]  $1\033[0m" >&2; }
err_() { echo -e "\033[31m[ERROR] $1\033[0m" >&2; }
sep() { echo -e "\033[35m-----------------------------------------------------------------\033[0m" >&2; }

readonly TARGET_MEMORY="${TARGET_MEMORY:-2g}"
readonly TARGET_CPUS="${TARGET_CPUS:-2}"

# --- Created-resource registry: retry scenario cleanup on exit ---

declare -Ag CREATED_CONTAINERS=()
declare -Ag CREATED_IMAGES=()
CREATED_VOLUME=""

remove_resource() {
  local kind="$1" name="$2" remaining
  docker "${kind}" rm -f "${name}" > /dev/null 2>&1 && return 0
  # A failed create can leave nothing to remove. Distinguish that from a
  # cleanup failure or an unreachable daemon, and never prune shared state.
  case "${kind}" in
    container) remaining="$(docker container ls -a --format '{{.Names}}')" || return 1 ;;
    image) remaining="$(docker image ls -a --format '{{.Repository}}:{{.Tag}}')" || return 1 ;;
    volume) remaining="$(docker volume ls --format '{{.Name}}')" || return 1 ;;
    *) return 1 ;;
  esac
  ! grep -Fxq -- "${name}" <<< "${remaining}"
}

full_teardown() {
  local rc=$? c i
  for c in "${!CREATED_CONTAINERS[@]}"; do
    # shellcheck disable=SC2310 # cleanup failure is handled explicitly
    if ! remove_resource container "${c}"; then
      err_ "Could not remove container ${c}"
      rc=1
    fi
  done
  for i in "${!CREATED_IMAGES[@]}"; do
    # shellcheck disable=SC2310 # cleanup failure is handled explicitly
    if ! remove_resource image "${i}"; then
      err_ "Could not remove image ${i}"
      rc=1
    fi
  done
  if [[ -n "${CREATED_VOLUME}" ]]; then
    # shellcheck disable=SC2310 # cleanup failure is handled explicitly
    if ! remove_resource volume "${CREATED_VOLUME}"; then
      err_ "Could not remove volume ${CREATED_VOLUME}"
      rc=1
    fi
  fi
  # shellcheck disable=SC2154 # set as readonly by run.sh before this file is sourced
  if ! rm -rf -- "${RESULTS_DIR}"; then
    err_ "Could not remove temporary results directory"
    rc=1
  fi
  exit "${rc}"
}

# --- Build and start the target container ---

# Keep one immutable base tag until EXIT. Removing the last scenario tag
# otherwise evicts the legacy builder's apt layer and repeats the upgrade.
build_target_image() {
  # shellcheck disable=SC2154 # suite and driver supply these names
  local tag="$1" base="${SUITE_PREFIX}-test:${RUN_ID}-base" attempt
  if [[ -z "${CREATED_IMAGES[${base}]:-}" ]]; then
    CREATED_IMAGES["${base}"]=building
    for attempt in 1 2; do
      # shellcheck disable=SC2154 # driver selects the LTS tag and suite directory
      if docker build --quiet --build-arg "JREI_TAG=${JREI_TAG}" -t "${base}" \
        -f "${TESTING_DIR}/images/target.Dockerfile" "${TESTING_DIR}/images" > /dev/null; then
        CREATED_IMAGES["${base}"]=ready
        break
      fi
      ((attempt == 2)) || warn "Target build failed, retrying once..."
    done
  fi
  [[ "${CREATED_IMAGES[${base}]}" == ready ]] || return 1
  docker tag "${base}" "${tag}"
}

# start_target_container <tag> <name>
start_target_container() {
  local tag="$1" name="$2" file
  local -a mounts=()
  # shellcheck disable=SC2154 # the suite declares the script paths; run.sh sets the host root
  for file in "${TARGET_FILES[@]}"; do
    mounts+=(-v "${REPO_MOUNT_SRC}/${file}:/opt/repo/${file}:ro")
  done
  # --cgroupns=host: without it, journald fails to acquire its cgroup root path on
  # cgroup v2 hosts ("Protocol driver not attached"), breaking configure_journald_limits.
  docker run -d --name "${name}" \
    --privileged --cgroupns=host \
    --memory "${TARGET_MEMORY}" --cpus "${TARGET_CPUS}" \
    --tmpfs /run --tmpfs /run/lock \
    -v /sys/fs/cgroup:/sys/fs/cgroup:rw \
    "${mounts[@]}" \
    -v "${CREATED_VOLUME}:/var/cache/apt/archives" \
    "${tag}" > /dev/null || return 1
  # Ubuntu's Docker hook empties even a mounted archive cache after apt update.
  docker exec "${name}" rm -f /etc/apt/apt.conf.d/docker-clean
}

# wait_for_boot <name> [timeout_sec]
wait_for_boot() {
  local name="$1" timeout="${2:-60}" waited=0 state="" running
  while ((waited < timeout)); do
    # systemctl is-system-running exits non-zero for "degraded" (a normal state for
    # systemd-in-docker) — check its stdout text directly, not its exit code.
    state="$(docker exec "${name}" systemctl is-system-running 2> /dev/null || true)"
    [[ "${state}" =~ ^(running|degraded)$ ]] && return 0
    running="$(docker container inspect --format '{{.State.Running}}' "${name}")" || return 1
    if [[ "${running}" != "true" ]]; then
      err_ "Container '${name}' exited before systemd was ready"
      docker logs --tail 20 "${name}" >&2 || true
      return 1
    fi
    sleep 1
    ((waited++)) || true
  done
  err_ "systemd in '${name}' did not come up within ${timeout}s (last state: ${state:-unknown})"
  docker exec "${name}" systemctl list-jobs 2>&1 | head -20 >&2 || true
  return 1
}

# Return names by reference: command substitution would lose both failed
# results and the EXIT cleanup registry in a subshell.
start_scenario_container() {
  local id="$1" setup_fn reason=""
  local -n image="$2" container="$3"
  shift 3
  # shellcheck disable=SC2154 # set by lib.sh and run.sh
  image="${SUITE_PREFIX}-test:${RUN_ID}-${id,,}"
  container="${SUITE_PREFIX}-test-${RUN_ID}-${id,,}"
  CREATED_IMAGES["${image}"]=1
  info "[${id}] Building image..."
  # shellcheck disable=SC2310 # setup failures are reported before the script can run
  if ! build_target_image "${image}"; then
    record_result "${id}" FAIL "docker build failed"
    return 1
  fi
  CREATED_CONTAINERS["${container}"]=1
  info "[${id}] Starting container..."
  # shellcheck disable=SC2310 # setup failures are reported before the script can run
  if ! start_target_container "${image}" "${container}"; then
    reason="docker run failed"
  elif ! wait_for_boot "${container}" 60; then
    reason="systemd did not come up"
  else
    for setup_fn in "$@"; do
      [[ "${setup_fn}" == "-" ]] && continue
      if ! "${setup_fn}" "${container}" >> "${RESULTS_DIR}/${id}.log" 2>&1; then
        reason="presetup failed, see ${RESULTS_DIR}/${id}.log"
        break
      fi
    done
  fi
  if [[ -n "${reason}" ]]; then
    record_result "${id}" FAIL "${reason}"
    cleanup_scenario "${container}" "${image}"
    return 1
  fi
}

# --- Interactive run via expect ---

# run_interactive <container_name> <script_args...> -- <prompts_file> <log_file> [timeout]
run_interactive() {
  local name="$1"
  shift
  local -a script_args=()
  while [[ "$1" != "--" ]]; do
    script_args+=("$1")
    shift
  done
  shift
  local prompts_file="$1" log_file="$2" per_timeout="${3:-600}"

  local cmd
  local -a command=(docker exec -it)
  # The test container has no incoming SSH session to infer a port from.
  [[ "${SUITE_PREFIX}" == xrdp ]] && command+=(-e SSH_PORT=22)
  printf -v cmd '%q ' "${command[@]}" "${name}" bash
  local a
  for a in "${script_args[@]}"; do
    printf -v cmd '%s %q' "${cmd}" "${a}"
  done

  expect "${TESTING_DIR}/../own-script/drive.exp" "${cmd}" "${prompts_file}" "${log_file}" "${per_timeout}"
}

# --- Assertions: run via docker exec against an already-started container ---

assert_match() {
  local desc="$1" haystack="$2" pattern="$3"
  if grep -qE "${pattern}" <<< "${haystack}"; then
    ok "  OK ${desc}"
    return 0
  else
    err_ "  FAIL ${desc} (pattern not found: ${pattern})"
    return 1
  fi
}

# assert_shell <description> <shell command string> — for pipes/substitutions
# that don't fit "$@" as a single command. cmd is built by the harness itself
# (internal container names), never from user input.
assert_shell() {
  local desc="$1" cmd="$2"
  if bash -c "${cmd}" > /dev/null 2>&1; then
    ok "  OK ${desc}"
    return 0
  else
    err_ "  FAIL ${desc} (command: ${cmd})"
    return 1
  fi
}

# --- Scenario results ---

declare -ag RESULTS_ROWS=()

record_result() {
  local id="$1" status="$2" note="${3:-}"
  RESULTS_ROWS+=("${id}|${status}|${note}")
  if [[ "${status}" == "PASS" ]]; then ok "[${id}] PASS"; else err_ "[${id}] FAIL: ${note}"; fi
}

print_summary() {
  local row id status note overall_rc=0
  ((${#RESULTS_ROWS[@]} > 0)) || {
    err_ "No scenarios ran"
    return 1
  }
  echo ""
  echo "| Scenario | Result | Note |"
  echo "|---|---|---|"
  for row in "${RESULTS_ROWS[@]}"; do
    IFS='|' read -r id status note <<< "${row}"
    echo "| ${id} | ${status} | ${note:-—} |"
    [[ "${status}" == "PASS" ]] || overall_rc=1
  done
  return "${overall_rc}"
}

# --- Generic scenario runner: target container + expect dialog + verify ---

# cleanup_scenario <container_name> <image_tag>
cleanup_scenario() {
  local cname="$1" tag="$2"
  # shellcheck disable=SC2310 # the EXIT trap retries failed removals
  if remove_resource container "${cname}"; then
    unset 'CREATED_CONTAINERS[$cname]'
  fi
  # shellcheck disable=SC2310 # the EXIT trap retries failed removals
  if remove_resource image "${tag}"; then
    unset 'CREATED_IMAGES[$tag]'
  fi
}

# run_script_scenario <id> <script> <expected_exit> <verify_fn|-> <presetup_fn|-> \
#                     <args_array_name> <prompts_array_name> [runs] [timeout]
# SCENARIO_FILTER=<substring> runs only the matching scenarios. A full matrix is ~25 min,
# which is too slow a loop when iterating on one scenario; unset it for the real run.
scenario_selected() {
  [[ -z "${SCENARIO_FILTER:-}" || "$1" == *"${SCENARIO_FILTER}"* ]]
}

run_script_scenario() {
  local scen_id="$1" script="$2" expected_exit="$3" verify_fn="$4" presetup_fn="$5"
  local -n args_ref="$6"
  local -n prompts_ref="$7"

  # shellcheck disable=SC2310 # predicate; its return code is handled by this conditional
  scenario_selected "${scen_id}" || return 0

  local tag cname
  local runs="${8:-1}" prompts_file="${RESULTS_DIR}/${scen_id}.prompts"
  if ! printf '%s\n' "${prompts_ref[@]}" > "${prompts_file}"; then
    record_result "${scen_id}" FAIL "could not write prompt fixture"
    return
  fi

  # shellcheck disable=SC2310 # helper records and cleans up setup failures
  start_scenario_container "${scen_id}" tag cname "${presetup_fn}" || return 0
  local status="PASS" note=""
  local log_file="${RESULTS_DIR}/${scen_id}.log" run rc
  for ((run = 1; run <= runs; run++)); do
    if ((runs > 1)); then
      log_file="${RESULTS_DIR}/${scen_id}_run${run}.log"
    fi
    info "[${scen_id}] Running ${script} (${run}/${runs})..."
    rc=0
    # shellcheck disable=SC2310 # record the exact exit code below
    if [[ "${SUITE_PREFIX}" == devsetup && ${#prompts_ref[@]} == 0 ]]; then
      docker exec "${cname}" bash "${script}" "${args_ref[@]}" >> "${log_file}" 2>&1 || rc=$?
    else
      run_interactive "${cname}" "${script}" "${args_ref[@]}" -- "${prompts_file}" "${log_file}" "${9:-600}" || rc=$?
    fi
    # shellcheck disable=SC2094 # verifiers read the transcript while appending assertion results
    if [[ "${rc}" != "${expected_exit}" ]]; then
      status="FAIL"
      note="exit=${rc}, expected ${expected_exit} (see ${log_file})"
      break
    elif [[ "${verify_fn}" != "-" ]] && ! "${verify_fn}" "${cname}" "${log_file}" >> "${log_file}" 2>&1; then
      status="FAIL"
      note="verify failed, see ${log_file}"
      break
    fi
  done

  record_result "${scen_id}" "${status}" "${note}"
  cleanup_scenario "${cname}" "${tag}"
}
