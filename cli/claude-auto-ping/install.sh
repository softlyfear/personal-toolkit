#!/usr/bin/env bash
#
# install.sh — install claude-auto-ping as a systemd user unit: no prompts, no root, checks at the end
#
# Two steps, same command: step 1 installs uv and the Claude CLI and checks the login; if the CLI is
# not logged in it stops there (exit 0) and tells you to run `claude`. Re-running does step 2.
#
# Usage:  bash <(wget -qO- https://raw.githubusercontent.com/softlyfear/personal-toolkit/main/cli/claude-auto-ping/install.sh)
#         CLAUDE_AUTO_PING_DIR=/opt/ping bash <(wget -qO- ...)   # install somewhere else
# Requires: wget, python3, a systemd user session; never root
# Uninstall: systemctl --user disable --now claude-auto-ping
#            rm ~/.config/systemd/user/claude-auto-ping.service
#            rm -rf ~/.local/share/claude-auto-ping
#
set -euo pipefail
IFS=$'\n\t'

# =============================================================================
# Constants
# =============================================================================

readonly RAW_BASE="https://raw.githubusercontent.com/softlyfear/personal-toolkit/main/cli/claude-auto-ping"
readonly UNIT_NAME="claude-auto-ping.service"
readonly LOCAL_BIN="${HOME}/.local/bin"
readonly UNIT_DIR="${XDG_CONFIG_HOME:-${HOME}/.config}/systemd/user"
readonly INSTALL_DIR="${CLAUDE_AUTO_PING_DIR:-${HOME}/.local/share/claude-auto-ping}"
readonly JOURNAL_WAIT_S=10
# Keep in sync with DEFAULT_MODEL in main.py — the login check must use the model the unit will use
readonly PING_MODEL="haiku"
# Keep in sync with TOKEN_PATH in main.py
readonly TOKEN_FILE="${HOME}/.config/claude-auto-ping/oauth-token"
# The whole application: no clone, nothing else from the repository is needed at run time
readonly APP_FILES=("main.py" "pyproject.toml" "uv.lock" "${UNIT_NAME}.in")

# =============================================================================
# UI helpers
# =============================================================================

info() { echo -e "\033[35m[INFO]  $1\033[0m" >&2; }
ok() { echo -e "\033[32m[OK]    $1\033[0m" >&2; }
warn() { echo -e "\033[33m[WARN]  $1\033[0m" >&2; }
err() {
  echo -e "\033[31m[ERROR] $1\033[0m" >&2
  exit 1
}

# =============================================================================
# Preconditions
# =============================================================================

require_preconditions() {
  local uid="" required_cmd=""

  uid="$(id -u)"
  [[ "${uid}" -ne 0 ]] \
    || err "Run as your normal user, not root: the unit is user-level and the login token lives in \${HOME}/.claude"

  for required_cmd in wget python3 mktemp mv sed stat systemctl loginctl timeout; do
    command -v "${required_cmd}" > /dev/null 2>&1 \
      || err "Required command not found: ${required_cmd}"
  done

  systemctl --user show-environment > /dev/null 2>&1 \
    || err "No systemd user session for this user — log in over SSH as this user and retry"
}

# ~/.local/bin holds uv and claude but is absent from PATH in a fresh non-login shell
ensure_local_bin_on_path() {
  case ":${PATH}:" in
    *":${LOCAL_BIN}:"*) ;;
    *) export PATH="${LOCAL_BIN}:${PATH}" ;;
  esac
}

# =============================================================================
# Tool installers
# =============================================================================

install_from_url() {
  local url="$1" label="$2" tmp_installer=""

  tmp_installer="$(mktemp)"
  # Self-clearing: a RETURN trap otherwise fires again when the caller returns.
  trap 'rm -f "${tmp_installer:-}"; trap - RETURN' RETURN
  wget -qO "${tmp_installer}" "${url}" || err "Failed to download the ${label} installer"
  bash -n "${tmp_installer}" \
    || err "Downloaded ${label} installer failed bash -n (possibly corrupted/tampered)"
  bash "${tmp_installer}"
}

ensure_uv() {
  if command -v uv > /dev/null 2>&1; then
    ok "uv already present"
    return 0
  fi
  warn "uv installer comes from a third party (astral.sh) and is not checksum-pinned in this repo"
  # shellcheck disable=SC2310 # predicate; its return code is handled by set -e in the caller chain
  install_from_url "https://astral.sh/uv/install.sh" "uv"
  command -v uv > /dev/null 2>&1 || err "uv is still not on PATH after install"
  ok "uv installed"
}

ensure_claude() {
  if command -v claude > /dev/null 2>&1; then
    ok "claude CLI already present"
    return 0
  fi
  # shellcheck disable=SC2310 # predicate; its return code is handled by set -e in the caller chain
  install_from_url "https://claude.ai/install.sh" "claude"
  command -v claude > /dev/null 2>&1 || err "claude is still not on PATH after install"
  ok "claude CLI installed"
}

# =============================================================================
# Application files and dependencies
# =============================================================================

fetch_app_files() {
  local app_dir="$1" tmp_dir="" file=""

  tmp_dir="$(mktemp -d)"
  # Self-clearing: a RETURN trap otherwise fires again when the caller returns.
  trap 'rm -rf "${tmp_dir:-}"; trap - RETURN' RETURN

  for file in "${APP_FILES[@]}"; do
    wget -qO "${tmp_dir}/${file}" "${RAW_BASE}/${file}" || err "Failed to download ${file}"
    [[ -s "${tmp_dir}/${file}" ]] || err "Downloaded ${file} is empty"
  done
  # A truncated main.py would otherwise surface hours later, at the first slot
  python3 -m py_compile "${tmp_dir}/main.py" > /dev/null 2>&1 \
    || err "Downloaded main.py failed a syntax check (possibly corrupted/tampered)"

  mkdir -p "${app_dir}" || err "Cannot create ${app_dir}"
  for file in "${APP_FILES[@]}"; do
    mv -f "${tmp_dir}/${file}" "${app_dir}/${file}"
  done
  ok "Application files in ${app_dir} (${#APP_FILES[@]} files, no repository clone)"
}

sync_dependencies() {
  local app_dir="$1"

  [[ -f "${app_dir}/main.py" ]] || err "main.py not found in ${app_dir}"
  (cd "${app_dir}" && uv sync --quiet) || err "uv sync failed in ${app_dir}"
  ok "Python dependencies synced"
}

# A real message is the only way to tell a logged-in CLI from a logged-out one; it doubles as the
# smoke test. claude -p reports a refusal on stdout, so both streams are captured.
verify_login() {
  local output="" status=0 mode="" token="" workdir diagnostic
  local -a ping_cmd=(timeout 300 claude -p "hi" --model "${PING_MODEL}" --no-session-persistence
    --system-prompt "Reply with one word." --tools "" --strict-mcp-config
    --disable-slash-commands --setting-sources project)

  if [[ -e "${TOKEN_FILE}" ]]; then
    [[ -f "${TOKEN_FILE}" ]] || err "${TOKEN_FILE} is not a regular file"
    mode="$(stat -Lc '%a' "${TOKEN_FILE}")" || err "Cannot inspect ${TOKEN_FILE}"
    # main.py refuses a looser file; failing here beats a unit that fails every slot
    [[ "${mode}" == "600" || "${mode}" == "400" ]] \
      || err "${TOKEN_FILE} has mode ${mode} — run: chmod 600 ${TOKEN_FILE}"
    # shellcheck disable=SC2310 # read_token_file propagates validation and I/O errors
    token="$(read_token_file "${TOKEN_FILE}")" || err "Cannot read a single token from ${TOKEN_FILE}"
    [[ -n "${token}" ]] || err "${TOKEN_FILE} is empty"
    info "Using the token from ${TOKEN_FILE}"
  fi

  info "Checking the login with one real message..."
  workdir="$(mktemp -d)" || err "Cannot create a temporary directory"
  output="$(
    cd "${workdir}" || exit 1
    unset ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN CLAUDE_CODE_OAUTH_TOKEN
    if [[ -n "${token}" ]]; then export CLAUDE_CODE_OAUTH_TOKEN="${token}"; fi
    "${ping_cmd[@]}" < /dev/null 2> diagnostic
  )" || status=$?
  diagnostic="$(< "${workdir}/diagnostic")"
  rm -rf -- "${workdir}" || err "Cannot remove temporary directory"
  if [[ "${status}" -eq 0 && "${output}" == *[![:space:]]* ]]; then
    ok "Logged in · reply received"
    return 0
  fi

  # A dead login is the one failure the second pass can fix. A timeout, a missing
  # binary or a usage limit must not look like "step 1 succeeded".
  # shellcheck disable=SC2310 # predicate; its return code is handled by this conditional
  if login_failure_is_auth "${output} ${diagnostic}"; then
    warn "claude rejected the login"
    return 1
  fi
  err "claude login check failed (exit ${status}, no successful reply)"
}

# main.py strips the token. A CRLF paste must not be rejected here and accepted there.
read_token_file() {
  python3 - "$1" << 'EOF'
from pathlib import Path
import sys

try:
    token = Path(sys.argv[1]).read_text(encoding="utf-8").strip()
except (OSError, UnicodeError):
    sys.exit(1)
if "\0" in token or any(c.isspace() for c in token):
    sys.exit(1)
print(token, end="")
EOF
}

login_failure_is_auth() {
  local folded="${1,,}"
  [[ "${folded}" == *"failed to authenticate"* || "${folded}" == *"not logged in"* ]]
}

print_login_instructions() {
  ok "Step 1 of 2 done — uv and the Claude CLI are in place"
  info "Now give it a login. Preferred: a long-lived token (a saved /login expires after ~28 days):"
  echo "  claude setup-token      # here or on any machine with a browser; prints the token"
  echo "  mkdir -p ${TOKEN_FILE%/*} && (umask 077 && cat > ${TOKEN_FILE})"
  echo "                          # paste the token, Enter, Ctrl-D"
  echo ""
  echo "Or log in interactively as this same user: claude, then /login."
  echo "Then re-run this installer to finish step 2."
}

# =============================================================================
# systemd user unit
# =============================================================================

# sed would treat "&", "\" and "|" in a path as replacement syntax, and an unquoted
# ExecStart splits on spaces. Same quoting rules as the Codex installer.
render_unit() {
  local app_dir="$1" output="$2" uv_bin="" claude_bin=""
  uv_bin="$(command -v uv)"
  claude_bin="$(command -v claude || true)"
  python3 - "${app_dir}/${UNIT_NAME}.in" "${output}" "${app_dir}" "${uv_bin}" "${claude_bin}" << 'EOF'
from pathlib import Path
import sys

source, output, directory, uv, claude = sys.argv[1:]

def quote(value):
    if "\n" in value or "\r" in value:
        raise SystemExit("A systemd path cannot contain a newline")
    return '"' + value.replace("\\", "\\\\").replace('"', '\\"').replace("%", "%%") + '"'

path_dirs = []
for binary in (claude, uv):
    if binary:
        path_dirs.append(str(Path(binary).parent))
path_dirs.extend([str(Path.home() / ".local/bin"), "/usr/local/bin", "/usr/bin", "/bin"])
values = {
    "__DIR__": directory.replace("%", "%%"),
    "__UV__": quote(uv),
    "__PATH_ENV__": quote("PATH=" + ":".join(dict.fromkeys(path_dirs))),
}
unit = Path(source).read_text(encoding="utf-8")
for marker, value in values.items():
    unit = unit.replace(marker, value)
for marker in ("__DIR__", "__UV__", "__PATH_ENV__"):
    if marker in unit:
        raise SystemExit(f"unit template still contains {marker}")
Path(output).write_text(unit, encoding="utf-8")
EOF
}

install_unit() {
  local app_dir="$1"

  mkdir -p "${UNIT_DIR}"
  render_unit "${app_dir}" "${UNIT_DIR}/${UNIT_NAME}"
  systemctl --user daemon-reload
  systemctl --user enable "${UNIT_NAME}" > /dev/null 2>&1 \
    || err "systemctl --user enable ${UNIT_NAME} failed"
  # restart, not start: on a re-run the old process still holds the previous main.py
  systemctl --user restart "${UNIT_NAME}" || err "systemctl --user restart ${UNIT_NAME} failed"
  ok "Unit installed and started"
}

# Without linger systemd kills the user manager at logout and the pings stop silently
enable_linger() {
  loginctl enable-linger > /dev/null 2>&1 \
    || warn "loginctl enable-linger failed — pings will stop when your last session ends"
}

# =============================================================================
# Checks
# =============================================================================

wait_for_schedule_line() {
  local waited=0 line=""

  while [[ "${waited}" -lt "${JOURNAL_WAIT_S}" ]]; do
    line="$(journalctl --user -u "${UNIT_NAME}" -n 20 --no-pager 2> /dev/null | grep -F "next ping" | tail -n 1 || true)"
    if [[ -n "${line}" ]]; then
      printf '%s\n' "${line}"
      return 0
    fi
    sleep 1
    waited=$((waited + 1))
  done
  return 1
}

run_checks() {
  local user_name="$1" failures=0 state="" schedule=""

  state="$(systemctl --user is-enabled "${UNIT_NAME}" 2> /dev/null || true)"
  if [[ "${state}" == "enabled" ]]; then
    ok "check: unit enabled"
  else
    warn "check: unit not enabled (is-enabled: ${state:-unknown})"
    failures=$((failures + 1))
  fi

  state="$(systemctl --user is-active "${UNIT_NAME}" 2> /dev/null || true)"
  if [[ "${state}" == "active" ]]; then
    ok "check: unit active"
  else
    warn "check: unit not active (is-active: ${state:-unknown})"
    failures=$((failures + 1))
  fi

  state="$(loginctl show-user "${user_name}" --property=Linger --value 2> /dev/null || true)"
  if [[ "${state}" == "yes" ]]; then
    ok "check: linger enabled (survives logout and reboot)"
  else
    warn "check: linger is '${state:-unknown}' — pings stop at logout"
    failures=$((failures + 1))
  fi

  # shellcheck disable=SC2310 # predicate; its return code is handled by this conditional
  if schedule="$(wait_for_schedule_line)"; then
    ok "check: schedule armed — ${schedule##*INFO }"
  else
    warn "check: no 'next ping' line in the journal after ${JOURNAL_WAIT_S}s"
    failures=$((failures + 1))
  fi

  [[ "${failures}" -eq 0 ]] || err "${failures} check(s) failed — see 'journalctl --user -u ${UNIT_NAME} -n 50'"
}

# =============================================================================
# MAIN
# =============================================================================

main() {
  local app_dir="" user_name=""

  require_preconditions
  ensure_local_bin_on_path
  user_name="$(id -un)"

  info "Step 1 of 2: tools and login"
  ensure_uv
  ensure_claude
  # Nothing is downloaded or installed until the login works: a logged-out CLI ends step 1 cleanly
  # shellcheck disable=SC2310 # predicate; its return code is handled by this conditional
  if ! verify_login; then
    print_login_instructions
    return 0
  fi

  info "Step 2 of 2: application, unit, checks"
  app_dir="${INSTALL_DIR}"
  fetch_app_files "${app_dir}"
  sync_dependencies "${app_dir}"

  install_unit "${app_dir}"
  enable_linger
  run_checks "${user_name}"

  ok "claude-auto-ping is running"
  echo "Directory: ${app_dir}"
  echo "Logs:      journalctl --user -u ${UNIT_NAME} -f"
  echo "Missed:    journalctl --user -u ${UNIT_NAME} -p err"
  echo "Update:    re-run this installer"
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
  main "$@"
fi
