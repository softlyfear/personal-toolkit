#!/usr/bin/env bash
#
# add_gnome_xrdp.sh — install GNOME desktop and xrdp remote desktop
#
# Usage:  bash add_gnome_xrdp.sh
# Requires: Ubuntu; root or sudo; interactive TTY for username/password
#
set -euo pipefail
IFS=$'\n\t'

# =============================================================================
# Constants
# =============================================================================

readonly RDP_PORT=3389
readonly PAM_XRDP_SESMAN="/etc/pam.d/xrdp-sesman"
readonly PAM_ROOT_DENY='auth required pam_succeed_if.so user != root'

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
# Helpers
# =============================================================================

setup_sudo() {
  SUDO=""
  # shellcheck disable=SC2312 # exit status of this substitution is intentionally unused here
  if [[ "$(id -u)" -ne 0 ]]; then
    if ! command -v sudo > /dev/null 2>&1; then
      err "sudo is required when running as non-root user"
    fi
    SUDO="sudo"
  fi
}

require_tty() {
  # -r /dev/tty passes with no controlling terminal too — the device node always exists.
  # Only an actual open distinguishes "piped, no tty" from a real terminal.
  { true < /dev/tty; } 2> /dev/null \
    || err "This script prompts for a username and password: run it from a terminal, not a pipe"
}

# Under sudo with stdout redirected there is no pty: the read fails with EIO
# instead of blocking, and a bare read surfaces that as a raw bash error.
read_tty() {
  if ! IFS= read -r "$1" < /dev/tty 2> /dev/null; then
    err "Cannot read your answer from the terminal (end of input or I/O error). Do not redirect the output of this script while it asks questions."
  fi
}

wait_for_dpkg_lock() {
  command -v fuser > /dev/null 2>&1 || return 0
  local waited=0
  while ${SUDO} fuser /var/lib/dpkg/lock-frontend /var/lib/dpkg/lock > /dev/null 2>&1; do
    ((waited == 0)) && info "Waiting for apt/dpkg lock (unattended-upgrades?)..."
    ((waited >= 300)) && {
      warn "dpkg lock still held after 300s — proceeding anyway"
      return 0
    }
    sleep 5
    ((waited += 5))
  done
}

require_ubuntu() {
  local os_id=""

  # Same warn-only distro check as the other scripts: apt-get missing is fatal,
  # a non-ubuntu ID is not. A hard block here refused Ubuntu derivatives the
  # rest of the repo still runs on.
  command -v apt-get > /dev/null 2>&1 || err "This script requires Ubuntu (apt-get not found)"

  if [[ -r /etc/os-release ]]; then
    os_id="$(awk -F= '$1 == "ID" {gsub(/^"|"$/, "", $2); print tolower($2); exit}' /etc/os-release)"
    [[ "${os_id}" == "ubuntu" ]] \
      || warn "Unrecognized distro ID '${os_id}' — proceeding since apt-get is present, but this script is tested only on Ubuntu (latest LTS)"
  fi
}

prompt_new_user() {
  local max_attempts=5
  local attempt=1
  local raw=""

  while ((attempt <= max_attempts)); do
    echo ""
    if ((attempt == 1)); then
      info "Enter new sudo username:"
    else
      warn "Invalid username. Use a-z, 0-9, _, - (try again ${attempt}/${max_attempts}):"
    fi
    read_tty raw
    raw="${raw,,}"
    NEW_USER="${raw:-admin}"

    # This script denies root in PAM_XRDP_SESMAN; accepting it here would configure
    # a desktop session that is guaranteed to be refused at login.
    if [[ "${NEW_USER}" == "root" ]]; then
      warn "Username 'root' is rejected: this script disables root xrdp login (try again ${attempt}/${max_attempts})"
      ((attempt++)) || true
      continue
    fi

    if [[ "${NEW_USER}" =~ ^[a-z_][a-z0-9_-]*$ ]]; then
      return 0
    fi
    ((attempt++)) || true
  done

  err "Invalid username after ${max_attempts} attempts"
}

sanitize_ipv4_input() {
  local raw="$1"
  raw="${raw//$'\r'/}"
  raw="${raw//[[:space:]]/}"
  printf '%s' "${raw}"
}

# The previous check accepted 999.999.999.999. ufw may install that rule, after
# which RDP is open to an address that cannot exist.
valid_ipv4() {
  local ip="$1"
  local octet=""

  [[ "${ip}" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
  for octet in "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}" "${BASH_REMATCH[4]}"; do
    ((10#${octet} <= 255)) || return 1
  done
}

# OpenSSH 10.2 prints "port"; OpenSSH 10.5 prints "Port". Match both.
parse_sshd_port() {
  tr '[:upper:]' '[:lower:]' | awk '/^port[[:space:]]/{print $2; exit}'
}

# An incoming ALLOW/LIMIT from Anywhere keeps this SSH session reachable.
# DENY, OUT, a v6-only line, or a rule restricted to some other source IP does not:
# treating those as "already open" and then enabling UFW drops the current login.
ufw_has_open_ssh_rule() {
  local ssh_port="$1"
  grep -qE "^[[:space:]]*\[[[:space:]]*[0-9]+\][[:space:]]+${ssh_port}/tcp[[:space:]]+(ALLOW|LIMIT)[[:space:]]+IN[[:space:]]+Anywhere([[:space:]]|$)"
}

ensure_ssh_ufw_rule() {
  local ssh_port="${SSH_PORT:-}"
  local sshd_bin=""
  local -a connection=()

  if [[ -z "${ssh_port}" && -n "${SSH_CONNECTION:-}" ]]; then
    IFS=' ' read -r -a connection <<< "${SSH_CONNECTION}"
    ssh_port="${connection[3]:-}"
  fi

  if [[ -z "${ssh_port}" ]]; then
    if command -v sshd > /dev/null 2>&1; then
      sshd_bin="$(command -v sshd)"
    elif [[ -x /usr/sbin/sshd ]]; then
      sshd_bin="/usr/sbin/sshd"
    fi
    if [[ -n "${sshd_bin}" ]]; then
      ssh_port="$({ ${SUDO} "${sshd_bin}" -T 2> /dev/null || true; } | parse_sshd_port)"
    fi
  fi

  # Strip padding and bound the decimal length before Bash arithmetic can wrap.
  ssh_port="${ssh_port#"${ssh_port%%[!0]*}"}"
  if ! [[ "${ssh_port}" =~ ^[1-9][0-9]{0,4}$ ]] || ((ssh_port > 65535)); then
    err "Could not safely determine the SSH port; set it via SSH_PORT"
  fi
  [[ "${ssh_port}" != "${RDP_PORT}" ]] || err "SSH and RDP cannot share port ${RDP_PORT}/tcp"

  # shellcheck disable=SC2310 # predicate; its return code is handled by this conditional
  if ! ${SUDO} ufw status numbered 2> /dev/null | ufw_has_open_ssh_rule "${ssh_port}"; then
    ${SUDO} ufw allow "${ssh_port}/tcp"
    ok "UFW rule added for SSH port ${ssh_port}/tcp"
  else
    info "UFW rule for SSH port ${ssh_port}/tcp already exists"
  fi
}

ensure_sudo_user() {
  local user_home=""

  if id "${NEW_USER}" &> /dev/null; then
    local uid
    uid="$(id -u "${NEW_USER}")"
    ((uid >= 1000 && uid != 65534)) || err "Refusing to grant sudo to system account ${NEW_USER}"
    warn "User ${NEW_USER} already exists — skipping creation"
  else
    ${SUDO} adduser --gecos "" --disabled-password "${NEW_USER}"
    ${SUDO} passwd "${NEW_USER}"
    ok "User ${NEW_USER} created"
  fi

  user_home="$(getent passwd "${NEW_USER}" | cut -d: -f6)"
  if [[ "${user_home}" != /* ]] || ! ${SUDO} runuser -u "${NEW_USER}" -- test -w "${user_home}"; then
    err "No writable home directory for ${NEW_USER}"
  fi
  ${SUDO} usermod -aG sudo "${NEW_USER}"
  NEW_USER_HOME="${user_home}"
}

prompt_rdp_source_ip() {
  local raw=""

  echo ""
  info "Optional: restrict RDP access to a single source IP (recommended)."
  info "Enter trusted IPv4 (example: 203.0.113.10) or leave empty for open access:"
  read_tty raw
  RDP_SOURCE_IP="$(sanitize_ipv4_input "${raw}")"
}

# UFW's saved tuples include both address families and expanded application
# ports even when inactive. Adding a narrow allow never revokes an older grant.
rdp_conflicts() {
  awk -v trusted="$1" -v port="${RDP_PORT}" '
    /^### tuple ### / && $4 ~ /^(allow|limit)(_|$)/ && ($5 == "tcp" || $5 == "any") {
      direction = ($10 ~ /^(in|out)(_|$)/ ? $10 : $12)
      if (direction !~ /^in(_|$)/ || $9 == trusted || $9 == trusted "/32") next
      n = split($6, ports, ",")
      for (i = 1; i <= n; i++) {
        split(ports[i], bounds, ":")
        if (ports[i] == "any" || ports[i] == port || (bounds[1] <= port && port <= bounds[2])) print $6
      }
    }'
}

check_rdp_restriction() {
  local conflicts
  # shellcheck disable=SC2310 # pipefail also rejects unreadable rules
  conflicts="$(${SUDO} cat /etc/ufw/user.rules /etc/ufw/user6.rules | rdp_conflicts "$1")" \
    || err "Cannot inspect saved UFW rules"
  [[ -z "${conflicts}" ]] || err "An existing UFW rule also allows RDP. Review 'ufw show added' before restricting access to $1."
}

configure_gnome_session() {
  local user_home="${NEW_USER_HOME:-$(getent passwd "${NEW_USER}" | cut -d: -f6)}"

  printf '%s\n' 'gnome-session' | ${SUDO} runuser -u "${NEW_USER}" -- tee "${user_home}/.xsession" > /dev/null
  ${SUDO} runuser -u "${NEW_USER}" -- tee "${user_home}/.xsessionrc" > /dev/null << 'EOF'
export XAUTHORITY=${HOME}/.Xauthority
export GNOME_SHELL_SESSION_MODE=ubuntu
export XDG_CONFIG_DIRS=/etc/xdg/xdg-ubuntu:/etc/xdg
export XDG_CURRENT_DESKTOP=ubuntu:GNOME
EOF
}

disable_root_xrdp_login() {
  if [[ -f "${PAM_XRDP_SESMAN}" ]] && grep -qxF "${PAM_ROOT_DENY}" "${PAM_XRDP_SESMAN}"; then
    warn "Root xrdp login already disabled in ${PAM_XRDP_SESMAN}"
    return 0
  fi
  echo "${PAM_ROOT_DENY}" | ${SUDO} tee -a "${PAM_XRDP_SESMAN}" > /dev/null
}

# =============================================================================
# MAIN
# =============================================================================

main() {
  setup_sudo
  require_ubuntu
  require_tty

  export DEBIAN_FRONTEND=noninteractive
  export APT_LISTCHANGES_FRONTEND=none
  export NEEDRESTART_MODE=a

  # --- Step 1: system update ---
  info "Updating system packages..."
  wait_for_dpkg_lock
  ${SUDO} apt-get update
  wait_for_dpkg_lock
  ${SUDO} apt-get upgrade -y
  ok "System updated"

  # --- Step 2: firewall before xrdp can start ---
  info "Configuring UFW (RDP port ${RDP_PORT}/tcp)..."
  wait_for_dpkg_lock
  ${SUDO} apt-get install -y ufw
  prompt_rdp_source_ip
  if [[ -n "${RDP_SOURCE_IP:-}" ]]; then
    # shellcheck disable=SC2310 # predicate; its return code is handled by this conditional
    if ! valid_ipv4 "${RDP_SOURCE_IP}"; then
      err "Invalid IPv4 address for RDP restriction: ${RDP_SOURCE_IP}"
    fi
    check_rdp_restriction "${RDP_SOURCE_IP}"
  fi
  ensure_ssh_ufw_rule
  if [[ -n "${RDP_SOURCE_IP}" ]]; then
    ${SUDO} ufw allow from "${RDP_SOURCE_IP}" to any port "${RDP_PORT}" proto tcp
    ok "UFW rule added: ${RDP_SOURCE_IP} -> ${RDP_PORT}/tcp"
  else
    ${SUDO} ufw allow "${RDP_PORT}/tcp"
    warn "RDP is open to all sources on ${RDP_PORT}/tcp"
  fi
  printf '%s\n' "⚠️ RISK: a wrong SSH rule can lock out remote access. Rollback: use an active SSH session or the provider's console and run sudo ufw disable." >&2
  ${SUDO} ufw --force enable
  ok "UFW enabled before xrdp installation"

  # --- Step 3: desktop and xrdp ---
  info "Installing GNOME desktop and xrdp..."
  wait_for_dpkg_lock
  ${SUDO} apt-get install -y ubuntu-gnome-desktop xrdp
  ${SUDO} adduser xrdp ssl-cert
  ok "GNOME and xrdp installed"

  # --- Step 4: sudo user ---
  prompt_new_user
  info "Configuring user ${NEW_USER}..."
  ensure_sudo_user
  configure_gnome_session
  ok "User ${NEW_USER} configured with GNOME session"

  # --- Step 5: security ---
  disable_root_xrdp_login
  ok "Root xrdp login disabled"

  # --- Step 6: start xrdp only after firewall and security configuration ---
  ${SUDO} systemctl enable xrdp
  printf '%s\n' "⚠️ RISK: restarting xrdp drops active RDP sessions. Rollback: connect via SSH and run sudo systemctl start xrdp." >&2
  ${SUDO} systemctl restart xrdp
  ${SUDO} systemctl is-active --quiet xrdp || err "xrdp failed to start"
  ok "xrdp enabled and active — connect via RDP port ${RDP_PORT}"
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
  main "$@"
fi
