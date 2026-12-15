#!/usr/bin/env bash
#
# configuring_server.sh — initial VPS hardening (Ubuntu, latest LTS)
#
# Usage:  bash configuring_server.sh [port] [--user NAME] [--password PASS | --password-file PATH]
# Requires: root, interactive TTY (/dev/tty), util-linux (flock, runuser)
#
# Execution order (main):
#   steps 1–3 — system update, packages, unattended-upgrades, NTP
#   step 4    — SSH: sudo user + hardening (key or password)
#   steps 5–8 — UFW, Fail2Ban, sysctl, journald, cron/at
#
# Functions grouped by: UI · prompts · SSH keys · network · rollback · users · sshd · services
#
# -E so the ERR trap fires inside functions too: without it every failure in this file,
# which is nothing but functions, would be reported with no location at all.
set -Eeuo pipefail
IFS=$'\n\t'

# =============================================================================
# Constants and config paths
# =============================================================================

readonly DEFAULT_SSH_PORT=2244
readonly PROVIDER_DEFAULT_USER="user"
readonly SCRIPT_RAW_URL="https://raw.githubusercontent.com/softlyfear/personal-toolkit/main/server-scripts/configuring_server.sh"

readonly SSHD_MAIN="/etc/ssh/sshd_config"
readonly SSHD_DROPIN_DIR="/etc/ssh/sshd_config.d"
readonly SSHD_PRIVSEP_DIR="/run/sshd"
# The 00- prefix is required: sshd applies the FIRST value it encounters,
# and drop-ins are read in lexicographic order — 00- wins over 50-cloud-init.conf
readonly SSHD_DROPIN_FILE="${SSHD_DROPIN_DIR}/00-hardening.conf"

readonly SSH_KEY_TYPE='ssh-ed25519|ecdsa-sha2-nistp(256|384|521)'

# UFW keeps its rules and default policies in plain files; backing those up is the
# only way to undo `ufw delete`, which has no inverse of its own.
readonly UFW_STATE_FILES=(/etc/ufw/user.rules /etc/ufw/user6.rules /etc/ufw/ufw.conf /etc/default/ufw)

readonly AUTOREVERT_SNAPSHOT="/root/.pre-hardening-ssh.tar"
readonly AUTOREVERT_SCRIPT="/usr/local/sbin/hardening-autorevert"
readonly AUTOREVERT_CONFIRM="/usr/local/sbin/hardening-confirm"
readonly AUTOREVERT_SERVICE="/etc/systemd/system/hardening-autorevert.service"
readonly AUTOREVERT_TIMER="/etc/systemd/system/hardening-autorevert.timer"
# Below 5 minutes the timer could fire while the script is still finishing.
readonly MIN_CONFIRM_WINDOW_MIN=5
readonly MAX_CONFIRM_WINDOW_MIN=1440

# =============================================================================
# Rollback state (revert on failure until SCRIPT_SUCCEEDED=true)
# =============================================================================

# Assigned in main so that sourcing this file runs nothing.
ROLLBACK_ID=""
ROLLBACK_SSHD_BACKUP=""
ROLLBACK_SSHD_DROPIN_BACKUP=""
ROLLBACK_SSHD_DROPIN_HAD_FILE=false
ROLLBACK_FAIL2BAN_TOUCHED=false
ROLLBACK_FAIL2BAN_BACKUP=""
ROLLBACK_FAIL2BAN_HAD_FILE=false
ROLLBACK_SUDOERS_BACKUP=""
ROLLBACK_SUDOERS_CREATED=false
SSH_SOCKET_MASKED=false
SSH_SOCKET_DISABLED=false
ROLLBACK_SSH_SERVICE_UNIT=""
ROLLBACK_SSH_SERVICE_WAS_ENABLED=""
ROLLBACK_FAIL_LINE=""
ROLLBACK_FAIL_FUNC=""
ROLLBACK_UFW_WAS_ACTIVE=false
ROLLBACK_UFW_MODIFIED=false
ROLLBACK_UFW_BACKUP_DIR=""
UFW_EXTRA_OPEN_TARGETS=""
ROLLBACK_AUTOREVERT_INSTALLED=false
SCRIPT_SUCCEEDED=false
SYSCTL_LOG=""
SSH_USER_PASSWORD=""
CREDENTIALS_FILE=""
CLI_PRESET_PASSWORD=""
CLI_PRESET_PASSWORD_FLAG=""
CONFIRM_WINDOW_MIN=0
PROVIDER_USER_CLEANUP_FAILED=false
ROLLBACK_SYSCTL_UNIT_CREATED=false
ROLLBACK_SYSCTL_UNIT_BACKUP=""
ROLLBACK_SSHD_LEGACY_DROPIN=""
ROLLBACK_GAI_MODIFIED=false
ROLLBACK_GAI_BACKUP=""
# Set once this script creates the account or grants it sudo — an account that merely
# happened to exist must not be reported as something the rollback left behind.
ROLLBACK_USER_MODIFIED=false
NTP_SYNCHRONIZED=false

# =============================================================================
# UI: logging and final summary
# =============================================================================

info() { echo -e "\033[35m[INFO]  $1\033[0m" >&2; }
ok() { echo -e "\033[32m[OK]    $1\033[0m" >&2; }
warn() { echo -e "\033[33m[WARN]  $1\033[0m" >&2; }
err() {
  echo -e "\033[31m[ERROR] $1\033[0m" >&2
  exit 1
}
sep() { echo -e "\033[35m-----------------------------------------------------------------\033[0m" >&2; }

readonly C_R='\033[0m' C_B='\033[1m' C_D='\033[2m'
readonly C_G='\033[32m' C_C='\033[36m' C_M='\033[35m' C_Y='\033[33m' C_BL='\033[34m'

sum_line() { echo -e "  ${C_G}✔${C_R}  $1"; }
sum_item() { echo -e "  ${C_G}✔${C_R}  ${C_B}$1${C_R}${2:+ ${C_D}— $2${C_R}}"; }
sum_cmd() { printf '      %b%s%b\n' "${C_Y}" "$1" "${C_R}"; }
sum_note() { echo -e "  ${C_Y}⚠${C_R}  $1"; }

is_ipv4_address() {
  [[ "$1" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]
}

# Raw address as printed by OpenSSH and iproute2: no brackets. A zone id is
# stripped by the caller. Two "::" compressions are not a valid address.
is_ipv6_address() {
  local addr="$1"
  local once=""

  [[ "${addr}" =~ ^[0-9A-Fa-f:]+$ ]] || return 1
  [[ "${addr}" == *:* ]] || return 1
  once="${addr/::/}"
  [[ "${once}" != *"::"* ]] || return 1
  return 0
}

is_link_local_ipv6() {
  local addr="${1,,}"
  [[ "${addr}" == fe80:* ]]
}

# ssh treats an unbracketed IPv6 address as a host:port pair.
format_ssh_host() {
  local host="$1"
  if [[ "${host}" == *:* ]]; then
    printf '[%s]' "${host}"
    return 0
  fi
  printf '%s' "${host}"
}

detect_server_ip() {
  local ip="" candidate=""
  local -a addrs=()

  # Address the admin SSH'd into (best when script runs over SSH), either family.
  if [[ -n "${SSH_CONNECTION:-}" ]]; then
    ip="$(awk '{print $3}' <<< "${SSH_CONNECTION}")"
    # shellcheck disable=SC2310 # predicate; its return code is handled by this conditional
    if is_ipv4_address "${ip}" || is_ipv6_address "${ip}"; then
      printf '%s' "${ip}"
      return 0
    fi
  fi

  # Default route source (typical VPS address). Prefer IPv4, then a global IPv6.
  if command -v ip > /dev/null 2>&1; then
    ip="$(ip -4 route get 1.1.1.1 2> /dev/null | awk '{for (i = 1; i <= NF; i++) if ($i == "src") { print $(i + 1); exit }}')"
    # shellcheck disable=SC2310 # predicate; its return code is handled by this conditional
    if is_ipv4_address "${ip}"; then
      printf '%s' "${ip}"
      return 0
    fi
    ip="$(ip -6 route get 2001:4860:4860::8888 2> /dev/null | awk '{for (i = 1; i <= NF; i++) if ($i == "src") { print $(i + 1); exit }}')"
    ip="${ip%%%*}"
    # shellcheck disable=SC2310 # predicate; its return code is handled by this conditional
    if is_ipv6_address "${ip}" && ! is_link_local_ipv6 "${ip}"; then
      printf '%s' "${ip}"
      return 0
    fi
  fi

  # hostname -I is unordered and often lists IPv6 first. A later IPv4 is still usable.
  if command -v hostname > /dev/null 2>&1; then
    # shellcheck disable=SC2207 # addresses are space-separated; the explicit IFS keeps the split
    IFS=' ' read -r -a addrs <<< "$(hostname -I 2> /dev/null || true)"
    for candidate in "${addrs[@]}"; do
      candidate="${candidate%%%*}"
      # shellcheck disable=SC2310 # predicate; its return code is handled by this conditional
      if is_ipv4_address "${candidate}"; then
        printf '%s' "${candidate}"
        return 0
      fi
    done
    for candidate in "${addrs[@]}"; do
      candidate="${candidate%%%*}"
      # shellcheck disable=SC2310 # predicate; its return code is handled by this conditional
      if is_ipv6_address "${candidate}" && ! is_link_local_ipv6 "${candidate}"; then
        printf '%s' "${candidate}"
        return 0
      fi
    done
  fi

  printf '%s' '<your-server-ip>'
}

print_final_summary() {
  echo ""
  echo -e "${C_M}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${C_R}"
  echo -e "${C_B}${C_G}  ✔  SERVER HARDENING COMPLETE${C_R}"
  echo -e "${C_M}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${C_R}"
  echo ""
  echo -e "${C_B}${C_C}  Summary${C_R}"
  echo ""

  sum_line "System updated/upgraded"

  if [[ "${USE_SSH_KEY_AUTH}" == "true" ]]; then
    sum_item "SSH" "publickey only · ed25519/ecdsa · rsa disabled"
    if [[ "${USE_NOPASSWD_SUDO:-false}" == "true" ]]; then
      sum_item "Sudo access" "passwordless (NOPASSWD)"
    else
      sum_item "Sudo access" "password required"
    fi
  else
    sum_item "SSH" "password only · root login disabled"
    sum_item "Sudo access" "password required (NOPASSWD removed if existed)"
  fi

  sum_item "Sudo user" "${SSH_USER} · AllowUsers · root login disabled"
  sum_item "SSH port" "${SSH_PORT}/tcp · IPv4 + IPv6 when available"
  sum_item "Outgoing connections" "IPv6 preferred via glibc · IPv4 available"
  [[ "${SSH_PORT}" != "22" ]] && sum_item "ssh.socket" "disabled and masked"
  if [[ -n "${UFW_EXTRA_OPEN_TARGETS}" ]]; then
    sum_item "UFW" "enabled · ${SSH_PORT}/tcp (limit) · also open: ${UFW_EXTRA_OPEN_TARGETS//,/, } · logging on"
  else
    sum_item "UFW" "enabled · only ${SSH_PORT}/tcp (limit) · logging on"
  fi
  sum_item "Fail2Ban" "sshd jail enabled"
  sum_line "Unattended upgrades enabled"
  if [[ "${NTP_SYNCHRONIZED}" == "true" ]]; then
    sum_line "NTP time synchronization enabled"
  else
    sum_note "NTP enabled, clock not synchronized yet — check: timedatectl show -p NTPSynchronized"
  fi
  sum_line "Sysctl hardening (/etc/sysctl.d/98-hardening.conf)"
  sum_line "Journald log limits (SystemMaxUse=200M, MaxRetentionSec=14day)"

  echo ""
  echo -e "${C_B}${C_BL}  Next steps${C_R}"
  echo ""

  if [[ -n "${SSH_USER_PASSWORD:-}" ]]; then
    echo -e "  ${C_B}Credentials${C_R} ${C_D}(save now — shown once)${C_R}"
    echo ""
    sum_cmd "User:     ${SSH_USER}"
    sum_cmd "Password: ${SSH_USER_PASSWORD}"
    echo ""
    if [[ -n "${CREDENTIALS_FILE}" ]]; then
      sum_note "Also saved to ${CREDENTIALS_FILE} (root, mode 600) — delete it once stored:"
      sum_cmd "shred -u ${CREDENTIALS_FILE}"
      echo ""
    fi
  fi

  local server_ip="" ssh_host=""
  server_ip="$(detect_server_ip)"
  ssh_host="$(format_ssh_host "${server_ip}")"

  sum_note "DO NOT CLOSE THIS SESSION YET — test in a new terminal:"
  sum_cmd "ssh -p ${SSH_PORT} ${SSH_USER}@${ssh_host}"
  sum_cmd "sudo -i"
  echo ""

  if [[ "${ROLLBACK_AUTOREVERT_INSTALLED}" == "true" ]]; then
    if systemctl is-active --quiet hardening-autorevert.timer; then
      sum_note "Auto-revert is armed: SSH and the firewall go back to their pre-hardening state in ${CONFIRM_WINDOW_MIN} min."
      sum_note "Once the new session above works, cancel it:"
      sum_cmd "sudo ${AUTOREVERT_CONFIRM}"
    else
      sum_note "Auto-revert is NOT active. Do not close this session until a new login works — there is no timer to restore access."
    fi
    echo ""
  fi
  echo -e "${C_M}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${C_R}"
}

# =============================================================================
# Interactive input (TTY)
# =============================================================================

# -r /dev/tty passes with no controlling terminal too — the device node always exists.
# Only an actual open distinguishes "piped, no tty" from a real terminal.
tty_is_usable() {
  { true < /dev/tty; } 2> /dev/null
}

read_tty() {
  # shellcheck disable=SC2310 # predicate; its return code is handled by this conditional
  if ! tty_is_usable; then
    err "Interactive input requires a TTY. Download first: wget -qO /tmp/setup.sh ${SCRIPT_RAW_URL} && bash /tmp/setup.sh"
  fi
  # Reset the lockout window before blocking. The timer is armed before these
  # prompts; without this, pasting a key can consume it and the safety net fires
  # underneath the run.
  rearm_lockout_autorevert
  # Opening /dev/tty is not enough: under sudo with stdout redirected (`| tee log`,
  # `> log`) sudo runs without a pty, and the read fails with EIO instead of blocking.
  # Bare `read` would surface that as a raw bash error under set -e.
  if ! IFS= read -r "$1" < /dev/tty 2> /dev/null; then
    err "Cannot read your answer from the terminal (end of input or I/O error). Do not redirect the output of this script while it asks questions — drop the '| tee'/'> file' part, or run it as root instead of under sudo."
  fi
}

sanitize_username_input() {
  local raw="$1"
  raw="${raw//$'\r'/}"
  raw="${raw//$'\n'/}"
  raw="${raw//$'\ufeff'/}"
  printf '%s' "${raw}" | LC_ALL=C tr -cd '[:alnum:]_-' | tr '[:upper:]' '[:lower:]'
}

# root is rejected: PermitRootLogin no would block login under that name anyway,
# and the operator would silently end up with no working access and no way to roll back.
is_reserved_username() {
  case "$1" in
    root) return 0 ;;
    *) return 1 ;;
  esac
}

prompt_yes_no() {
  local -n _result=$1
  local prompt=$2
  local default_yes=${3:-true}
  local max_attempts=5
  local attempt=1
  local input=""

  while ((attempt <= max_attempts)); do
    echo ""
    info "${prompt}"
    if [[ "${default_yes}" == "true" ]]; then
      info "[Y/n] (default: yes — Enter or Space)"
    else
      info "[y/N] (default: no — Enter or Space)"
    fi
    read_tty input
    input="${input//[[:space:]]/}"

    if [[ -z "${input}" ]]; then
      if [[ "${default_yes}" == "true" ]]; then
        _result=true
      else
        _result=false
      fi
      return 0
    fi

    case "${input,,}" in
      y | yes)
        _result=true
        return 0
        ;;
      n | no)
        _result=false
        return 0
        ;;
      *)
        # Anything else falls through to the retry warning below.
        ;;
    esac

    warn "Enter y/yes or n/no (try again ${attempt}/${max_attempts})"
    ((attempt++)) || true
  done

  err "Too many invalid answers"
}

prompt_sudo_username() {
  if [[ -n "${SSH_USER:-}" ]]; then
    info "Using username: ${SSH_USER}"
    return 0
  fi

  local max_attempts=5
  local attempt=1
  local raw=""

  while ((attempt <= max_attempts)); do
    echo ""
    if ((attempt == 1)); then
      info "Enter sudo username [admin]:"
    else
      warn "Invalid username. Use a-z, 0-9, _, - (try again ${attempt}/${max_attempts}):"
    fi
    read_tty raw
    raw="$(sanitize_username_input "${raw}")"
    SSH_USER="${raw:-admin}"

    # shellcheck disable=SC2310 # predicate; its return code is handled by this conditional
    if is_reserved_username "${SSH_USER}"; then
      warn "Username '${SSH_USER}' is reserved (root login stays disabled by this script) — choose another (try again ${attempt}/${max_attempts}):"
      ((attempt++)) || true
      continue
    fi

    if [[ "${SSH_USER}" =~ ^[a-z_][a-z0-9_-]*$ ]]; then
      return 0
    fi
    ((attempt++)) || true
  done

  err "Invalid username after ${max_attempts} attempts"
}

validate_password_strength() {
  local pass="$1"

  [[ ${#pass} -ge 12 ]] || return 1
  [[ "${pass}" =~ [[:upper:]] ]] || return 1
  [[ "${pass}" =~ [[:lower:]] ]] || return 1
  [[ "${pass}" =~ [[:digit:]] ]] || return 1
  [[ "${pass}" =~ [^[:alnum:]] ]] || return 1
  return 0
}

generate_secure_password() {
  local pass="" random_part=""

  # hex yields lowercase + digits; the Aa1! suffix guarantees upper/lower/digit/special
  if command -v openssl > /dev/null 2>&1; then
    random_part="$(openssl rand -hex 12)"
  else
    random_part="$({ LC_ALL=C tr -dc 'a-f0-9' < /dev/urandom || true; } | head -c 24)"
  fi
  [[ -n "${random_part}" ]] || return 1

  pass="${random_part}Aa1!"
  # shellcheck disable=SC2310 # predicate; its return code is handled by this conditional
  validate_password_strength "${pass}" || return 1
  printf '%s' "${pass}"
  return 0
}

# An auto-generated password would otherwise exist only in the terminal that ran
# the script: losing that scrollback leaves a reachable server with unusable sudo.
save_user_credentials() {
  local user="$1"
  local pass="$2"
  local file="/root/.${user}-credentials"
  local created="" staged

  created="$(date -Is)"
  if ! staged="$(mktemp "${file}.XXXXXXXXXX")" \
    || ! printf 'user=%s\npassword=%s\nssh_port=%s\ncreated=%s\n' \
      "${user}" "${pass}" "${SSH_PORT}" "${created}" > "${staged}" \
    || ! chmod 600 "${staged}" || ! mv -T "${staged}" "${file}"; then
    [[ -z "${staged}" ]] || rm -f -- "${staged}"
    warn "Could not save credentials to ${file} — copy the password from the summary"
    return 0
  fi
  CREDENTIALS_FILE="${file}"
}

set_user_password() {
  local user="$1"
  local pass="$2"

  printf '%s:%s\n' "${user}" "${pass}" | chpasswd || err "Failed to set password for ${user}"
  SSH_USER_PASSWORD="${pass}"
  save_user_credentials "${user}" "${pass}"
  # shellcheck disable=SC2310 # predicate; its return code is handled by this conditional
  if ! validate_password_strength "${pass}"; then
    warn "Weak password for ${user} (allowed). Recommendation: 12+ chars with upper/lower/digit/special"
  fi
}

prompt_set_password() {
  local user="$1"
  local pass="" pass2=""
  local max_attempts=5
  local attempt=1

  # shellcheck disable=SC2310 # predicate; its return code is handled by this conditional
  if ! tty_is_usable; then
    err "Password input requires a TTY. Download first: wget -qO /tmp/setup.sh ${SCRIPT_RAW_URL} && bash /tmp/setup.sh"
  fi

  while ((attempt <= max_attempts)); do
    echo ""
    if ((attempt == 1)); then
      info "Set password for ${user}:"
    else
      warn "Passwords did not match or empty. Try again (${attempt}/${max_attempts}):"
    fi
    # Same EIO failure as read_tty, and the same window reset: these reads do not
    # go through read_tty because they must not echo the password.
    rearm_lockout_autorevert
    if ! IFS= read -rs pass < /dev/tty 2> /dev/null; then
      err "Cannot read your answer from the terminal (end of input or I/O error). Do not redirect the output of this script while it asks questions — drop the '| tee'/'> file' part, or run it as root instead of under sudo."
    fi
    echo >&2
    info "Confirm password:"
    rearm_lockout_autorevert
    if ! IFS= read -rs pass2 < /dev/tty 2> /dev/null; then
      err "Cannot read your answer from the terminal (end of input or I/O error). Do not redirect the output of this script while it asks questions — drop the '| tee'/'> file' part, or run it as root instead of under sudo."
    fi
    echo >&2

    if [[ -n "${pass}" && "${pass}" == "${pass2}" ]]; then
      set_user_password "${user}" "${pass}"
      ok "Password set for ${user}"
      return 0
    fi
    ((attempt++)) || true
  done

  err "Failed to set password for ${user} after ${max_attempts} attempts"
}

setup_user_password() {
  local user="$1"

  if [[ -n "${CLI_PRESET_PASSWORD}" ]]; then
    set_user_password "${user}" "${CLI_PRESET_PASSWORD}"
    ok "Password set for ${user} (from ${CLI_PRESET_PASSWORD_FLAG})"
    return 0
  fi

  # Assigned via nameref in prompt_yes_no; declared so static analysis can see it.
  local GENERATE_PASSWORD=""
  prompt_yes_no GENERATE_PASSWORD "Generate secure password automatically?" true

  if [[ "${GENERATE_PASSWORD}" == "true" ]]; then
    local pass=""
    # shellcheck disable=SC2310 # predicate; its return code is handled by this conditional
    pass="$(generate_secure_password)" || err "Failed to generate strong password for ${user}"
    set_user_password "${user}" "${pass}"
    ok "Password set for ${user} (auto-generated strong password — shown once in summary)"
    return 0
  fi

  prompt_set_password "${user}"
}

# =============================================================================
# CLI argument parsing
# =============================================================================

usage() {
  cat << EOF
Usage:
  $(basename "$0") [port] [--user NAME] [--password PASS | --password-file PATH]
                          [--confirm-window MINUTES]

Options:
  port                   SSH port (default: ${DEFAULT_SSH_PORT})
  --user, -u NAME        sudo username (default: prompt, fallback admin)
  --password-file PATH   read password from a file — recommended for
                          automation, does not expose the value via ps/argv
  --password, -p PASS    user password — skips the password prompt.
                          WARNING: visible via ps/proc while the script runs;
                          prefer --password-file
  --confirm-window MIN   arm an auto-revert timer: SSH config and firewall go
                          back to their pre-hardening state after MIN minutes
                          (${MIN_CONFIRM_WINDOW_MIN}-${MAX_CONFIRM_WINDOW_MIN}) unless you run
                          ${AUTOREVERT_CONFIRM}
  --help, -h             show this help

Examples:
  $(basename "$0")
  $(basename "$0") 2255
  $(basename "$0") --user softly --password-file /root/.new-user-pass
  $(basename "$0") 2255 -u admin -p 'StrongP@ssw0rd!'
  $(basename "$0") 2255 --confirm-window 10
EOF
}

parse_cli_args() {
  SSH_PORT="${DEFAULT_SSH_PORT}"

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --user | -u)
        [[ $# -ge 2 ]] || err "--user requires a value"
        # Validated before SSH_USER is set: the rollback trap reports SSH_USER as an
        # account it touched, and a rejected name must not show up there.
        local candidate_user=""
        candidate_user="$(sanitize_username_input "$2")"
        [[ "${candidate_user}" =~ ^[a-z_][a-z0-9_-]*$ ]] || err "Invalid --user: $2"
        # shellcheck disable=SC2310 # predicate; its return code is handled by this conditional
        is_reserved_username "${candidate_user}" && err "--user root is not allowed — root login stays disabled by this script"
        SSH_USER="${candidate_user}"
        shift 2
        ;;
      --password | -p)
        [[ $# -ge 2 ]] || err "--password requires a value"
        [[ -n "$2" && "$2" != *$'\n'* && "$2" != *$'\r'* ]] \
          || err "--password requires a non-empty single line"
        CLI_PRESET_PASSWORD="$2"
        CLI_PRESET_PASSWORD_FLAG="--password"
        warn "--password exposes the value via 'ps'/'/proc/<pid>/cmdline' while this script runs — prefer --password-file for automation"
        shift 2
        ;;
      --password-file)
        [[ $# -ge 2 ]] || err "--password-file requires a path"
        [[ -f "$2" ]] || err "--password-file not found: $2"
        local password_mode
        password_mode="$(stat -Lc '%a' -- "$2")" || err "Cannot inspect --password-file"
        (((8#${password_mode} & 044) == 0)) \
          || warn "--password-file $2 is group/world-readable — recommended: chmod 600 $2"
        CLI_PRESET_PASSWORD="$(head -n1 -- "$2")"
        CLI_PRESET_PASSWORD="${CLI_PRESET_PASSWORD%$'\r'}"
        [[ -n "${CLI_PRESET_PASSWORD}" ]] || err "--password-file is empty: $2"
        CLI_PRESET_PASSWORD_FLAG="--password-file"
        shift 2
        ;;
      --confirm-window)
        [[ $# -ge 2 ]] || err "--confirm-window requires a value in minutes"
        [[ "$2" =~ ^[0-9]+$ ]] || err "Invalid --confirm-window: $2 (expected minutes)"
        local minutes="${2#"${2%%[!0]*}"}"
        ((${#minutes} <= ${#MAX_CONFIRM_WINDOW_MIN} && minutes >= MIN_CONFIRM_WINDOW_MIN && minutes <= MAX_CONFIRM_WINDOW_MIN)) \
          || err "--confirm-window must be between ${MIN_CONFIRM_WINDOW_MIN} and ${MAX_CONFIRM_WINDOW_MIN} minutes"
        CONFIRM_WINDOW_MIN="${minutes}"
        shift 2
        ;;
      --help | -h)
        usage
        exit 0
        ;;
      -*)
        err "Unknown option: $1 (try --help)"
        ;;
      *)
        if [[ "$1" =~ ^[0-9]+$ ]]; then
          SSH_PORT="$1"
        else
          err "Invalid argument: $1 (try --help)"
        fi
        shift
        ;;
    esac
  done

  # Strip padding and bound the decimal length before Bash arithmetic can wrap.
  local port="${SSH_PORT#"${SSH_PORT%%[!0]*}"}"
  if ! [[ "${port}" =~ ^[1-9][0-9]{0,4}$ ]] || ((port > 65535)); then
    err "Invalid SSH port: ${SSH_PORT}"
  fi
  SSH_PORT="${port}"
}

# =============================================================================
# SSH public key: validation and loading
# =============================================================================

sanitize_ssh_pubkey_line() {
  local raw="$1"
  raw="${raw//$'\r'/}"
  raw="${raw//$'\n'/}"
  raw="${raw//$'\ufeff'/}"
  raw="${raw#"${raw%%[![:space:]]*}"}"
  raw="${raw%"${raw##*[![:space:]]}"}"
  if [[ "${raw}" =~ ^(ssh-[^[:space:]]+|ecdsa-sha2-nistp[0-9]+)[[:space:]]+([^[:space:]]+)(.*)$ ]]; then
    raw="${BASH_REMATCH[1]} ${BASH_REMATCH[2]}${BASH_REMATCH[3]}"
  fi
  printf '%s' "${raw}"
}

looks_like_file_path() {
  local s="$1"
  # shellcheck disable=SC2088 # literal tilde matched against user input; must not expand
  [[ "${s}" == "~" || "${s}" == "~/"* || "${s}" == "/"* || "${s}" == "."* ]]
}

sshkey_file_valid() {
  ssh-keygen -l -f "$1" > /dev/null 2>&1
}

validate_ssh_pubkey() {
  local key="$1"
  local key_type="" tmp=""

  key="$(sanitize_ssh_pubkey_line "${key}")"
  [[ -n "${key}" ]] || err "Empty SSH public key"

  if [[ "${key}" == -----BEGIN* ]]; then
    err "This is a PRIVATE key. Use the PUBLIC key (ssh-ed25519 AAAA...) or a .pub file path"
  fi
  # shellcheck disable=SC2310 # predicate; its return code is handled by this conditional
  if looks_like_file_path "${key}"; then
    err "File not found: ${key} — paste the full key line from: cat ~/.ssh/id_ed25519.pub"
  fi

  key_type="${key%% *}"
  case "${key_type}" in
    ssh-ed25519 | ecdsa-sha2-nistp256 | ecdsa-sha2-nistp384 | ecdsa-sha2-nistp521) ;;
    ssh-rsa) err "ssh-rsa is not supported. Generate a new key: ssh-keygen -t ed25519" ;;
    *) err "Unsupported key type '${key_type}'. Use ed25519 or ecdsa (paste: cat ~/.ssh/id_ed25519.pub)" ;;
  esac

  tmp="$(mktemp)"
  printf '%s\n' "${key}" > "${tmp}"
  # shellcheck disable=SC2310 # predicate; its return code is handled by this conditional
  if ! sshkey_file_valid "${tmp}"; then
    rm -f "${tmp}"
    err "Invalid SSH public key. Paste the FULL line from: cat ~/.ssh/id_ed25519.pub"
  fi
  rm -f "${tmp}"
  ok "SSH public key valid (${key_type})"
}

expand_sshkey_path() {
  # shellcheck disable=SC2088 # literal tilde patterns match raw user input; expansion here would defeat the check
  case "$1" in
    "~") printf '%s' "${HOME}" ;;
    # Pattern quoted: an unquoted ~/ would itself expand and never match.
    "~/"*) printf '%s' "${HOME}/${1#"~/"}" ;;
    *) printf '%s' "$1" ;;
  esac
}

load_ssh_pubkey() {
  local input="$1"
  local path="" key="" tmp=""

  input="$(sanitize_ssh_pubkey_line "${input}")"
  [[ -n "${input}" ]] || err "Empty input — paste the public key or a .pub file path"

  if [[ "${input}" =~ ^cat[[:space:]] ]]; then
    err "You pasted the shell command, not the key. On your LAPTOP run that command, then paste the line that starts with ssh-ed25519"
  fi

  if [[ "${input}" == -----BEGIN* ]]; then
    err "This is a PRIVATE key. Use the PUBLIC key (ssh-ed25519 AAAA...) or a .pub file path"
  fi

  tmp="$(mktemp)"
  printf '%s\n' "${input}" > "${tmp}"
  # shellcheck disable=SC2310 # predicate; its return code is handled by this conditional
  if sshkey_file_valid "${tmp}"; then
    rm -f "${tmp}"
    info "Public key entered manually"
    printf '%s' "${input}"
    return 0
  fi
  rm -f "${tmp}"

  path="$(expand_sshkey_path "${input}")"

  if [[ ! -f "${path}" && "${path}" != *.pub && -f "${path}.pub" ]]; then
    warn "Private key path given — using ${path}.pub instead"
    path="${path}.pub"
  fi

  if [[ -f "${path}" ]]; then
    if grep -qE '^-----BEGIN (OPENSSH |EC )?PRIVATE KEY-----' "${path}" 2> /dev/null; then
      err "File is a PRIVATE key: ${path} — use the .pub file or paste the public key line"
    fi
    local raw_key=""
    raw_key="$(< "${path}")"
    [[ "${raw_key}" != *$'\n'* ]] || err "Expected exactly one public key in ${path}"
    key="$(sanitize_ssh_pubkey_line "${raw_key}")"
    tmp="$(mktemp)"
    printf '%s\n' "${key}" > "${tmp}"
    # shellcheck disable=SC2310 # predicate; its return code is handled by this conditional
    if ! sshkey_file_valid "${tmp}"; then
      rm -f "${tmp}"
      err "File is not a valid public key: ${path}"
    fi
    rm -f "${tmp}"
    info "Public key loaded from file: ${path}"
    printf '%s' "${key}"
    return 0
  fi

  # shellcheck disable=SC2310 # predicate; its return code is handled by this conditional
  if looks_like_file_path "${input}"; then
    err "Public key file not found on this server: ${input} — paste the key line (ssh-ed25519 AAAA...), not a laptop path"
  fi

  err "Invalid SSH public key. Paste the line starting with ssh-ed25519 (run on laptop: cat ~/.ssh/id_ed25519.pub, copy the output)"
}

# =============================================================================
# Network and systemd: ports, sshd, units
# =============================================================================

unit_exists() { systemctl cat "$1" > /dev/null 2>&1; }

ss_listening_on_port() {
  local port="$1"
  ss -tln 2> /dev/null | awk -v port="${port}" '
    $1 == "LISTEN" {
      split($4, a, ":")
      if (a[length(a)] == port) found = 1
    }
    END { exit !found }
  '
}

ss_listening_on_ipv6_port() {
  local port="$1"
  ss -6 -tln 2> /dev/null | awk -v port="${port}" '
    $1 == "LISTEN" {
      split($4, a, ":")
      if (a[length(a)] == port) found = 1
    }
    END { exit !found }
  '
}

port_in_use() {
  ss_listening_on_port "$1"
}

get_sshd_runtime_config() {
  # OpenSSH 10.2 prints `sshd -T` keywords in lowercase. OpenSSH 10.5 prints
  # canonical case (`PermitRootLogin`). Callers match the lowercase form.
  sshd -T 2> /dev/null | tr '[:upper:]' '[:lower:]' || true
}

# OpenSSH 10.5 dropped the Debian GSSAPIAuthentication keyword. `sshd -t` only
# warns and still exits 0, so the line must be left out when this binary does
# not advertise the keyword. `get_sshd_runtime_config` is already lowercased.
sshd_supports_gssapi() {
  local cfg=""
  cfg="$(get_sshd_runtime_config)"
  grep -qE '^gssapiauthentication[[:space:]]+' <<< "${cfg}"
}

# /run/sshd is ssh.service's RuntimeDirectory=, so systemd deletes it when the unit is
# stopped — including the `systemctl disable --now ssh.socket` this script runs a few lines
# before validating. Without it `sshd -t`/`sshd -T` abort with "Missing privilege
# separation directory" and the whole run rolls back on a config that was actually fine.
ensure_sshd_privsep_dir() {
  [[ -d "${SSHD_PRIVSEP_DIR}" ]] && return 0
  install -d -m 0755 -o root -g root "${SSHD_PRIVSEP_DIR}" || return 1
  warn "Created missing privilege separation directory ${SSHD_PRIVSEP_DIR}"
}

verify_ssh_port_available() {
  local port="$1"

  # shellcheck disable=SC2310 # predicate; its return code is handled by this conditional
  if ! port_in_use "${port}"; then
    ok "Port ${port}/tcp is available"
    return 0
  fi

  if ss -tlnp 2> /dev/null | grep -E ":${port}\\b" | grep -qiE 'sshd|ssh'; then
    warn "Port ${port}/tcp already used by SSH — assuming re-run"
    return 0
  fi

  err "Port ${port}/tcp is already in use. Specify a free port: bash $0 <port>"
}

# Ubuntu ships sshd socket-activated: ssh.socket enabled, ssh.service disabled. Enabling
# the service here is a persistent change, so record what it was on the first call only —
# later calls would otherwise overwrite the pre-hardening value with our own.
record_ssh_service_state() {
  local unit="$1"
  [[ -n "${ROLLBACK_SSH_SERVICE_UNIT}" ]] && return 0
  ROLLBACK_SSH_SERVICE_UNIT="${unit}"
  ROLLBACK_SSH_SERVICE_WAS_ENABLED="$(systemctl is-enabled "${unit}" 2> /dev/null || true)"
}

restart_sshd_service() {
  # shellcheck disable=SC2310 # predicate; its return code is handled by this conditional
  if unit_exists ssh.service; then
    record_ssh_service_state ssh.service
    systemctl enable ssh.service || true
    systemctl restart ssh.service || err "Failed to restart ssh.service"
  elif unit_exists sshd.service; then
    record_ssh_service_state sshd.service
    systemctl enable sshd.service || true
    systemctl restart sshd.service || err "Failed to restart sshd.service"
  else
    err "No ssh service unit found (ssh.service/sshd.service)"
  fi
}

handle_ssh_socket() {
  # ssh.socket can listen on :22 alongside sshd_config — mask when using a custom port
  # shellcheck disable=SC2310 # predicate; its return code is handled by this conditional
  if ! unit_exists ssh.socket; then
    return 0
  fi

  if systemctl is-active --quiet ssh.socket || systemctl is-enabled --quiet ssh.socket; then
    warn "ssh.socket is active/enabled; disabling it to honor Port from sshd_config"
    SSH_SOCKET_DISABLED=true
    systemctl disable --now ssh.socket || err "Failed to disable ssh.socket"
  fi

  # Read into a variable rather than piping: `systemctl is-enabled` exits 1 for a masked
  # unit, and under pipefail that sinks the whole `| grep -q` test. The guard then never
  # fires, an already-masked socket gets masked again, and the rollback later unmasks a
  # unit this run never touched.
  local socket_state=""
  socket_state="$(systemctl is-enabled ssh.socket 2> /dev/null || true)"
  if [[ "${socket_state}" == "masked" ]]; then
    return 0
  fi

  SSH_SOCKET_MASKED=true
  systemctl mask ssh.socket > /dev/null 2>&1 || err "Failed to mask ssh.socket"
}

# =============================================================================
# Lockout auto-revert (--confirm-window)
# =============================================================================

remove_lockout_autorevert() {
  systemctl disable --now hardening-autorevert.timer > /dev/null 2>&1 || true
  rm -f "${AUTOREVERT_TIMER}" "${AUTOREVERT_SERVICE}" "${AUTOREVERT_SCRIPT}" \
    "${AUTOREVERT_CONFIRM}" "${AUTOREVERT_SNAPSHOT}"
  systemctl daemon-reload > /dev/null 2>&1 || true
  ROLLBACK_AUTOREVERT_INSTALLED=false
}

# Replace SSH/UFW from a pre-hardening snapshot without destroying the live tree
# until the archive has been extracted and checked. The previous `rm -rf /etc/ssh`
# then `tar` left no SSH config at all when extraction failed, and the snapshot
# was the only remaining copy of the host keys.
#
# Optional path arguments exist so unit tests can point this at a temp tree. The
# installed helper calls it with the defaults.
restore_autorevert_snapshot() {
  local snapshot="$1"
  local ssh_dir="${2:-/etc/ssh}"
  local ufw_dir="${3:-/etc/ufw}"
  local ufw_default="${4:-/etc/default/ufw}"
  local stage="" old_ssh=""

  [[ -f "${snapshot}" ]] || return 1
  stage="$(mktemp -d)" || return 1
  # A RETURN trap survives the function unless it clears itself (see RULES.md).
  # Single quotes so stage is expanded when the trap fires, while the local still exists.
  trap 'rm -rf "${stage}"; trap - RETURN' RETURN
  tar -C "${stage}" -xf "${snapshot}" || return 1
  [[ -s "${stage}/ssh/sshd_config" ]] || return 1

  if [[ -e "${ssh_dir}" || -L "${ssh_dir}" ]]; then
    old_ssh="$(mktemp -d "${ssh_dir}.autorevert-old.XXXXXX")" || return 1
    rmdir "${old_ssh}" || return 1
    mv "${ssh_dir}" "${old_ssh}" || return 1
  fi
  if ! cp -a "${stage}/ssh" "${ssh_dir}"; then
    if [[ -n "${old_ssh}" ]]; then
      rm -rf "${ssh_dir}"
      mv "${old_ssh}" "${ssh_dir}" || true
    fi
    return 1
  fi
  [[ -n "${old_ssh}" ]] && rm -rf "${old_ssh}"

  # SSH is already swapped. A later UFW copy failure must not skip the caller's
  # sshd restart — that restart is what makes the restored config reachable.
  if [[ -d "${stage}/ufw" ]]; then
    mkdir -p "${ufw_dir}" || return 2
    cp -a "${stage}/ufw/." "${ufw_dir}/" || return 2
  fi
  if [[ -f "${stage}/default/ufw" ]]; then
    mkdir -p "${ufw_default%/*}" || return 2
    cp -a "${stage}/default/ufw" "${ufw_default}" || return 2
  fi
  [[ -s "${ssh_dir}/sshd_config" ]]
}

# The installed helper is standalone (the wget-piped script is not left on the
# host), so it embeds restore_autorevert_snapshot rather than sourcing this file.
print_hardening_autorevert_script() {
  local minutes="$1" socket_mode="$2" service_mode="$3"
  local fn_text=""
  # shellcheck disable=SC2312 # declare -f failing would leave an empty helper, caught by bash -n below
  fn_text="$(declare -f restore_autorevert_snapshot)"
  [[ -n "${fn_text}" ]] || return 1

  cat << EOF
#!/usr/bin/env bash
# Installed by configuring_server.sh --confirm-window ${minutes}.
set -euo pipefail
logger -t hardening-autorevert "no confirmation within ${minutes}m — restoring pre-hardening SSH access" || true
EOF
  printf '%s\n' "${fn_text}"
  printf 'snapshot=%q\n' "${AUTOREVERT_SNAPSHOT}"
  printf 'socket_mode=%q\nservice_mode=%q\n' "${socket_mode}" "${service_mode}"
  cat << 'EOF'
rc=0
restore_autorevert_snapshot "${snapshot}" || rc=$?
if ((rc == 1)); then
  logger -t hardening-autorevert "SSH restore failed; recovery archive retained" || true
  exit 1
fi
# Same reasoning as rollback_on_failure: re-enable reloads the restored rules on a host
# that had UFW running, and only a host that had it off gets it switched off.
if ((rc == 0)); then
  if grep -qs '^ENABLED=yes' /etc/ufw/ufw.conf; then
    ufw --force enable || rc=1
  elif grep -qs '^ENABLED=no' /etc/ufw/ufw.conf; then
    ufw --force disable || rc=1
  else
    rc=1
  fi
fi
# Ubuntu's ssh.socket adds a dependency to ssh.service. Starting the socket
# separately while the standalone daemon is running is refused by systemd.
case "${socket_mode}" in
  enabled) systemctl unmask ssh.socket && systemctl enable ssh.socket || rc=1 ;;
  disabled) systemctl unmask ssh.socket || rc=1 ;;
esac
if ! systemctl restart ssh.service; then
  rc=1
elif [[ "${socket_mode}" == enabled ]]; then
  # Never disable the fallback service unless socket activation works at boot and now.
  if ! systemctl is-enabled --quiet ssh.socket || ! systemctl is-active --quiet ssh.socket; then
    rc=1
  elif [[ "${service_mode}" == disabled ]]; then
    systemctl disable ssh.service || rc=1
  fi
fi
systemctl stop fail2ban > /dev/null 2>&1 || true
systemctl disable --now hardening-autorevert.timer > /dev/null 2>&1 || true
if ((rc != 0)); then
  logger -t hardening-autorevert "Incomplete SSH/UFW restore; recovery archive retained" || true
  exit 1
fi
rm -f "${snapshot}"
EOF
}

# Fail closed. The previous helper swallowed every systemctl/rm error and still
# printed success, so a non-root run (or a timer that stayed active) looked cancelled.
print_hardening_confirm_script() {
  cat << EOF
#!/usr/bin/env bash
# Cancels the pending hardening auto-revert. Run this once a new SSH session works.
set -euo pipefail
if [[ "\$(id -u)" -ne 0 ]]; then
  printf 'error: run as root: sudo %s\n' '${AUTOREVERT_CONFIRM}' >&2
  exit 1
fi
systemctl disable --now hardening-autorevert.timer
if systemctl is-active --quiet hardening-autorevert.timer; then
  printf 'error: auto-revert timer is still active\n' >&2
  exit 1
fi
rm -f '${AUTOREVERT_TIMER}' '${AUTOREVERT_SERVICE}' '${AUTOREVERT_SCRIPT}' '${AUTOREVERT_SNAPSHOT}'
systemctl daemon-reload || true
printf 'Hardening confirmed — automatic revert cancelled.\n'
printf 'This helper is no longer needed: rm -f %s\n' '${AUTOREVERT_CONFIRM}'
EOF
}

# Arms a one-shot timer that puts SSH and the firewall back the way they were
# unless the operator runs hardening-confirm. The printed "test in a new terminal"
# warning is advice; this is the only mechanism that actually recovers a server
# nobody can log into.
install_lockout_autorevert() {
  local minutes="$1" socket_mode service_mode
  local -a snapshot_paths=(ssh)

  # The firewall is part of "the way it was": disabling UFW outright would recover access
  # by opening everything else the operator had closed.
  [[ -d /etc/ufw ]] && snapshot_paths+=(ufw)
  [[ -f /etc/default/ufw ]] && snapshot_paths+=(default/ufw)

  ROLLBACK_AUTOREVERT_INSTALLED=true
  (umask 077 && tar -C /etc -cf "${AUTOREVERT_SNAPSHOT}" "${snapshot_paths[@]}") \
    || err "Failed to snapshot SSH/UFW config for auto-revert"
  chmod 600 "${AUTOREVERT_SNAPSHOT}"

  # is-enabled prints the state even when disabled or masked (nonzero exit).
  socket_mode="$(systemctl is-enabled ssh.socket 2> /dev/null || true)"
  service_mode="$(systemctl is-enabled ssh.service 2> /dev/null || true)"
  print_hardening_autorevert_script "${minutes}" "${socket_mode}" "${service_mode}" > "${AUTOREVERT_SCRIPT}"
  [[ -s "${AUTOREVERT_SCRIPT}" ]] || err "Failed to write ${AUTOREVERT_SCRIPT}"
  bash -n "${AUTOREVERT_SCRIPT}" || err "Auto-revert helper failed bash -n"
  chmod 700 "${AUTOREVERT_SCRIPT}"

  print_hardening_confirm_script > "${AUTOREVERT_CONFIRM}"
  [[ -s "${AUTOREVERT_CONFIRM}" ]] || err "Failed to write ${AUTOREVERT_CONFIRM}"
  bash -n "${AUTOREVERT_CONFIRM}" || err "Confirm helper failed bash -n"
  chmod 700 "${AUTOREVERT_CONFIRM}"

  cat > "${AUTOREVERT_SERVICE}" << EOF
[Unit]
Description=Revert SSH hardening because no working login was confirmed

[Service]
Type=oneshot
ExecStart=${AUTOREVERT_SCRIPT}
# Runs once ExecStart has exited, so the helper can delete itself without a
# half-read script; leaving these behind would strand dead units on the host.
ExecStopPost=/bin/bash -c 'rm -f ${AUTOREVERT_SCRIPT} ${AUTOREVERT_CONFIRM} ${AUTOREVERT_TIMER} ${AUTOREVERT_SERVICE}; systemctl daemon-reload'
EOF

  cat > "${AUTOREVERT_TIMER}" << EOF
[Unit]
Description=Deadline for confirming a working SSH login after hardening

[Timer]
OnActiveSec=${minutes}min
AccuracySec=1s
RemainAfterElapse=no

[Install]
WantedBy=timers.target
EOF

  systemctl daemon-reload
  systemctl enable --now hardening-autorevert.timer > /dev/null 2>&1 \
    || err "Failed to arm the auto-revert timer"
  ok "Auto-revert armed: SSH and the firewall are restored in ${minutes} min unless you run ${AUTOREVERT_CONFIRM}"
}

# OnActiveSec counts from the moment the timer was started, and the timer is armed before
# the prompts. Restarting it before each wait keeps the window measuring "time to test a
# login", not "time spent pasting a key". An elapsed timer is inactive
# (RemainAfterElapse=no); treating that as "nothing to do" left the summary claiming a
# safety net that had already fired and would not fire again.
# Optional path arguments exist so unit tests can point this at a temp tree.
rearm_lockout_autorevert() {
  local timer="${1:-${AUTOREVERT_TIMER}}"
  local snapshot="${2:-${AUTOREVERT_SNAPSHOT}}"

  [[ "${ROLLBACK_AUTOREVERT_INSTALLED}" == "true" ]] || return 0
  if [[ ! -f "${timer}" || ! -f "${snapshot}" ]]; then
    # The fired helper deletes both. Continuing would re-harden with no way back
    # while the summary still said the timer was armed. After SCRIPT_SUCCEEDED the
    # hardening is already in place and err() would skip the credential summary.
    ROLLBACK_AUTOREVERT_INSTALLED=false
    if [[ "${SCRIPT_SUCCEEDED}" == "true" ]]; then
      warn "Auto-revert already fired during this run. Hardening was re-applied afterwards and the timer is gone. Do not close this session until a new login works."
      return 0
    fi
    err "Auto-revert already fired during this run and restored the pre-hardening SSH and firewall state. This run will roll back anything it changed after that. Check access from a new session or the provider console before retrying."
  fi
  if ! systemctl restart hardening-autorevert.timer > /dev/null 2>&1; then
    if [[ "${SCRIPT_SUCCEEDED}" == "true" ]]; then
      ROLLBACK_AUTOREVERT_INSTALLED=false
      warn "Could not restart the auto-revert timer. Do not close this session until a new login works."
      return 0
    fi
    err "Could not restart the auto-revert timer — refusing to continue without the lockout safety net"
  fi
}

# =============================================================================
# Rollback: revert critical changes on failure
# =============================================================================

# A failed copy can leave a truncated file. Only a completed backup may
# become a rollback source; the caller sets mutation flags before writing.
backup_for_rollback() {
  local source="$1" destination="$1.bak_${ROLLBACK_ID}"
  local -n saved_path="$2"
  if ! cp -p -- "${source}" "${destination}"; then
    rm -f -- "${destination}"
    return 1
  fi
  # shellcheck disable=SC2034 # writes the caller's rollback variable through a nameref
  saved_path="${destination}"
}

# An EXIT trap still runs under errexit. A failed restore must keep both the
# original backup and the current file, and let the other rollback steps run.
restore_rollback_file() {
  local backup="$1" target="$2" staged
  if staged="$(mktemp "${target}.restore.XXXXXXXXXX")" \
    && cp -p -- "${backup}" "${staged}" && mv -T -- "${staged}" "${target}"; then
    warn "Restored ${target} from backup"
    return 0
  fi
  [[ -z "${staged}" ]] || rm -f -- "${staged}" || true
  warn "Could not restore ${target}. Check backup: ${backup}"
  return 1
}

# Keeps only the first firing: under set -E the trap runs again in every frame the error
# unwinds through, and the innermost one is the one worth reporting. The failing command's
# text is deliberately not recorded — set_user_password() would put a plaintext password
# in the log, and this log is what operators paste into issues.
record_failure_context() {
  if [[ -z "${ROLLBACK_FAIL_LINE}" ]]; then
    ROLLBACK_FAIL_LINE="$1"
    ROLLBACK_FAIL_FUNC="$2"
  fi
}

# The trap is armed at the top of main, so it also fires for failures that never got past
# argument parsing. Announcing a rollback there claims work that was never done.
rollback_has_state() {
  [[ -n "${ROLLBACK_SSHD_BACKUP}" ]] && return 0
  [[ "${SSH_SOCKET_MASKED}" == "true" || "${SSH_SOCKET_DISABLED}" == "true" ]] && return 0
  [[ "${ROLLBACK_FAIL2BAN_TOUCHED}" == "true" ]] && return 0
  [[ -n "${ROLLBACK_SUDOERS_BACKUP}" || "${ROLLBACK_SUDOERS_CREATED}" == "true" ]] && return 0
  [[ "${ROLLBACK_SYSCTL_UNIT_CREATED}" == "true" || -n "${ROLLBACK_SYSCTL_UNIT_BACKUP}" ]] && return 0
  [[ "${ROLLBACK_GAI_MODIFIED}" == "true" ]] && return 0
  [[ "${ROLLBACK_UFW_MODIFIED}" == "true" ]] && return 0
  [[ "${ROLLBACK_AUTOREVERT_INSTALLED}" == "true" ]] && return 0
  [[ "${ROLLBACK_USER_MODIFIED}" == "true" ]] && return 0
  return 1
}

rollback_on_failure() {
  local exit_code=$?
  local access_restored=true
  [[ "${exit_code}" -eq 0 || "${SCRIPT_SUCCEEDED}" == "true" ]] && return 0

  sep
  if [[ -n "${ROLLBACK_FAIL_LINE}" ]]; then
    # err() exits, which would abort the rollback before it starts; this carries the same
    # [ERROR] prefix without leaving the trap.
    echo -e "\033[31m[ERROR] Failed in ${ROLLBACK_FAIL_FUNC}() at line ${ROLLBACK_FAIL_LINE}\033[0m" >&2
  fi

  # shellcheck disable=SC2310 # predicate; its return code is handled by this conditional
  if ! rollback_has_state; then
    # Deliberately not "nothing changed": packages and NTP may already be configured by
    # now. Only the surface this rollback covers is known to be untouched.
    warn "Script failed (exit ${exit_code}). Nothing to roll back — SSH, sudo, UFW and Fail2Ban were not modified"
    exit "${exit_code}"
  fi

  warn "Script failed (exit ${exit_code}). Rolling back critical changes..."

  if [[ -n "${ROLLBACK_SSHD_BACKUP}" ]]; then
    # shellcheck disable=SC2310 # collect failed restores before deciding whether to reload SSH
    if [[ "${ROLLBACK_SSHD_DROPIN_HAD_FILE}" == "true" ]]; then
      restore_rollback_file "${ROLLBACK_SSHD_DROPIN_BACKUP}" "${SSHD_DROPIN_FILE}" || access_restored=false
    elif [[ -f "${SSHD_DROPIN_FILE}" ]]; then
      rm -f "${SSHD_DROPIN_FILE}" || access_restored=false
    fi
    if [[ -n "${ROLLBACK_SSHD_LEGACY_DROPIN}" ]]; then
      # shellcheck disable=SC2310 # keep the backups and continue to UFW on failure
      restore_rollback_file "${ROLLBACK_SSHD_LEGACY_DROPIN}" "${SSHD_DROPIN_DIR}/99-hardening.conf" || access_restored=false
    fi
    # shellcheck disable=SC2310 # keep the backups and continue to UFW on failure
    restore_rollback_file "${ROLLBACK_SSHD_BACKUP}" "${SSHD_MAIN}" || access_restored=false
    # A missing /run/sshd fails this test too, which would leave the restored config
    # written but never loaded — the one thing this rollback exists to prevent.
    # shellcheck disable=SC2310 # best effort: sshd -t below is what actually gates the restart
    ensure_sshd_privsep_dir > /dev/null 2>&1 || true
    if [[ "${access_restored}" == true ]] && sshd -t > /dev/null 2>&1; then
      # shellcheck disable=SC2310 # predicate; its return code is handled by this conditional
      if unit_exists ssh.service; then
        systemctl restart ssh.service || access_restored=false
      elif unit_exists sshd.service; then
        systemctl restart sshd.service || access_restored=false
      else
        access_restored=false
      fi
    else
      access_restored=false
    fi
  fi
  # Consumed above; leaving these behind would pile up sshd_config.bak_* on every
  # failed+rolled-back run, same class of bug as the UFW backup (see discard_ufw_backup).
  if [[ "${access_restored}" == true ]]; then
    discard_sshd_backup
  else
    warn "Could not reload the restored SSH configuration. Keeping the SSH backups."
  fi

  if [[ "${SSH_SOCKET_MASKED}" == "true" || "${SSH_SOCKET_DISABLED}" == "true" ]]; then
    if ! systemctl unmask ssh.socket; then
      access_restored=false
      warn "Could not unmask ssh.socket"
    elif [[ "${SSH_SOCKET_DISABLED}" == "true" ]] && ! systemctl enable ssh.socket; then
      access_restored=false
      warn "Could not re-enable ssh.socket; leaving the SSH service enabled"
    elif [[ "${SSH_SOCKET_DISABLED}" == "true" ]]; then
      warn "Re-enabled ssh.socket"
      # Only safe once ssh.socket is enabled again to take over at boot: the running
      # ssh.service is deliberately left up so this rollback cannot drop the operator.
      if [[ "${ROLLBACK_SSH_SERVICE_WAS_ENABLED}" == "disabled" && -n "${ROLLBACK_SSH_SERVICE_UNIT}" ]]; then
        systemctl disable "${ROLLBACK_SSH_SERVICE_UNIT}" || warn "Could not restore SSH service enablement"
      fi
    else
      warn "Unmasked ssh.socket"
    fi
  fi

  if [[ "${ROLLBACK_FAIL2BAN_TOUCHED}" == "true" ]]; then
    if [[ -n "${ROLLBACK_FAIL2BAN_BACKUP}" ]]; then
      # shellcheck disable=SC2310 # retain the backup if copying fails
      if restore_rollback_file "${ROLLBACK_FAIL2BAN_BACKUP}" /etc/fail2ban/jail.local; then
        rm -f "${ROLLBACK_FAIL2BAN_BACKUP}" || warn "Could not remove Fail2Ban backup"
        systemctl restart fail2ban || warn "Failed to restart Fail2Ban"
      fi
    elif [[ "${ROLLBACK_FAIL2BAN_HAD_FILE}" == "false" && -f /etc/fail2ban/jail.local ]]; then
      rm -f /etc/fail2ban/jail.local || warn "Could not remove /etc/fail2ban/jail.local"
      systemctl restart fail2ban || warn "Failed to restart Fail2Ban"
    fi
  fi

  local sudoers_file="/etc/sudoers.d/${SSH_USER:-}"
  if [[ -n "${ROLLBACK_SUDOERS_BACKUP}" ]]; then
    # shellcheck disable=SC2310 # retain the backup if copying fails
    if restore_rollback_file "${ROLLBACK_SUDOERS_BACKUP}" "${sudoers_file}"; then
      rm -f "${ROLLBACK_SUDOERS_BACKUP}" || warn "Could not remove sudoers backup"
    fi
  elif [[ "${ROLLBACK_SUDOERS_CREATED}" == "true" && -f "${sudoers_file}" ]]; then
    rm -f "${sudoers_file}" || warn "Could not remove ${sudoers_file}"
  fi

  if [[ -n "${ROLLBACK_SYSCTL_UNIT_BACKUP}" ]]; then
    # shellcheck disable=SC2310 # retain the backup if copying fails
    if restore_rollback_file "${ROLLBACK_SYSCTL_UNIT_BACKUP}" /etc/systemd/system/sysctl-hardening.service; then
      rm -f "${ROLLBACK_SYSCTL_UNIT_BACKUP}" || warn "Could not remove sysctl unit backup"
      systemctl daemon-reload > /dev/null 2>&1 || true
    fi
  elif [[ "${ROLLBACK_SYSCTL_UNIT_CREATED}" == "true" ]]; then
    systemctl disable sysctl-hardening.service > /dev/null 2>&1 || true
    rm -f /etc/systemd/system/sysctl-hardening.service || warn "Could not remove sysctl-hardening.service"
    systemctl daemon-reload > /dev/null 2>&1 || true
  fi

  if [[ "${ROLLBACK_GAI_MODIFIED}" == "true" ]]; then
    if [[ -n "${ROLLBACK_GAI_BACKUP}" ]]; then
      # shellcheck disable=SC2310 # retain the backup if copying fails
      if restore_rollback_file "${ROLLBACK_GAI_BACKUP}" /etc/gai.conf; then
        rm -f "${ROLLBACK_GAI_BACKUP}" || warn "Could not remove address policy backup"
      fi
    else
      rm -f /etc/gai.conf || warn "Could not remove /etc/gai.conf"
    fi
  fi

  if [[ "${ROLLBACK_UFW_MODIFIED}" == "true" ]]; then
    local action=disable
    [[ "${ROLLBACK_UFW_WAS_ACTIVE}" == "true" ]] && action=enable
    # shellcheck disable=SC2310 # keep the backup if copying or activation failed
    if restore_ufw_config && ufw --force "${action}" > /dev/null 2>&1; then
      discard_ufw_backup
      warn "Restored previous UFW rules and default policies (ufw ${action})"
    else
      access_restored=false
      warn "UFW rollback failed. Recovery files: ${ROLLBACK_UFW_BACKUP_DIR}"
    fi
  fi

  if [[ "${ROLLBACK_AUTOREVERT_INSTALLED}" == "true" ]]; then
    if [[ "${access_restored}" == true ]]; then
      remove_lockout_autorevert
      warn "Disarmed the auto-revert timer (the script already rolled itself back)"
    else
      warn "SSH/UFW rollback incomplete. Leaving auto-revert armed."
    fi
  fi

  # The account itself is never removed: deleting an operator's own user on an error path
  # would be worse than the failure. Say what survived instead, so it is not discovered
  # later by accident — but only for an account this run actually created or escalated.
  if [[ "${ROLLBACK_USER_MODIFIED}" == "true" && -n "${SSH_USER:-}" ]] && id "${SSH_USER}" > /dev/null 2>&1; then
    # set_user_password() (NOPASSWD-disabled path, or NOPASSWD-enabled with
    # --password/--password-file) already ran and left a real password behind — say
    # where to find it instead of wrongly claiming the account has none.
    if [[ -n "${SSH_USER_PASSWORD:-}" ]]; then
      warn "Left in place: user '${SSH_USER}' (group sudo, ~/.ssh/authorized_keys) — a password was already set, see ${CREDENTIALS_FILE:-/root/.${SSH_USER}-credentials}; a re-run reuses this account"
    else
      warn "Left in place: user '${SSH_USER}' (group sudo, ~/.ssh/authorized_keys) — sudo needs a password it has none for; a re-run reuses this account"
    fi
  fi

  exit "${exit_code}"
}

# =============================================================================
# Sudo user: creation, password, authorized_keys
# =============================================================================

remove_provider_default_user() {
  local stale_user="${PROVIDER_DEFAULT_USER}"
  local max_attempts=3
  local attempt=1

  if [[ "${SSH_USER}" == "${stale_user}" ]]; then
    info "Target user is '${stale_user}' — skipping provider default cleanup"
    return 0
  fi

  if ! id "${stale_user}" &> /dev/null; then
    return 0
  fi

  # main() requires EUID 0, so `whoami` is always root here. The login behind `sudo` is in
  # SUDO_USER, the one behind `su -` only in logname. pkill below would kill that session —
  # and this script with it — before the summary shows the credentials.
  local operator_login="${SUDO_USER:-}"
  [[ -n "${operator_login}" ]] || operator_login="$(logname 2> /dev/null || true)"
  if [[ "${operator_login}" == "${stale_user}" ]]; then
    warn "This run was started from a '${stale_user}' login — not removing it now, that would end this session"
    return 1
  fi

  # shellcheck disable=SC2312 # exit status of this substitution is intentionally unused here
  if [[ "$(id -u "${stale_user}")" -eq 0 ]]; then
    warn "Refusing to remove uid 0 account '${stale_user}'"
    return 1
  fi

  warn "Removing provider default user '${stale_user}' (target user: ${SSH_USER})..."
  rm -f "/etc/sudoers.d/${stale_user}"

  # ⚠️ RISK: userdel -rf irreversibly removes the account and its home directory.
  # No rollback possible — only runs after verify_ssh_authorized_key has confirmed
  # working access under the new sudo user.
  while ((attempt <= max_attempts)); do
    # Killed first: `userdel -f` succeeds with processes still running, and those keep the
    # freed uid — which the next useradd may hand to a different account.
    pkill -u "${stale_user}" 2> /dev/null || true
    sleep 1
    pkill -9 -u "${stale_user}" 2> /dev/null || true
    sleep 1

    if userdel -rf "${stale_user}" && ! id "${stale_user}" &> /dev/null; then
      ok "Removed provider default user '${stale_user}'"
      return 0
    fi

    warn "userdel attempt ${attempt}/${max_attempts} failed for '${stale_user}' — retrying"
    ((attempt++)) || true
  done

  warn "Failed to remove user '${stale_user}' after ${max_attempts} attempts"
  return 1
}

clear_history_file_for_user() {
  local user="$1"
  local hist_file=""
  local user_home=""

  user_home="$(getent passwd "${user}" | cut -d: -f6)" || return 0
  [[ "${user_home}" == /* ]] || return 0
  hist_file="${user_home}/.bash_history"

  if [[ -f "${hist_file}" && ! -L "${hist_file}" ]]; then
    # Replace the directory entry as its owner, never truncate a link target as root.
    runuser -u "${user}" -- install -m 600 -T /dev/null "${hist_file}" \
      || warn "Could not clear shell history for ${user}"
  fi
}

clear_password_cli_history() {
  # Best-effort: while the script runs, --password is visible via `ps aux` and
  # /proc/<pid>/cmdline to all local users — that's a Linux kernel-level exposure,
  # it can't be erased after the fact. The only way to avoid it is --password-file.
  [[ -n "${CLI_PRESET_PASSWORD}" ]] || return 0

  warn "Clearing shell history files because --password/--password-file was used (best-effort)..."
  clear_history_file_for_user root

  if [[ -n "${SUDO_USER:-}" && "${SUDO_USER}" != "root" ]]; then
    clear_history_file_for_user "${SUDO_USER}"
  fi

  unset CLI_PRESET_PASSWORD
}

ensure_sudo_user() {
  if id "${SSH_USER}" &> /dev/null; then
    local existing_uid=""
    existing_uid="$(id -u "${SSH_USER}")"
    ((existing_uid != 0 && existing_uid != 65534)) || err "Refusing reserved account ${SSH_USER} (uid=${existing_uid})"
    if ((existing_uid < 1000)); then
      warn "'${SSH_USER}' already exists as a SYSTEM account (uid=${existing_uid}) — granting sudo/SSH access to it is unusual"
      local confirm_system_user=true
      prompt_yes_no confirm_system_user "Grant sudo and SSH key access to existing system account '${SSH_USER}' anyway?" false
      [[ "${confirm_system_user}" == "true" ]] \
        || err "Aborted: refusing to grant access to system account '${SSH_USER}' (uid=${existing_uid}) — pick a different --user"
    fi
    warn "User ${SSH_USER} already exists"
  else
    ROLLBACK_USER_MODIFIED=true
    useradd -m -s /bin/bash "${SSH_USER}"
    ok "User ${SSH_USER} created"
  fi

  ROLLBACK_USER_MODIFIED=true
  if getent group sudo > /dev/null; then
    usermod -aG sudo "${SSH_USER}"
    ok "User ${SSH_USER} added to sudo group"
  elif getent group wheel > /dev/null; then
    usermod -aG wheel "${SSH_USER}"
    ok "User ${SSH_USER} added to wheel group"
  else
    err "Neither sudo nor wheel group found"
  fi

  SSH_USER_HOME="$(getent passwd "${SSH_USER}" | cut -d: -f6)"
  [[ -n "${SSH_USER_HOME}" && -d "${SSH_USER_HOME}" ]] || err "Home directory not found for ${SSH_USER}"
}

# Same reasoning as discard_ufw_backup: only the rollback reads it, so on success it is
# dead weight — and one <user>.bak_* per run otherwise piles up in /etc/sudoers.d.
discard_sudoers_backup() {
  [[ -n "${ROLLBACK_SUDOERS_BACKUP}" ]] && rm -f "${ROLLBACK_SUDOERS_BACKUP}"
  ROLLBACK_SUDOERS_BACKUP=""
  return 0
}

configure_sudo_access() {
  local sudoers_file="/etc/sudoers.d/${SSH_USER}"

  if [[ "${1:-}" == "password" ]]; then
    # Password-only SSH: remove NOPASSWD from previous runs
    if [[ -f "${sudoers_file}" ]]; then
      backup_for_rollback "${sudoers_file}" ROLLBACK_SUDOERS_BACKUP
      rm -f "${sudoers_file}"
      ok "Removed NOPASSWD for ${SSH_USER} (password-only SSH mode)"
    fi
    setup_user_password "${SSH_USER}"
    ok "SSH login configured for ${SSH_USER} (password only)"
    return
  fi

  prompt_yes_no USE_NOPASSWD_SUDO "Enable passwordless sudo (NOPASSWD)? (less secure; default: no — sudo requires password)" false

  if [[ -f "${sudoers_file}" ]]; then
    backup_for_rollback "${sudoers_file}" ROLLBACK_SUDOERS_BACKUP
  fi

  if [[ "${USE_NOPASSWD_SUDO}" == "true" ]]; then
    ROLLBACK_SUDOERS_CREATED=true
    echo "${SSH_USER} ALL=(ALL) NOPASSWD:ALL" > "${sudoers_file}"
    chmod 440 "${sudoers_file}"
    visudo -cf "${sudoers_file}" || err "Invalid sudoers entry for ${SSH_USER}"
    ok "Passwordless sudo configured for ${SSH_USER} (NOPASSWD)"
    # NOPASSWD needs no password, but an explicitly supplied one must not be dropped on the
    # floor: without it the account stays locked, leaving no console login if the key is lost.
    if [[ -n "${CLI_PRESET_PASSWORD}" ]]; then
      set_user_password "${SSH_USER}" "${CLI_PRESET_PASSWORD}"
      ok "Password also set for ${SSH_USER} (from --password/--password-file) — console login stays possible"
    fi
  else
    rm -f "${sudoers_file}"
    ROLLBACK_SUDOERS_CREATED=false
    info "NOPASSWD disabled — ${SSH_USER} will need password for sudo"
    setup_user_password "${SSH_USER}"
    ok "Sudo configured for ${SSH_USER} (password required — NOPASSWD disabled)"
  fi
}

# The first field can be an options list with quoted spaces. Do not silently
# turn a restricted key into an unrestricted one by appending a second copy.
merge_authorized_keys() {
  NEW_KEY="$1" awk '
    BEGIN { split(ENVIRON["NEW_KEY"], key) }
    /^[[:space:]]*(#|$)/ { print; next }
    {
      line = $0
      sub(/^[[:space:]]+/, "", line)
      options = 0
      if ($1 !~ /^(ssh-|ecdsa-|sk-)/)
        options = sub(/^([^"[:space:]]|"([^"\\]|\\.)*")+[[:space:]]+/, "", line)
      split(line, fields)
      if (fields[1] == "ssh-rsa") { removed++; next }
      if (fields[1] == key[1] && fields[2] == key[2]) {
        if (options) restricted = 1
        else found = 1
      }
      print
    }
    END {
      if (removed) print "Removing legacy ssh-rsa keys" > "/dev/stderr"
      if (!found && restricted) {
        print "Supplied SSH key already has options; review authorized_keys or supply a different key" > "/dev/stderr"
        exit 1
      }
      if (!found) print ENVIRON["NEW_KEY"]
    }'
}

setup_ssh_authorized_key() {
  local ak="${SSH_USER_HOME}/.ssh/authorized_keys"
  local sshkey="" sshkey_input="" staged
  local -a as_user=(runuser -u "${SSH_USER}" --)

  echo ""
  info "Paste your SSH PUBLIC KEY (one line starting with ssh-ed25519 AAAA...):"
  warn "Run on your LAPTOP first: cat ~/.ssh/id_ed25519.pub"
  warn "Then paste the OUTPUT here — do NOT paste the cat command itself"
  read_tty sshkey_input

  sshkey="$(load_ssh_pubkey "${sshkey_input}")"
  validate_ssh_pubkey "${sshkey}"

  # Files in a user-controlled home must never be written or chowned as root.
  [[ ! -L "${ak%/*}" && ! -L "${ak}" ]] || err "Refusing symlinked SSH files"
  "${as_user[@]}" mkdir -p -m 700 "${ak%/*}"
  "${as_user[@]}" chmod 700 "${ak%/*}"
  local input=/dev/null
  if [[ -e "${ak}" ]]; then
    [[ -f "${ak}" ]] || err "Expected a regular file at ${ak}"
    input="${ak}"
  fi
  staged="$("${as_user[@]}" mktemp "${ak}.XXXXXXXXXX")"
  # shellcheck disable=SC2310 # pipefail protects the original on read, merge or write failure
  if ! "${as_user[@]}" cat "${input}" | merge_authorized_keys "${sshkey}" | "${as_user[@]}" tee "${staged}" > /dev/null \
    || ! "${as_user[@]}" mv -T "${staged}" "${ak}"; then
    "${as_user[@]}" rm -f "${staged}"
    err "Could not safely update ${ak}"
  fi
  local kind blob _
  IFS=' ' read -r kind blob _ <<< "${sshkey}"
  # shellcheck disable=SC2016 # awk field references, not shell arguments
  "${as_user[@]}" awk -v kind="${kind}" -v blob="${blob}" \
    '$1 == kind && $2 == blob { found = 1 } END { exit !found }' "${ak}" \
    || err "Supplied SSH key missing from ${ak}"
}

verify_ssh_authorized_key() {
  local ak="${SSH_USER_HOME}/.ssh/authorized_keys"

  info "Verifying SSH key for ${SSH_USER} before disabling root login..."
  [[ -f "${ak}" ]] || err "authorized_keys missing for ${SSH_USER}"
  [[ -s "${ak}" ]] || err "authorized_keys is empty for ${SSH_USER}"
  grep -qE "^[[:space:]]*(${SSH_KEY_TYPE})[[:space:]]+" "${ak}" || err "No valid public key in ${ak} (ed25519/ecdsa required)"
  # shellcheck disable=SC2312 # exit status of this substitution is intentionally unused here
  [[ "$(stat -c '%a' "${SSH_USER_HOME}/.ssh")" == "700" ]] \
    || err ".ssh permissions incorrect for ${SSH_USER}"
  # shellcheck disable=SC2312 # exit status of this substitution is intentionally unused here
  [[ "$(stat -c '%a' "${ak}")" == "600" ]] \
    || err "authorized_keys permissions incorrect for ${SSH_USER}"
  # shellcheck disable=SC2312 # exit status of this substitution is intentionally unused here
  [[ "$(stat -c '%U' "${SSH_USER_HOME}/.ssh")" == "${SSH_USER}" ]] \
    || err ".ssh ownership incorrect for ${SSH_USER}"
  # shellcheck disable=SC2312 # exit status of this substitution is intentionally unused here
  [[ "$(stat -c '%U' "${ak}")" == "${SSH_USER}" ]] \
    || err "authorized_keys ownership incorrect for ${SSH_USER}"
  ok "SSH key verified for ${SSH_USER} (safe to disable root login)"
}

# =============================================================================
# SSH hardening: drop-in config, verification, orchestrator
# =============================================================================

backup_sshd_config() {
  mkdir -p "${SSHD_DROPIN_DIR}"

  if [[ -f "${SSHD_DROPIN_FILE}" ]]; then
    ROLLBACK_SSHD_DROPIN_HAD_FILE=true
    backup_for_rollback "${SSHD_DROPIN_FILE}" ROLLBACK_SSHD_DROPIN_BACKUP
  fi

  # Older releases wrote 99-hardening.conf. apply_sshd_hardening deletes it; a
  # failed run must put it back or the previous drop-in is gone while the new
  # one is rolled back.
  local legacy="${SSHD_DROPIN_DIR}/99-hardening.conf"
  if [[ -f "${legacy}" ]]; then
    backup_for_rollback "${legacy}" ROLLBACK_SSHD_LEGACY_DROPIN
  fi
  # This is the flag that arms rollback for the entire SSH configuration.
  backup_for_rollback "${SSHD_MAIN}" ROLLBACK_SSHD_BACKUP
}

# Same reasoning as discard_ufw_backup: only the rollback reads these, so on success they
# are dead weight — and one pair per run otherwise piles up in /etc/ssh forever.
discard_sshd_backup() {
  [[ -n "${ROLLBACK_SSHD_BACKUP}" ]] && rm -f "${ROLLBACK_SSHD_BACKUP}"
  [[ -n "${ROLLBACK_SSHD_DROPIN_BACKUP}" ]] && rm -f "${ROLLBACK_SSHD_DROPIN_BACKUP}"
  [[ -n "${ROLLBACK_SSHD_LEGACY_DROPIN}" ]] && rm -f "${ROLLBACK_SSHD_LEGACY_DROPIN}"
  ROLLBACK_SSHD_BACKUP=""
  ROLLBACK_SSHD_DROPIN_BACKUP=""
  ROLLBACK_SSHD_LEGACY_DROPIN=""
  return 0
}

apply_sshd_hardening() {
  local -a auth_lines=()
  local gssapi_line=""
  backup_sshd_config
  # Leftover from older versions of this script — hardening now lives in 00-hardening.conf
  rm -f "${SSHD_DROPIN_DIR}/99-hardening.conf"

  if [[ "${USE_SSH_KEY_AUTH}" == "true" ]]; then
    auth_lines=(
      "AuthenticationMethods publickey"
      "PubkeyAuthentication yes"
      "PubkeyAcceptedAlgorithms -ssh-rsa,rsa-sha2-256,rsa-sha2-512"
      "PasswordAuthentication no"
    )
  else
    auth_lines=(
      "AuthenticationMethods password"
      "PubkeyAuthentication no"
      "PasswordAuthentication yes"
    )
  fi

  # Probe before the drop-in exists, so a leftover unsupported line cannot
  # hide the keyword. /run/sshd must exist or `sshd -T` aborts empty. Stay
  # outside the redirection below: `sshd -T` writes the whole config to stdout.
  # shellcheck disable=SC2310 # predicate; its return code is handled by this conditional
  ensure_sshd_privsep_dir || err "Cannot create ${SSHD_PRIVSEP_DIR}, required by sshd -t"
  # shellcheck disable=SC2310 # predicate; its return code is handled by this conditional
  if sshd_supports_gssapi; then
    gssapi_line='GSSAPIAuthentication no'
  fi

  {
    cat << EOF
Port ${SSH_PORT}
AddressFamily any
ListenAddress 0.0.0.0
ListenAddress ::
PermitRootLogin no
AllowUsers ${SSH_USER}
EOF
    printf '%s\n' "${auth_lines[@]}"
    printf '%s\n' \
      'KbdInteractiveAuthentication no' \
      'HostbasedAuthentication no'
    [[ -n "${gssapi_line}" ]] && printf '%s\n' "${gssapi_line}"
    cat << 'EOF'
PermitEmptyPasswords no
UsePAM yes
X11Forwarding no
AllowAgentForwarding no
AllowTcpForwarding no
PermitTunnel no
PermitUserEnvironment no
Compression no
MaxAuthTries 3
MaxSessions 3
MaxStartups 10:30:60
ClientAliveInterval 300
ClientAliveCountMax 2
LoginGraceTime 30
EOF
  } > "${SSHD_DROPIN_FILE}"

  [[ "${SSH_PORT}" != "22" ]] && handle_ssh_socket

  info "Validating sshd config..."
  # handle_ssh_socket stops ssh.socket, and systemd then removes RuntimeDirectory=/run/sshd.
  # shellcheck disable=SC2310 # predicate; its return code is handled by this conditional
  ensure_sshd_privsep_dir || err "Cannot create ${SSHD_PRIVSEP_DIR}, required by sshd -t"
  sshd -t || err "sshd config validation failed"
  restart_sshd_service
  sleep 1

  local sshd_runtime_cfg=""
  sshd_runtime_cfg="$(get_sshd_runtime_config)"

  grep -qE '^permitrootlogin[[:space:]]+no$' <<< "${sshd_runtime_cfg}" \
    || err "sshd effective PermitRootLogin is not 'no' (overridden by another config?)"

  if [[ "${USE_SSH_KEY_AUTH}" == "true" ]]; then
    grep -qE '^authenticationmethods[[:space:]]+publickey$' <<< "${sshd_runtime_cfg}" \
      || err "sshd effective auth is not key-only (expected: publickey)"
    ok "SSH auth locked to publickey only"
  else
    grep -qE '^authenticationmethods[[:space:]]+password$' <<< "${sshd_runtime_cfg}" \
      || err "sshd effective auth is not password-only (expected: password)"
    ok "SSH auth locked to password only"
  fi
  ok "PermitRootLogin=no verified via sshd -T"
}

verify_sshd_port() {
  local port="$1"
  local sshd_runtime_cfg=""

  sshd_runtime_cfg="$(get_sshd_runtime_config)"
  grep -qE "^port[[:space:]]+${port}$" <<< "${sshd_runtime_cfg}" \
    || err "Effective sshd port does not include ${port}"
  # shellcheck disable=SC2310 # predicate; its return code is handled by this conditional
  ss_listening_on_port "${port}" || err "sshd is not listening on port ${port}"
}

verify_ssh_address_families() {
  local port="$1"
  local family=""

  family="$(get_sshd_runtime_config | awk '/^addressfamily /{print $2; exit}')"
  [[ "${family}" == "any" ]] || err "sshd effective AddressFamily is not 'any'"
  ss -4 -tln | grep -qE "[[:space:]]0\.0\.0\.0:${port}[[:space:]]" \
    || err "sshd is not listening on IPv4 port ${port}"
  if grep -q . /proc/net/if_inet6 2> /dev/null; then
    # shellcheck disable=SC2310 # predicate; its return code is handled by this conditional
    ss_listening_on_ipv6_port "${port}" || err "sshd is not listening on IPv6 port ${port}"
    ok "SSH accepts IPv4 and IPv6 (port ${port}/tcp)"
  else
    warn "No IPv6 interface is enabled — SSH is available over IPv4 only"
  fi
}

harden_ssh_stack() {
  if [[ "${USE_SSH_KEY_AUTH}" == "true" ]]; then
    info "Setting up sudo user with SSH key authentication..."
    prompt_sudo_username
    ensure_sudo_user
    configure_sudo_access key
    setup_ssh_authorized_key
    verify_ssh_authorized_key
  else
    info "Setting up sudo user with password-only SSH..."
    prompt_sudo_username
    ensure_sudo_user
    configure_sudo_access password
  fi

  rearm_lockout_autorevert
  info "Hardening SSH configuration..."
  warn "⚠️ RISK: SSH will listen on IPv4 and IPv6; restarting it can interrupt access. Rollback: use the provider console to restore /etc/ssh from the backup or use --confirm-window."
  apply_sshd_hardening
  verify_sshd_port "${SSH_PORT}"
  verify_ssh_address_families "${SSH_PORT}"
  ok "SSH ready on port ${SSH_PORT}/tcp"
}

# =============================================================================
# Other services: NTP, UFW, Fail2Ban, sysctl, journald, cron
# =============================================================================

require_ubuntu() {
  local os_id=""

  command -v apt-get > /dev/null 2>&1 \
    || err "This script requires Ubuntu (apt-get not found)"

  if [[ -r /etc/os-release ]]; then
    os_id="$(awk -F= '$1 == "ID" {gsub(/^"|"$/, "", $2); print tolower($2); exit}' /etc/os-release)"
    [[ "${os_id}" == "ubuntu" ]] \
      || warn "Unrecognized distro ID '${os_id}' — proceeding since apt-get is present, but this script is tested only on Ubuntu (latest LTS)"
  fi
}

enable_time_sync() {
  timedatectl set-ntp true || err "Failed to enable NTP"
  sleep 1

  local ntp_service="" svc
  for svc in chrony chronyd systemd-timesyncd; do
    if systemctl is-active --quiet "${svc}" 2> /dev/null; then
      ntp_service=${svc}
      break
    fi
  done

  if [[ -z "${ntp_service}" ]]; then
    # shellcheck disable=SC2310 # predicate; its return code is handled by this conditional
    if unit_exists chrony.service && systemctl is-enabled chrony > /dev/null 2>&1; then
      ntp_service=chrony
    elif unit_exists chronyd.service && systemctl is-enabled chronyd > /dev/null 2>&1; then
      ntp_service=chronyd
    elif unit_exists systemd-timesyncd.service; then
      ntp_service=systemd-timesyncd
    fi
  fi

  if [[ -n "${ntp_service}" ]]; then
    systemctl enable "${ntp_service}" > /dev/null 2>&1 || true
    systemctl restart "${ntp_service}" > /dev/null 2>&1 || true
    ok "NTP daemon: ${ntp_service}"
  else
    warn "No known NTP service found; timedatectl set-ntp remains enabled"
  fi

  local ntp_synced=false _
  for _ in {1..15}; do
    # shellcheck disable=SC2312 # exit status of this substitution is intentionally unused here
    if [[ "$(timedatectl show -p NTPSynchronized --value 2> /dev/null)" == "yes" ]]; then
      ntp_synced=true
      break
    fi
    sleep 2
  done
  NTP_SYNCHRONIZED="${ntp_synced}"

  if [[ "${ntp_synced}" != "true" ]]; then
    warn "NTP not synchronized yet (NTPSynchronized != yes); may sync shortly"
  else
    ok "Time synchronization enabled (NTPSynchronized=yes)"
  fi
}

backup_fail2ban_config() {
  if [[ -f /etc/fail2ban/jail.local ]]; then
    ROLLBACK_FAIL2BAN_HAD_FILE=true
    backup_for_rollback /etc/fail2ban/jail.local ROLLBACK_FAIL2BAN_BACKUP
  fi
  ROLLBACK_FAIL2BAN_TOUCHED=true
}

# Same reasoning as discard_ufw_backup: only the rollback reads it, so on success it is
# dead weight — and one jail.local.bak_* per run otherwise piles up in /etc/fail2ban.
discard_fail2ban_backup() {
  [[ -n "${ROLLBACK_FAIL2BAN_BACKUP}" ]] && rm -f "${ROLLBACK_FAIL2BAN_BACKUP}"
  ROLLBACK_FAIL2BAN_BACKUP=""
  return 0
}

# `ufw status numbered` renders a rule as "[ N] <target> <ACTION> <DIR> <source>", and
# <target> is not always a numeric tcp port: `ufw allow 80` prints a bare "80", and udp
# ports, ranges and application profiles ("Nginx Full") all land here too. Matching only
# ([0-9]+)/tcp left every other shape unseen, so the summary could claim a single open
# port while one of them was still reachable.
readonly UFW_NUMBERED_RULE_RE='^[[:space:]]*\[[[:space:]]*([0-9]+)\][[:space:]]+(.*[^[:space:]])[[:space:]]+(LIMIT|ALLOW|DENY|REJECT)[[:space:]]+(IN|OUT)[[:space:]]+(.*[^[:space:]])[[:space:]]*$'

# Rules this script may remove unattended: a LIMIT rule it wrote itself on an
# earlier run under a different port, and the blanket ALLOW on 22/tcp that
# add_*_xrdp.sh leaves behind. Anything else — including every non-tcp, range and
# profile shape — belongs to the operator and needs an explicit yes.
ufw_rule_is_ours() {
  local target="$1" action="$2" current_port="$3"

  [[ "${target}" != "${current_port}/tcp" ]] || return 1
  [[ "${action}" == "LIMIT" && "${target}" =~ ^[0-9]+/tcp$ ]] && return 0
  [[ "${action}" == "ALLOW" && "${target}" == "22/tcp" ]] && return 0
  return 1
}

# Targets still reachable once enforcement is done, comma-separated. A source-restricted
# rule survives it by design (ufw_foreign_allow_targets only ever offers "IN Anywhere"
# ones for removal), so the summary must not go on claiming a single open port.
ufw_remaining_open_targets() {
  local current_port="$1"
  local rule_line="" target="" action="" direction=""

  # shellcheck disable=SC2312 # `ufw status` failing yields no matching lines, which is the correct no-op outcome here
  while IFS= read -r rule_line; do
    [[ "${rule_line}" =~ ${UFW_NUMBERED_RULE_RE} ]] || continue
    target="${BASH_REMATCH[2]% (v6)}"
    action="${BASH_REMATCH[3]}"
    direction="${BASH_REMATCH[4]}"
    [[ "${direction}" == "IN" ]] || continue
    [[ "${action}" == "LIMIT" || "${action}" == "ALLOW" ]] || continue
    [[ "${target}" != "${current_port}/tcp" ]] || continue
    printf '%s\n' "${target}"
  done < <(ufw status numbered 2> /dev/null) | LC_ALL=C sort -u | paste -sd, -
}

ufw_foreign_allow_targets() {
  local current_port="$1"
  local rule_line="" target="" action="" direction="" rule_source=""

  # shellcheck disable=SC2312 # `ufw status` failing yields no matching lines, which is the correct no-op outcome here
  while IFS= read -r rule_line; do
    [[ "${rule_line}" =~ ${UFW_NUMBERED_RULE_RE} ]] || continue
    target="${BASH_REMATCH[2]% (v6)}"
    action="${BASH_REMATCH[3]}"
    direction="${BASH_REMATCH[4]}"
    rule_source="${BASH_REMATCH[5]}"
    [[ "${direction}" == "IN" ]] || continue
    [[ "${action}" == "LIMIT" || "${action}" == "ALLOW" ]] || continue
    [[ "${rule_source}" == Anywhere* ]] || continue
    [[ "${target}" != "${current_port}/tcp" ]] || continue
    # shellcheck disable=SC2310 # predicate; its return code is handled by this conditional
    ufw_rule_is_ours "${target}" "${action}" "${current_port}" && continue
    printf '%s\n' "${target}"
  done < <(ufw status numbered 2> /dev/null) | LC_ALL=C sort -u | paste -sd, -
}

# Enforces "only ${current_port}/tcp reachable". Rules the script did not write are
# removed only after an explicit yes — silently closing a live 80/443 is an outage.
ufw_enforce_single_open_port() {
  local current_port="$1"
  local rule_line="" rule_num="" target="" action="" direction="" rule_source=""
  local foreign_targets=""
  local remove_foreign=false
  local found=true
  local undeletable=$'\n'

  foreign_targets="$(ufw_foreign_allow_targets "${current_port}")"

  if [[ -n "${foreign_targets}" ]]; then
    warn "UFW already allows other targets from anywhere: ${foreign_targets//,/, }"
    warn "Keeping them leaves more than ${current_port}/tcp reachable; removing them stops that traffic now"
    prompt_yes_no remove_foreign "Remove these existing ALLOW rules too?" false
    [[ "${remove_foreign}" == "true" ]] \
      || warn "Keeping operator rules for: ${foreign_targets//,/, }"
    rearm_lockout_autorevert
  fi

  while [[ "${found}" == "true" ]]; do
    found=false
    # shellcheck disable=SC2312 # `ufw status` failing yields no matching lines, which is the correct no-op outcome here
    while IFS= read -r rule_line; do
      [[ "${rule_line}" =~ ${UFW_NUMBERED_RULE_RE} ]] || continue
      rule_num="${BASH_REMATCH[1]}"
      target="${BASH_REMATCH[2]% (v6)}"
      action="${BASH_REMATCH[3]}"
      direction="${BASH_REMATCH[4]}"
      rule_source="${BASH_REMATCH[5]}"
      [[ "${direction}" == "IN" ]] || continue
      [[ "${action}" == "LIMIT" || "${action}" == "ALLOW" ]] || continue
      [[ "${rule_source}" == Anywhere* ]] || continue
      [[ "${target}" != "${current_port}/tcp" ]] || continue
      # A rule ufw refuses to delete still shows up in the next pass; without this the
      # outer loop would re-select it forever.
      # Keyed on the rule text without its number, so the v4 and v6 twins stay distinct.
      [[ "${undeletable}" == *$'\n'"${rule_line#*]}"$'\n'* ]] && continue
      # shellcheck disable=SC2310 # predicate; its return code is handled by this conditional
      if ! ufw_rule_is_ours "${target}" "${action}" "${current_port}" && [[ "${remove_foreign}" != "true" ]]; then
        continue
      fi
      if ufw --force delete "${rule_num}" > /dev/null 2>&1; then
        warn "Removed UFW rule ${action} ${target}"
      else
        warn "Failed to remove UFW rule ${action} ${target} — leaving it in place"
        undeletable+="${rule_line#*]}"$'\n'
      fi
      # Rule numbers shift after every delete, so the status has to be re-read either way.
      found=true
      break
    done < <(ufw status numbered 2> /dev/null)
  done
}

backup_ufw_config() {
  local file=""

  ROLLBACK_UFW_BACKUP_DIR="/root/.ufw-backup_${ROLLBACK_ID}"
  mkdir -p "${ROLLBACK_UFW_BACKUP_DIR}"
  chmod 700 "${ROLLBACK_UFW_BACKUP_DIR}"
  for file in "${UFW_STATE_FILES[@]}"; do
    [[ -f "${file}" ]] || err "Cannot back up missing UFW state file: ${file}"
    cp -p "${file}" "${ROLLBACK_UFW_BACKUP_DIR}/${file//\//_}"
  done
}

# Only the rollback path consumes this, so it is dead weight once the run succeeded —
# and without this every re-run would leave another copy behind in /root.
discard_ufw_backup() {
  [[ -n "${ROLLBACK_UFW_BACKUP_DIR}" && -d "${ROLLBACK_UFW_BACKUP_DIR}" ]] || return 0
  rm -rf "${ROLLBACK_UFW_BACKUP_DIR}"
  ROLLBACK_UFW_BACKUP_DIR=""
}

restore_ufw_config() {
  local file="" saved=""

  [[ -n "${ROLLBACK_UFW_BACKUP_DIR}" && -d "${ROLLBACK_UFW_BACKUP_DIR}" ]] || return 1
  for file in "${UFW_STATE_FILES[@]}"; do
    saved="${ROLLBACK_UFW_BACKUP_DIR}/${file//\//_}"
    # shellcheck disable=SC2310 # never reload UFW from a partially restored ruleset
    restore_rollback_file "${saved}" "${file}" || return 1
  done
  return 0
}

ufw_limit_rule_present() {
  local port_rule="$1"
  local rules=""

  rules="$(ufw status numbered 2> /dev/null)" || return 1
  local prefix="^[[:space:]]*\[[[:space:]]*[0-9]+\][[:space:]]+${port_rule}[[:space:]]+"
  local incoming='LIMIT[[:space:]]+IN[[:space:]]+Anywhere'
  grep -qE "${prefix}${incoming}([[:space:]]|$)" <<< "${rules}" \
    && grep -qE "${prefix}\(v6\)[[:space:]]+${incoming}[[:space:]]+\(v6\)([[:space:]]|$)" <<< "${rules}"
}

# Returns 2 for "already there" so the caller can still tell a real `ufw limit` failure
# apart from a normal re-run — a blanket `|| true` hid the difference, and the next two
# commands turn a missing SSH rule into a closed firewall.
ufw_limit_port_once() {
  local port_rule="$1"

  # shellcheck disable=SC2310 # predicate; its return code is handled by this conditional
  if ufw_limit_rule_present "${port_rule}"; then
    warn "UFW rule for ${port_rule} already exists — skipping"
    return 2
  fi

  ufw limit "${port_rule}"
}

ensure_root_only_allow() {
  local file="$1"
  if [[ -f "${file}" && "$(< "${file}")" == "root" ]]; then
    chmod 600 "${file}"
    return 0
  fi
  printf 'root\n' > "${file}"
  chmod 600 "${file}"
}

# A single precedence directive replaces glibc's entire default table.
# Preserve other policy directives and restore the complete native-IPv6-first table.
render_ipv6_preference() {
  awk '$1 != "precedence"' "$1"
  cat << 'EOF'
precedence ::1/128 50
precedence ::/0 40
precedence 2002::/16 30
precedence ::/96 20
precedence ::ffff:0:0/96 10
EOF
}

configure_ipv6_preference() {
  local original=/dev/null policy="" addresses="" routes=""
  if [[ -f /etc/gai.conf ]]; then
    original=/etc/gai.conf
    backup_for_rollback /etc/gai.conf ROLLBACK_GAI_BACKUP
  fi
  policy="$(render_ipv6_preference "${original}")"
  ROLLBACK_GAI_MODIFIED=true
  printf '%s\n' "${policy}" > /etc/gai.conf
  ok "Native IPv6 preferred by glibc address selection; IPv4 remains available"
  addresses="$(ip -6 addr show scope global 2> /dev/null || true)"
  routes="$(ip -6 route show default 2> /dev/null || true)"
  if [[ -z "${addresses}" || -z "${routes}" ]]; then
    warn "No global IPv6 address or default route — configure IPv6 with your provider before expecting IPv6 Internet traffic"
  fi
  info "Existing applications may need restarting to reload /etc/gai.conf; applications can override this preference"
}

# At boot systemd-sysctl leaves conf.{all,default}.log_martians at 0; the rest of
# 98-hardening.conf sticks. Re-apply after the network is up.
install_sysctl_reapply_unit() {
  local unit="/etc/systemd/system/sysctl-hardening.service"

  # Flag before the write. On a re-run the unit already exists; deleting it in
  # rollback would drop the previous run's reboot persistence.
  if [[ -f "${unit}" ]]; then
    backup_for_rollback "${unit}" ROLLBACK_SYSCTL_UNIT_BACKUP
  else
    ROLLBACK_SYSCTL_UNIT_CREATED=true
  fi

  cat > "${unit}" << 'EOF'
[Unit]
Description=Re-apply sysctl hardening after the network is up
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/sbin/sysctl -p /etc/sysctl.d/98-hardening.conf

[Install]
WantedBy=multi-user.target
EOF

  systemctl daemon-reload
  systemctl enable sysctl-hardening.service > /dev/null 2>&1 \
    || warn "Could not enable sysctl-hardening.service; sysctl values may not survive reboot"
  ok "sysctl re-apply unit installed (survives reboot)"
}

configure_journald_limits() {
  local dropin_dir="/etc/systemd/journald.conf.d"
  local dropin_file="${dropin_dir}/99-vps-limits.conf"

  mkdir -p "${dropin_dir}"

  if [[ -f "${dropin_file}" ]] \
    && grep -qF 'SystemMaxUse=200M' "${dropin_file}" \
    && grep -qF 'RuntimeMaxUse=100M' "${dropin_file}" \
    && grep -qF 'MaxRetentionSec=14day' "${dropin_file}"; then
    info "journald limits already configured — skipping restart"
    return 0
  fi

  cat > "${dropin_file}" << 'EOF'
[Journal]
SystemMaxUse=200M
RuntimeMaxUse=100M
MaxRetentionSec=14day
SystemMaxFileSize=20M
RuntimeMaxFileSize=10M
Compress=yes
EOF

  chmod 644 "${dropin_file}"
  systemctl restart systemd-journald
  ok "journald limits applied (SystemMaxUse=200M, RuntimeMaxUse=100M, MaxRetentionSec=14day)"
}

wait_for_dpkg_lock() {
  command -v fuser > /dev/null 2>&1 || return 0
  local waited=0
  while fuser /var/lib/dpkg/lock-frontend /var/lib/dpkg/lock > /dev/null 2>&1; do
    ((waited == 0)) && info "Waiting for apt/dpkg lock (unattended-upgrades?)..."
    ((waited >= 300)) && {
      warn "dpkg lock still held after 300s — proceeding anyway"
      return 0
    }
    sleep 5
    ((waited += 5))
  done
}

# =============================================================================
# MAIN — entry point (runs top to bottom)
# =============================================================================

main() {
  # Inside main so sourcing the file installs nothing.
  trap rollback_on_failure EXIT
  # LINENO/FUNCNAME are expanded where the failure happens, not here.
  trap 'record_failure_context "${LINENO}" "${FUNCNAME[0]:-main}"' ERR
  ROLLBACK_ID="$(date +%Y%m%d_%H%M%S)"

  if [[ ${EUID} -ne 0 ]]; then
    err "This script must be run as root. On a fresh VPS: bash $0"
  fi

  require_ubuntu

  # UFW and systemd status checks below parse English output.
  export LC_ALL=C.UTF-8
  parse_cli_args "$@"
  # Serialize the snapshot check, config writes and EXIT rollback as one operation.
  exec 9> /run/configuring-server.lock
  flock -n 9 || err "Cannot acquire the hardening lock; check for another running instance"
  if [[ -e "${AUTOREVERT_TIMER}" || -e "${AUTOREVERT_SNAPSHOT}" ]]; then
    err "A previous auto-revert is pending or left a recovery snapshot. Check SSH access and resolve it before re-running hardening."
  fi
  verify_ssh_port_available "${SSH_PORT}"

  export DEBIAN_FRONTEND=noninteractive
  export APT_LISTCHANGES_FRONTEND=none
  export NEEDRESTART_MODE=a

  sep
  info "Server hardening script started"
  info "SSH port target: ${SSH_PORT}/tcp (both modes; UFW opens this port only)"
  [[ -n "${SSH_USER:-}" ]] && info "Preset username: ${SSH_USER}"
  [[ -n "${CLI_PRESET_PASSWORD}" ]] && info "Preset password: provided via ${CLI_PRESET_PASSWORD_FLAG}"
  sep

  # --- Step 1: system update ---
  info "Updating package lists and upgrading packages..."
  wait_for_dpkg_lock
  apt-get update || err "apt-get update failed"
  wait_for_dpkg_lock
  apt-get upgrade -y || err "apt-get upgrade failed"
  ok "System updated"

  # --- Step 2: security packages ---
  sep
  info "Installing essential security packages..."
  wait_for_dpkg_lock
  apt-get install -y --no-install-recommends \
    sudo openssh-server fail2ban ufw unattended-upgrades \
    || err "Package installation failed"
  ok "Packages installed"

  # --- Step 3: unattended-upgrades and NTP ---
  sep
  info "Configuring unattended-upgrades..."
  cat > /etc/apt/apt.conf.d/20auto-upgrades << 'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
APT::Periodic::AutocleanInterval "7";
EOF
  cat > /etc/apt/apt.conf.d/51custom-unattended-upgrades << 'EOF'
Unattended-Upgrade::Automatic-Reboot "false";
EOF
  dpkg-reconfigure -f noninteractive unattended-upgrades || err "unattended-upgrades reconfigure failed"
  ok "Automatic security updates configured"

  sep
  info "Enabling time synchronization..."
  enable_time_sync

  # --- Step 4: SSH (key or password) + sudo user ---
  sep
  # Assigned via nameref in prompt_yes_no; declared so static analysis can see it.
  USE_SSH_KEY_AUTH=""
  prompt_yes_no USE_SSH_KEY_AUTH "Use SSH key-only access on port ${SSH_PORT}/tcp? (no = login+password on same port; root disabled in both modes)"
  sep

  # Armed before the first change that can cost remote access, so the window covers
  # sshd, ssh.socket and UFW alike.
  if ((CONFIRM_WINDOW_MIN > 0)); then
    install_lockout_autorevert "${CONFIRM_WINDOW_MIN}"
    sep
  fi

  harden_ssh_stack

  # --- Step 5: UFW ---
  sep
  info "Configuring UFW firewall..."
  local ufw_status
  ufw_status="$(ufw status)" || err "Cannot determine the previous UFW state"
  case "${ufw_status%%$'\n'*}" in
    "Status: active") ROLLBACK_UFW_WAS_ACTIVE=true ;;
    "Status: inactive") ROLLBACK_UFW_WAS_ACTIVE=false ;;
    *) err "Unrecognized UFW state; cannot guarantee rollback" ;;
  esac

  # Flag and backup both precede the first mutation: `ufw delete` has no inverse,
  # and a failure anywhere below must still hit the UFW branch of the rollback.
  backup_ufw_config
  ROLLBACK_UFW_MODIFIED=true

  warn "⚠️ RISK: UFW will filter IPv4 and IPv6 and may block existing services. Rollback: restore the saved UFW state from the provider console or use --confirm-window."
  # UFW must protect IPv6 as well as IPv4 before the final firewall is enabled.
  sed -i '/^[[:space:]]*IPV6=/d' /etc/default/ufw
  printf '\nIPV6=yes\n' >> /etc/default/ufw
  if [[ "${ROLLBACK_UFW_WAS_ACTIVE}" == "true" ]]; then
    ufw reload || err "Failed to reload UFW with IPv6 filtering enabled"
  fi

  # Open the new port first. On a host where UFW is already active — the state
  # add_*_xrdp.sh leaves behind — `default deny incoming` takes effect the moment it
  # runs, and sshd has already moved off the old port by now. Opening afterwards
  # would black-hole every new connection across the prompt in
  # ufw_enforce_single_open_port, which waits for an operator who may no longer
  # be able to reach the box.
  local ufw_limit_rc=0
  # shellcheck disable=SC2310 # returns 2 when the rule already exists — a normal re-run, not a failure
  ufw_limit_port_once "${SSH_PORT}/tcp" || ufw_limit_rc=$?
  ((ufw_limit_rc == 0 || ufw_limit_rc == 2)) \
    || err "Failed to add the UFW LIMIT rule for ${SSH_PORT}/tcp — refusing to enable the firewall without it"

  ufw default deny incoming
  ufw default allow outgoing

  ufw_enforce_single_open_port "${SSH_PORT}"

  ufw logging on
  ufw --force enable

  # `ufw status` lists no rules while the firewall is inactive, so this is the first point
  # where the rule can be confirmed instead of assumed. err() here still reaches the UFW
  # branch of the rollback, which restores the previous rules and state.
  # shellcheck disable=SC2310 # predicate; its return code is handled by this conditional
  ufw_limit_rule_present "${SSH_PORT}/tcp" \
    || err "UFW is active but has no rule for ${SSH_PORT}/tcp — refusing to leave SSH firewalled off"

  # shellcheck disable=SC2312 # a failing `ufw status` yields an empty list, which reads as "nothing else open"
  UFW_EXTRA_OPEN_TARGETS="$(ufw_remaining_open_targets "${SSH_PORT}")"
  if [[ -n "${UFW_EXTRA_OPEN_TARGETS}" ]]; then
    warn "Besides ${SSH_PORT}/tcp, UFW still allows: ${UFW_EXTRA_OPEN_TARGETS//,/, } (kept on request or restricted to a source)"
  fi
  ok "UFW enabled (logging on)"

  configure_ipv6_preference

  # --- Step 6: Fail2Ban ---
  sep
  info "Configuring Fail2Ban..."
  backup_fail2ban_config

  cat > /etc/fail2ban/jail.local << EOF
[DEFAULT]
bantime  = 3600
findtime = 600
maxretry = 3
banaction = ufw

[sshd]
enabled  = true
port     = ${SSH_PORT}
backend  = systemd
maxretry = 3
EOF

  systemctl enable fail2ban
  systemctl restart fail2ban
  ok "Fail2Ban configured (sshd jail enabled on port ${SSH_PORT}/tcp)"

  # --- Step 7: sysctl hardening ---
  sep
  info "Applying kernel/network hardening..."
  rm -f /etc/sysctl.d/99-hardening.conf
  cat > /etc/sysctl.d/98-hardening.conf << 'EOF'
net.ipv4.tcp_syncookies = 1
net.ipv4.tcp_max_syn_backlog = 4096
net.ipv4.tcp_synack_retries = 2
net.ipv4.tcp_fin_timeout = 15
net.ipv4.conf.all.accept_redirects = 0
net.ipv4.conf.default.accept_redirects = 0
net.ipv4.conf.all.secure_redirects = 0
net.ipv4.conf.default.secure_redirects = 0
net.ipv4.conf.all.send_redirects = 0
net.ipv4.conf.default.send_redirects = 0
net.ipv4.conf.all.accept_source_route = 0
net.ipv4.conf.default.accept_source_route = 0
net.ipv4.conf.all.log_martians = 1
net.ipv4.conf.default.log_martians = 1
net.ipv4.conf.all.rp_filter = 1
net.ipv4.conf.default.rp_filter = 1
net.ipv4.icmp_echo_ignore_broadcasts = 1
net.ipv6.conf.all.accept_redirects = 0
net.ipv6.conf.default.accept_redirects = 0
EOF

  SYSCTL_LOG="/var/log/sysctl-hardening-${ROLLBACK_ID}.log"
  if sysctl --system > "${SYSCTL_LOG}" 2>&1; then
    ok "Kernel/network hardening applied"
  else
    warn "Some sysctl settings may not have applied; see ${SYSCTL_LOG}"
  fi

  # `sysctl --system` reads /etc/sysctl.conf last, giving it the highest precedence per
  # sysctl(8) — it can silently override 98-hardening.conf. Reproduced live: a VPS image
  # shipped /etc/sysctl.conf with tcp_syncookies=0 for BBR tuning, which won over our =1.
  # Re-apply our file last so it always wins, then verify the effective value rather than
  # trust the write (same reasoning as verify_sshd_port / verify_ssh_address_families).
  sysctl -p /etc/sysctl.d/98-hardening.conf >> "${SYSCTL_LOG}" 2>&1 || true
  local effective_syncookies
  effective_syncookies="$(sysctl -n net.ipv4.tcp_syncookies)"
  if [[ "${effective_syncookies}" != "1" ]]; then
    warn "net.ipv4.tcp_syncookies is not 1 after hardening — check ${SYSCTL_LOG}"
  fi

  install_sysctl_reapply_unit

  # --- Step 8: journald and cron/at ---
  sep
  info "Configuring journald log limits..."
  configure_journald_limits

  sep
  info "Restricting cron and at to root only..."
  ensure_root_only_allow /etc/cron.allow
  ensure_root_only_allow /etc/at.allow
  ok "cron/at restricted"

  # --- Final cleanup: default-user removal and secret hygiene ---
  # Critical hardening (SSH/UFW/Fail2Ban/sysctl/journald) has already succeeded —
  # a failure in the steps below must not roll it back via rollback_on_failure.
  SCRIPT_SUCCEEDED=true
  discard_ufw_backup
  discard_sshd_backup
  discard_fail2ban_backup
  discard_sudoers_backup
  [[ -n "${ROLLBACK_GAI_BACKUP}" ]] && rm -f "${ROLLBACK_GAI_BACKUP}"
  [[ -n "${ROLLBACK_SYSCTL_UNIT_BACKUP}" ]] && rm -f "${ROLLBACK_SYSCTL_UNIT_BACKUP}"

  sep
  info "Removing provider default user..."
  # shellcheck disable=SC2310 # predicate; its return code is handled by this conditional
  if ! remove_provider_default_user; then
    PROVIDER_USER_CLEANUP_FAILED=true
  fi

  clear_password_cli_history

  # The operator can only test a login once the run is over, so the advertised window
  # starts here.
  rearm_lockout_autorevert
  print_final_summary
  unset SSH_USER_PASSWORD

  if [[ "${PROVIDER_USER_CLEANUP_FAILED}" == "true" ]]; then
    err "Provider default user '${PROVIDER_DEFAULT_USER}' was not removed (see the warning above) — once logged in as '${SSH_USER}', remove it manually: userdel -rf ${PROVIDER_DEFAULT_USER}"
  fi
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
  main "$@"
fi
