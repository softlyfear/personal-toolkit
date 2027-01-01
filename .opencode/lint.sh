#!/usr/bin/env bash
#
# lint.sh — the repository's quality gate: formatting, static analysis, unit tests.
#
# Usage:  bash .opencode/lint.sh
# Requires: shfmt, shellcheck, bats (see .opencode/RULES.md "Tooling"), uv
#
# Runs strictly in this order and stops at the first failure:
#   1. shfmt -d                  formatting differences
#   2. shellcheck -x -S style    static analysis
#   3. bats .opencode/testing/unit/   unit tests
#   4. Ruff and pytest for each CLI and its tests
#
# Any non-zero exit fails the build. Nothing here rewrites files — use
# `shfmt -i 2 -ci -bn -sr -w` yourself to fix formatting.
#
set -euo pipefail
IFS=$'\n\t'

# =============================================================================
# Constants
# =============================================================================

readonly SHFMT_FLAGS=(-i 2 -ci -bn -sr)
readonly SHELLCHECK_FLAGS=(-x -S style)
# All tests live under .opencode/testing/ — unit tests here, Docker scenario suites alongside.
readonly UNIT_TEST_DIR=".opencode/testing/unit"
readonly CLI_PROJECTS=(claude-auto-ping codex-auto-ping pdf-prep)
readonly RUFF="ruff==0.17.8"
readonly PYTEST="pytest==9.2.0"

# =============================================================================
# UI helpers
# =============================================================================

info() { echo -e "\033[35m[INFO]  $1\033[0m" >&2; }
ok() { echo -e "\033[32m[OK]    $1\033[0m" >&2; }
err() {
  echo -e "\033[31m[ERROR] $1\033[0m" >&2
  exit 1
}

# =============================================================================
# Helpers
# =============================================================================

need_cmd() {
  command -v "$1" > /dev/null 2>&1
}

# "${arr[*]}" would join on IFS, which starts with a newline here.
join_spaces() {
  local IFS=' '
  printf '%s' "$*"
}

require_tools() {
  local tool
  for tool in "$@"; do
    # shellcheck disable=SC2310 # predicate; its return code is handled by this conditional
    if ! need_cmd "${tool}"; then
      err "Required tool not found: ${tool} (see .opencode/RULES.md \"Tooling\")"
    fi
  done
}

# shell_files — every shell script the gate applies to, NUL-separated.
#
# --cached AND --others: a plain `git ls-files` lists only TRACKED files, which would
# silently skip any newly added script until someone remembered to `git add` it — exactly
# when review matters most. --exclude-standard keeps .gitignore'd paths out.
#
# One exclusion, deliberate: .opencode/testing/unit/test_helper/ is vendored
# bats-support/bats-assert — not our code. web3/ stays unmaintained for feature work
# (see AGENTS.md) but is held to the same formatting and static analysis.
shell_files() {
  git ls-files -z --cached --others --exclude-standard '*.sh' '*.bash' \
    | grep -zv '^\.opencode/testing/unit/test_helper/' \
    | sort -zu
}

# =============================================================================
# MAIN
# =============================================================================

main() {
  local repo_root=""
  repo_root="$(git rev-parse --show-toplevel)" || err "Not inside a git repository"
  cd "${repo_root}" || err "Cannot enter repository root: ${repo_root}"

  require_tools shfmt shellcheck bats git uv uvx

  local -a files=()
  # shellcheck disable=SC2312 # an empty file list is caught by the count check on the next line
  mapfile -d '' -t files < <(shell_files)
  ((${#files[@]} > 0)) || err "No shell files found to check"

  info "Checking ${#files[@]} shell files"

  info "1/4 shfmt -d"
  # shellcheck disable=SC2312 # exit status of this substitution is intentionally unused here
  shfmt "${SHFMT_FLAGS[@]}" -d "${files[@]}" \
    || err "Formatting differs. Fix with: shfmt $(join_spaces "${SHFMT_FLAGS[@]}") -w <files>"
  # shellcheck disable=SC2312 # exit status of this substitution is intentionally unused here
  ok "formatting matches shfmt $(join_spaces "${SHFMT_FLAGS[@]}")"

  # shellcheck disable=SC2312 # exit status of this substitution is intentionally unused here
  info "2/4 shellcheck $(join_spaces "${SHELLCHECK_FLAGS[@]}")"
  shellcheck "${SHELLCHECK_FLAGS[@]}" "${files[@]}" \
    || err "ShellCheck reported findings (suppress only per-line, with a reason)"
  ok "shellcheck clean"

  info "3/4 bats ${UNIT_TEST_DIR}"
  bats "${UNIT_TEST_DIR}" || err "Unit tests failed"
  ok "unit tests passed"

  info "4/4 Ruff and pytest"
  local project
  local -a paths=(cli)
  for project in "${CLI_PROJECTS[@]}"; do
    paths+=(".opencode/testing/${project}")
  done
  uvx "${RUFF}" format --check --extend-exclude .work "${paths[@]}" \
    || err "Python formatting differs. Fix with: uvx ${RUFF} format <files>"
  uvx "${RUFF}" check --extend-exclude .work "${paths[@]}" || err "Ruff reported findings"
  for project in "${CLI_PROJECTS[@]}"; do
    info "pytest ${project}"
    # Keep tests out of installed environments, especially pdf-prep's GPU build.
    UV_PROJECT_ENVIRONMENT="${repo_root}/cli/${project}/.venv-test" \
      uv run --quiet --locked --project "cli/${project}" --with "${PYTEST}" \
      pytest -q -p no:cacheprovider ".opencode/testing/${project}" \
      || err "${project} tests failed"
  done
  ok "python checks passed"

  ok "All checks passed"
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
  main "$@"
fi
