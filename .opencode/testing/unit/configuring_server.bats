#!/usr/bin/env bats
# Unit tests for server-scripts/configuring_server.sh.
#
# Only the deterministic, non-mutating functions are unit-tested here. Everything that
# reconfigures sshd/UFW/Fail2Ban or removes users is covered by the Docker scenario suite
# (.opencode/testing/own-script/) instead — see test/README.md.

bats_require_minimum_version 1.5.0

setup() {
  load 'helper'
  source_script server-scripts/configuring_server.sh
}

# --- UI helpers -------------------------------------------------------------

@test "info/ok/warn/sep write to stderr, never stdout" {
  for fn in info ok warn; do
    run --separate-stderr bash -c "source '${REPO_ROOT}/server-scripts/configuring_server.sh'; ${fn} marker"
    assert_success
    assert_output ""
    [[ "${stderr}" == *marker* ]]
  done
  run --separate-stderr bash -c "source '${REPO_ROOT}/server-scripts/configuring_server.sh'; sep"
  assert_success
  assert_output ""
}

@test "err writes to stderr and exits 1 without continuing" {
  run --separate-stderr bash -c "source '${REPO_ROOT}/server-scripts/configuring_server.sh'; err fatal; echo NOT_REACHED"
  assert_failure 1
  refute_output --partial "NOT_REACHED"
  [[ "${stderr}" == *fatal* ]]
}

@test "sum_line/sum_item/sum_cmd/sum_note render their argument on stdout" {
  run sum_line "updated"
  assert_success
  assert_output --partial "updated"

  run sum_item "SSH" "publickey only"
  assert_success
  assert_output --partial "SSH"
  assert_output --partial "publickey only"

  run sum_cmd "ssh -p 2244 user@host"
  assert_success
  assert_output --partial "ssh -p 2244"

  run sum_note "do not close"
  assert_success
  assert_output --partial "do not close"
}

@test "usage documents the supported flags" {
  run usage
  assert_success
  assert_output --partial "--user"
  assert_output --partial "--password-file"
}

# --- Username handling ------------------------------------------------------

@test "sanitize_username_input strips CR, LF and BOM" {
  run sanitize_username_input $'admin\r\n'
  assert_success
  assert_output "admin"
}

@test "sanitize_username_input lowercases and drops disallowed characters" {
  run sanitize_username_input 'Ad!!min$42'
  assert_success
  assert_output "admin42"
}

@test "sanitize_username_input keeps underscore and hyphen" {
  run sanitize_username_input 'my_user-1'
  assert_success
  assert_output "my_user-1"
}

@test "is_reserved_username rejects root and accepts anything else" {
  run is_reserved_username root
  assert_success
  run is_reserved_username admin
  assert_failure
}

# --- Password handling ------------------------------------------------------

@test "validate_password_strength accepts a compliant password" {
  run validate_password_strength 'Str0ngP@ssword!1'
  assert_success
}

@test "validate_password_strength rejects each missing character class" {
  run validate_password_strength 'Sh0rt!'          # under 12 chars
  assert_failure
  run validate_password_strength 'alllowercase1!'  # no uppercase
  assert_failure
  run validate_password_strength 'ALLUPPERCASE1!'  # no lowercase
  assert_failure
  run validate_password_strength 'NoDigitsHere!!'  # no digit
  assert_failure
  run validate_password_strength 'NoSpecials1234'  # no special
  assert_failure
}

@test "generate_secure_password returns a password that passes its own validator" {
  run generate_secure_password
  assert_success
  [[ ${#output} -ge 12 ]]
  validate_password_strength "${output}"
}

@test "generate_secure_password falls back to /dev/urandom without openssl" {
  run bash -c "
    source '${REPO_ROOT}/server-scripts/configuring_server.sh'
    command() { [[ \"\$2\" == openssl ]] && return 1; builtin command \"\$@\"; }
    generate_secure_password
  "
  assert_success
  [[ ${#output} -ge 12 ]]
}

# --- SSH key handling -------------------------------------------------------

@test "sanitize_ssh_pubkey_line trims surrounding whitespace" {
  run sanitize_ssh_pubkey_line '   ssh-ed25519 AAAAC3Nz key@host   '
  assert_success
  assert_output "ssh-ed25519 AAAAC3Nz key@host"
}

@test "sanitize_ssh_pubkey_line removes CR and BOM" {
  run sanitize_ssh_pubkey_line $'﻿ssh-ed25519 AAAAC3Nz\r'
  assert_success
  assert_output "ssh-ed25519 AAAAC3Nz"
}

@test "sanitize_ssh_pubkey_line normalises inner spacing between type and key" {
  run sanitize_ssh_pubkey_line 'ssh-ed25519    AAAAC3Nz comment here'
  assert_success
  assert_output "ssh-ed25519 AAAAC3Nz comment here"
}

@test "looks_like_file_path recognises path-like input" {
  for candidate in '~' '~/keys/id.pub' '/etc/ssh/key.pub' './key.pub'; do
    run looks_like_file_path "${candidate}"
    assert_success
  done
}

@test "looks_like_file_path rejects a pasted key line" {
  run looks_like_file_path 'ssh-ed25519 AAAAC3Nz key@host'
  assert_failure
}

@test "expand_sshkey_path expands a bare tilde to HOME" {
  HOME=/home/tester run expand_sshkey_path '~'
  assert_success
  assert_output "/home/tester"
}

@test "expand_sshkey_path expands a tilde prefix" {
  HOME=/home/tester run expand_sshkey_path '~/.ssh/id_ed25519.pub'
  assert_success
  assert_output "/home/tester/.ssh/id_ed25519.pub"
}

@test "expand_sshkey_path leaves an absolute path untouched" {
  run expand_sshkey_path '/etc/ssh/id.pub'
  assert_success
  assert_output "/etc/ssh/id.pub"
}

@test "sshkey_file_valid accepts a real public key and rejects garbage" {
  local tmp
  tmp="$(mktemp -d)"
  ssh-keygen -q -t ed25519 -N '' -C key@host -f "${tmp}/id" < /dev/null
  printf 'not a key at all\n' > "${tmp}/junk"

  run sshkey_file_valid "${tmp}/id.pub"
  assert_success
  run sshkey_file_valid "${tmp}/junk"
  assert_failure

  rm -rf "${tmp}"
}

# --- Network / systemd probes (external commands mocked) --------------------

@test "IPv6 preference replaces IPv4-first rules and preserves unrelated policy" {
  local policy="${BATS_TEST_TMPDIR}/gai.conf"
  printf '# retained comment\n  precedence ::ffff:0:0/96 100\nprecedence ::/0 5\nlabel fc00::/7 6\nscopev4 ::ffff:169.254.0.0/112 2\n' > "${policy}"
  run render_ipv6_preference "${policy}"
  assert_success
  assert_output --partial '# retained comment'
  assert_output --partial 'label fc00::/7 6'
  assert_output --partial 'scopev4 ::ffff:169.254.0.0/112 2'
  assert_output --partial 'precedence ::/0 40'
  assert_output --partial 'precedence ::ffff:0:0/96 10'
  refute_output --partial 'precedence ::ffff:0:0/96 100'
  refute_output --partial 'precedence ::/0 5'
  printf '%s\n' "${output}" > "${policy}"
  local first="${output}"
  run render_ipv6_preference "${policy}"
  assert_success
  assert_output "${first}"
}

@test "ss_listening_on_ipv6_port accepts wildcard and specific IPv6 listeners" {
  ss() {
    [[ "$1" == -6 ]] || return 1
    printf 'LISTEN 0 128 *:2244 *:*\nLISTEN 0 128 [2001:db8::1]:2255 [::]:*\n'
  }
  run ss_listening_on_ipv6_port 2244
  assert_success
  run ss_listening_on_ipv6_port 2255
  assert_success
  run ss_listening_on_ipv6_port 22
  assert_failure
}

@test "detect_server_ip prefers the server address from SSH_CONNECTION" {
  SSH_CONNECTION="203.0.113.5 51000 198.51.100.7 22" run detect_server_ip
  assert_success
  assert_output "198.51.100.7"
}

@test "detect_server_ip keeps an IPv6 address from SSH_CONNECTION" {
  SSH_CONNECTION="2001:db8::5 51000 2001:db8::7 22" run detect_server_ip
  assert_success
  assert_output "2001:db8::7"
}

@test "format_ssh_host brackets IPv6 and leaves IPv4 untouched" {
  run format_ssh_host "2001:db8::7"
  assert_success
  assert_output "[2001:db8::7]"

  run format_ssh_host "198.51.100.7"
  assert_success
  assert_output "198.51.100.7"

  run format_ssh_host "<your-server-ip>"
  assert_success
  assert_output "<your-server-ip>"
}

@test "detect_server_ip skips a leading IPv6 hostname address when an IPv4 follows" {
  run bash -c "
    source '${REPO_ROOT}/server-scripts/configuring_server.sh'
    unset SSH_CONNECTION
    command() { [[ \"\$2\" == ip ]] && return 1; builtin command \"\$@\"; }
    hostname() { [[ \"\$1\" == -I ]] && { printf '2001:db8::1 198.51.100.9\n'; return 0; }; return 1; }
    detect_server_ip
  "
  assert_success
  assert_output "198.51.100.9"
}

@test "restore_autorevert_snapshot leaves live SSH config when the snapshot is unusable" {
  local root="${BATS_TEST_TMPDIR}/bad-snap"
  mkdir -p "${root}/etc/ssh"
  printf 'LIVE\n' > "${root}/etc/ssh/sshd_config"
  printf 'not a tar\n' > "${root}/bad.tar"

  run restore_autorevert_snapshot "${root}/bad.tar" "${root}/etc/ssh" "${root}/etc/ufw" "${root}/etc/default/ufw"
  assert_failure
  [[ "$(< "${root}/etc/ssh/sshd_config")" == "LIVE" ]]
  [[ ! -e ${root}/etc/ssh.autorevert-old.* ]]
}

@test "restore_autorevert_snapshot refuses a snapshot with no sshd_config" {
  local root="${BATS_TEST_TMPDIR}/empty-snap"
  local stage="${BATS_TEST_TMPDIR}/empty-stage"
  mkdir -p "${root}/etc/ssh" "${stage}/ssh"
  printf 'LIVE\n' > "${root}/etc/ssh/sshd_config"
  printf 'other\n' > "${stage}/ssh/other"
  tar -C "${stage}" -cf "${root}/incomplete.tar" ssh

  run restore_autorevert_snapshot "${root}/incomplete.tar" "${root}/etc/ssh" "${root}/etc/ufw" "${root}/etc/default/ufw"
  assert_failure
  [[ "$(< "${root}/etc/ssh/sshd_config")" == "LIVE" ]]
}

@test "restore_autorevert_snapshot replaces SSH only after the snapshot extracts" {
  local root="${BATS_TEST_TMPDIR}/good-snap"
  local stage="${BATS_TEST_TMPDIR}/good-stage"
  mkdir -p "${root}/etc/ssh" "${stage}/ssh" "${stage}/default"
  printf 'OLD\n' > "${root}/etc/ssh/sshd_config"
  printf 'RESTORED\n' > "${stage}/ssh/sshd_config"
  printf 'hostkey\n' > "${stage}/ssh/ssh_host_ed25519_key"
  printf 'ENABLED=yes\n' > "${stage}/default/ufw"
  tar -C "${stage}" -cf "${root}/good.tar" ssh default/ufw

  run restore_autorevert_snapshot "${root}/good.tar" "${root}/etc/ssh" "${root}/etc/ufw" "${root}/etc/default/ufw"
  assert_success
  [[ "$(< "${root}/etc/ssh/sshd_config")" == "RESTORED" ]]
  [[ "$(< "${root}/etc/ssh/ssh_host_ed25519_key")" == "hostkey" ]]
  [[ "$(< "${root}/etc/default/ufw")" == "ENABLED=yes" ]]
  [[ ! -e ${root}/etc/ssh.autorevert-old.* ]]
}

@test "generated auto-revert helper passes bash -n" {
  local script="${BATS_TEST_TMPDIR}/hardening-autorevert"
  print_hardening_autorevert_script 10 enabled disabled > "${script}"
  run bash -n "${script}"
  assert_success
  grep -q 'restore_autorevert_snapshot' "${script}"
  # The old helper deleted /etc/ssh before proving the archive could be extracted.
  run grep -F 'rm -rf /etc/ssh' "${script}"
  assert_failure
}

@test "auto-revert distinguishes restored SSH from a failed firewall restore" {
  local root="${BATS_TEST_TMPDIR}" stage="${BATS_TEST_TMPDIR}/stage"
  mkdir -p "${stage}/ssh" "${stage}/ufw" "${root}/live/ssh"
  printf 'restored\n' > "${stage}/ssh/sshd_config"
  printf 'rules\n' > "${stage}/ufw/user.rules"
  printf 'not a directory\n' > "${root}/live/ufw"
  tar -C "${stage}" -cf "${root}/snapshot" ssh ufw
  run restore_autorevert_snapshot "${root}/snapshot" "${root}/live/ssh" "${root}/live/ufw" "${root}/live/default/ufw"
  assert_failure 2
  assert_equal "$(< "${root}/live/ssh/sshd_config")" restored
}

@test "rollback cannot use an interrupted copy as the original configuration" {
  local file="${BATS_TEST_TMPDIR}/original" backup=""
  ROLLBACK_ID=test
  printf 'complete\n' > "${file}"
  cp() { printf 'partial\n' > "${!#}"; return 1; }
  backup_for_rollback "${file}" backup && return 1
  assert_equal "${backup}" ""
  assert_equal "$(< "${file}")" complete
  [[ ! -e "${file}.bak_test" ]]
}

@test "an interrupted restore preserves both the recovery file and the live file" {
  local backup="${BATS_TEST_TMPDIR}/backup" live="${BATS_TEST_TMPDIR}/live"
  printf 'original\n' > "${backup}"
  printf 'current\n' > "${live}"
  chmod 440 "${backup}"
  cp() { printf 'partial\n' > "${!#}"; return 1; }
  run restore_rollback_file "${backup}" "${live}"
  assert_failure
  assert_equal "$(< "${backup}")" original
  assert_equal "$(< "${live}")" current
  ! compgen -G "${live}.restore.*"
  unset -f cp
  run restore_rollback_file "${backup}" "${live}"
  assert_success
  assert_equal "$(< "${live}")" original
  assert_equal "$(stat -c %a "${live}")" 440
}

@test "hardening-confirm does not report success unless the timer is disarmed" {
  local bin="${BATS_TEST_TMPDIR}/confirm-bin"
  local script="${BATS_TEST_TMPDIR}/hardening-confirm"
  local calls="${BATS_TEST_TMPDIR}/systemctl-calls"
  mkdir -p "${bin}"

  cat > "${bin}/id" << 'EOF'
#!/usr/bin/env bash
[[ "$1" == "-u" ]] || exit 1
printf '%s\n' "${FAKE_UID:?}"
EOF
  cat > "${bin}/systemctl" << EOF
#!/usr/bin/env bash
printf '%s\\n' "\$*" >> '${calls}'
if [[ "\$1" == "disable" ]]; then
  exit "\${SYSTEMCTL_DISABLE_RC:-0}"
fi
if [[ "\$1" == "is-active" ]]; then
  exit "\${SYSTEMCTL_ACTIVE_RC:-3}"
fi
exit 0
EOF
  chmod 755 "${bin}/id" "${bin}/systemctl"
  print_hardening_confirm_script > "${script}"
  chmod 755 "${script}"

  FAKE_UID=1000 PATH="${bin}:${PATH}" run "${script}"
  assert_failure
  refute_output --partial "Hardening confirmed"
  [[ ! -s "${calls}" ]]

  : > "${calls}"
  FAKE_UID=0 SYSTEMCTL_DISABLE_RC=1 PATH="${bin}:${PATH}" run "${script}"
  assert_failure
  refute_output --partial "Hardening confirmed"

  : > "${calls}"
  FAKE_UID=0 SYSTEMCTL_DISABLE_RC=0 SYSTEMCTL_ACTIVE_RC=0 PATH="${bin}:${PATH}" run "${script}"
  assert_failure
  refute_output --partial "Hardening confirmed"
  refute_output --partial "${AUTOREVERT_SNAPSHOT}"
}

@test "detect_server_ip falls back to a placeholder when nothing resolves" {
  run bash -c "
    source '${REPO_ROOT}/server-scripts/configuring_server.sh'
    unset SSH_CONNECTION
    command() { [[ \"\$2\" == ip || \"\$2\" == hostname ]] && return 1; builtin command \"\$@\"; }
    detect_server_ip
  "
  assert_success
  assert_output "<your-server-ip>"
}

@test "unit_exists reports on systemctl's verdict" {
  run bash -c "
    source '${REPO_ROOT}/server-scripts/configuring_server.sh'
    systemctl() { return 0; }
    unit_exists ssh.service
  "
  assert_success

  run bash -c "
    source '${REPO_ROOT}/server-scripts/configuring_server.sh'
    systemctl() { return 1; }
    unit_exists nope.service
  "
  assert_failure
}

@test "ss_listening_on_port matches only the exact port" {
  run bash -c "
    source '${REPO_ROOT}/server-scripts/configuring_server.sh'
    ss() { printf 'LISTEN 0 128 0.0.0.0:2244 0.0.0.0:*\n'; }
    ss_listening_on_port 2244
  "
  assert_success

  run bash -c "
    source '${REPO_ROOT}/server-scripts/configuring_server.sh'
    ss() { printf 'LISTEN 0 128 0.0.0.0:2244 0.0.0.0:*\n'; }
    ss_listening_on_port 22
  "
  assert_failure
}

@test "port_in_use delegates to ss_listening_on_port" {
  run bash -c "
    source '${REPO_ROOT}/server-scripts/configuring_server.sh'
    ss_listening_on_port() { [[ \"\$1\" == 2244 ]]; }
    port_in_use 2244
  "
  assert_success
}

# --- Argument parsing -------------------------------------------------------

@test "parse_cli_args rejects an invalid port" {
  run bash -c "source '${REPO_ROOT}/server-scripts/configuring_server.sh'; parse_cli_args 99999"
  assert_failure 1
}

@test "parse_cli_args rejects overflowing SSH ports before arithmetic" {
  run bash -c "source '${REPO_ROOT}/server-scripts/configuring_server.sh'; parse_cli_args 18446744073709551624"
  assert_failure 1
}

@test "confirm window rejects overflow and accepts padded decimal minutes" {
  run parse_cli_args --confirm-window 18446744073709551621
  assert_failure 1
  parse_cli_args --confirm-window 000008
  assert_equal "${CONFIRM_WINDOW_MIN}" 8
}

@test "password input cannot contain additional chpasswd records" {
  run parse_cli_args --password $'first\nsecond:value'
  assert_failure 1
  refute_output --partial 'second:value'
}

@test "summary preserves literal backslashes in credentials" {
  run sum_cmd 'Password: a\cb\n'
  assert_output --partial 'Password: a\cb\n'
}

@test "history cleanup skips links and missing accounts" {
  local home="${BATS_TEST_TMPDIR}"
  getent() {
    [[ "$2" == fixture ]] || return 2
    printf 'fixture:x:1000:1000::%s:/bin/bash\n' "${home}"
  }
  printf 'preserved\n' > "${home}/document"
  ln -s document "${home}/.bash_history"
  run clear_history_file_for_user fixture
  assert_success
  assert_equal "$(< "${home}/document")" preserved
  run clear_history_file_for_user missing
  assert_success
}

@test "SSH key verification ignores comments and compares complete key fields" {
  local keys=$'# ssh-ed25519 AAAA\nssh-ed25519 AAAAB other ssh-rsa comment'
  run merge_authorized_keys 'ssh-ed25519 AAAA' < <(printf '%s' "${keys}")
  assert_success
  assert_output "${keys}"$'\nssh-ed25519 AAAA'
  run merge_authorized_keys 'ssh-ed25519 AAAA updated' <<< $'ssh-ed25519 AAAA original\ncommand="echo hi" ssh-rsa BBBB'
  assert_success
  assert_line 'ssh-ed25519 AAAA original'
  refute_output --partial 'updated'
  refute_output --partial 'BBBB'
}

@test "SSH key installation never appends an unrestricted copy of a restricted key" {
  run merge_authorized_keys 'ssh-ed25519 AAAA updated' <<< 'restrict,command="echo hi" ssh-ed25519 AAAA original'
  assert_failure 1
  assert_output --partial 'already has options'
  refute_output --partial 'updated'
}

@test "SSH LIMIT must be incoming and unrestricted in both families" {
  ufw() { printf '%s\n' "${fixture}"; }
  fixture=$'[ 1] 2244/tcp LIMIT OUT Anywhere\n[ 2] 2244/tcp (v6) LIMIT IN Anywhere (v6)'
  run ufw_limit_rule_present 2244/tcp
  assert_failure
  fixture=$'[ 1] 2244/tcp LIMIT IN Anywhere\n[ 2] 2244/tcp (v6) LIMIT IN 2001:db8::1'
  run ufw_limit_rule_present 2244/tcp
  assert_failure
  fixture=$'[ 1] 2244/tcp LIMIT IN Anywhere # SSH\n[ 2] 2244/tcp (v6) LIMIT IN Anywhere (v6)'
  run ufw_limit_rule_present 2244/tcp
  assert_success
}

@test "parse_cli_args treats a zero-padded port as decimal" {
  run bash -c "source '${REPO_ROOT}/server-scripts/configuring_server.sh'; parse_cli_args 010; printf '%s' \"\${SSH_PORT}\""
  assert_success
  assert_output "10"

  run bash -c "source '${REPO_ROOT}/server-scripts/configuring_server.sh'; parse_cli_args 08; printf '%s' \"\${SSH_PORT}\""
  assert_success
  assert_output "8"

  run bash -c "source '${REPO_ROOT}/server-scripts/configuring_server.sh'; parse_cli_args 0000000000000065535; printf '%s' \"\${SSH_PORT}\""
  assert_success
  assert_output "65535"

  run bash -c "source '${REPO_ROOT}/server-scripts/configuring_server.sh'; parse_cli_args 00"
  assert_failure 1
}

@test "rearm_lockout_autorevert restarts an elapsed timer" {
  local timer="${BATS_TEST_TMPDIR}/timer"
  local snapshot="${BATS_TEST_TMPDIR}/snapshot"
  : > "${timer}"
  : > "${snapshot}"

  run bash -c "
    source '${REPO_ROOT}/server-scripts/configuring_server.sh'
    ROLLBACK_AUTOREVERT_INSTALLED=true
    restarted=false
    systemctl() {
      if [[ \"\$1\" == restart && \"\$2\" == hardening-autorevert.timer ]]; then
        restarted=true
        return 0
      fi
      return 1
    }
    rearm_lockout_autorevert '${timer}' '${snapshot}'
    [[ \"\${restarted}\" == true ]]
  "
  assert_success
}

@test "rearm_lockout_autorevert refuses to continue after the timer has fired" {
  run --separate-stderr bash -c "
    source '${REPO_ROOT}/server-scripts/configuring_server.sh'
    ROLLBACK_AUTOREVERT_INSTALLED=true
    rearm_lockout_autorevert '${BATS_TEST_TMPDIR}/missing-timer' '${BATS_TEST_TMPDIR}/missing-snapshot'
    echo STILL_RUNNING
  "
  assert_failure 1
  refute_output --partial "STILL_RUNNING"
  [[ "${stderr}" == *"already fired"* ]]
}

@test "rearm_lockout_autorevert warns instead of aborting after success" {
  run --separate-stderr bash -c "
    source '${REPO_ROOT}/server-scripts/configuring_server.sh'
    ROLLBACK_AUTOREVERT_INSTALLED=true
    SCRIPT_SUCCEEDED=true
    rearm_lockout_autorevert '${BATS_TEST_TMPDIR}/missing-timer' '${BATS_TEST_TMPDIR}/missing-snapshot'
    printf '%s' \"\${ROLLBACK_AUTOREVERT_INSTALLED}\"
  "
  assert_success
  assert_output "false"
  [[ "${stderr}" == *"already fired"* ]]
}

@test "rearm_lockout_autorevert does nothing when auto-revert was not armed" {
  run bash -c "
    source '${REPO_ROOT}/server-scripts/configuring_server.sh'
    ROLLBACK_AUTOREVERT_INSTALLED=false
    systemctl() { echo CALLED; return 1; }
    rearm_lockout_autorevert
  "
  assert_success
  assert_output ""
}

@test "parse_cli_args rejects --user root" {
  run bash -c "source '${REPO_ROOT}/server-scripts/configuring_server.sh'; parse_cli_args --user root"
  assert_failure 1
}

@test "parse_cli_args rejects an unknown flag" {
  run bash -c "source '${REPO_ROOT}/server-scripts/configuring_server.sh'; parse_cli_args --nope"
  assert_failure 1
}

@test "parse_cli_args rejects a missing --password-file" {
  run bash -c "source '${REPO_ROOT}/server-scripts/configuring_server.sh'; parse_cli_args --password-file /nonexistent/pw"
  assert_failure 1
}

@test "parse_cli_args accepts a --confirm-window inside the allowed range" {
  run bash -c "source '${REPO_ROOT}/server-scripts/configuring_server.sh'; parse_cli_args --confirm-window 10; echo \"\${CONFIRM_WINDOW_MIN}\""
  assert_success
  assert_output "10"
}

@test "parse_cli_args leaves the auto-revert disabled by default" {
  run bash -c "source '${REPO_ROOT}/server-scripts/configuring_server.sh'; parse_cli_args 2255; echo \"\${CONFIRM_WINDOW_MIN}\""
  assert_success
  assert_output "0"
}

@test "parse_cli_args rejects a --confirm-window below the minimum" {
  run bash -c "source '${REPO_ROOT}/server-scripts/configuring_server.sh'; parse_cli_args --confirm-window 1"
  assert_failure 1
}

@test "parse_cli_args rejects a --confirm-window above the maximum" {
  run bash -c "source '${REPO_ROOT}/server-scripts/configuring_server.sh'; parse_cli_args --confirm-window 2000"
  assert_failure 1
}

@test "parse_cli_args rejects a non-numeric --confirm-window" {
  run bash -c "source '${REPO_ROOT}/server-scripts/configuring_server.sh'; parse_cli_args --confirm-window soon"
  assert_failure 1
}

# --- UFW rule ownership -----------------------------------------------------

@test "ufw_rule_is_ours claims LIMIT rules left on another port" {
  run ufw_rule_is_ours 2244/tcp LIMIT 2255
  assert_success
}

@test "ufw_rule_is_ours claims the blanket ALLOW on 22" {
  run ufw_rule_is_ours 22/tcp ALLOW 2244
  assert_success
}

@test "ufw_rule_is_ours disclaims an operator ALLOW rule" {
  for port in 80 443 8080; do
    run ufw_rule_is_ours "${port}/tcp" ALLOW 2244
    assert_failure
  done
}

@test "ufw_rule_is_ours never claims the port being configured" {
  run ufw_rule_is_ours 2244/tcp LIMIT 2244
  assert_failure
  run ufw_rule_is_ours 22/tcp ALLOW 22
  assert_failure
}

# Everything the old ([0-9]+)/tcp regex could not even see: these must reach the operator
# as a question, never be deleted unattended.
@test "ufw_rule_is_ours disclaims non-tcp, range and profile targets" {
  for target in 53/udp 8000:9000/tcp 8000:9000/udp "Nginx Full" OpenSSH 80; do
    run ufw_rule_is_ours "${target}" ALLOW 2244
    assert_failure
    run ufw_rule_is_ours "${target}" LIMIT 2244
    assert_failure
  done
}

# --- UFW status parsing -----------------------------------------------------

ufw_status_fixture() {
  cat << 'EOF'
Status: active

     To                         Action      From
     --                         ------      ----
[ 1] 2244/tcp                   LIMIT IN    Anywhere
[ 2] 80                         ALLOW IN    Anywhere
[ 3] Nginx Full                 ALLOW IN    Anywhere
[ 4] 53/udp                     ALLOW IN    Anywhere
[ 5] 8000:9000/tcp              ALLOW IN    Anywhere
[ 6] 5432/tcp                   ALLOW IN    10.0.0.0/8
[ 7] 25/tcp                     DENY IN     Anywhere
[ 8] 2244/tcp (v6)              LIMIT IN    Anywhere (v6)
EOF
}

@test "ufw_remaining_open_targets reports every shape except the configured port" {
  ufw() { ufw_status_fixture; }
  run ufw_remaining_open_targets 2244
  assert_success
  assert_output "53/udp,5432/tcp,80,8000:9000/tcp,Nginx Full"
}

@test "ufw_foreign_allow_targets skips source-restricted rules and the script's own" {
  ufw() { ufw_status_fixture; }
  run ufw_foreign_allow_targets 2244
  assert_success
  assert_output "53/udp,80,8000:9000/tcp,Nginx Full"
}

@test "sourcing the script does not execute main" {
  run bash -c "source '${REPO_ROOT}/server-scripts/configuring_server.sh' && echo SOURCED"
  assert_success
  assert_output "SOURCED"
}
