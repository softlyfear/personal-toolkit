# shellcheck shell=bash
# Shared by the two checksum-pinned installer suites.
set -euo pipefail

# Serve only the expected URL, from a copy readable by non-root installer tests.
presetup_workspace_download() {
  local name="$1" source_url
  # shellcheck disable=SC2154 # TARGET_FILES is the suite's installer/payload pair
  source_url="$(bash -c 'source "$1"; printf "%s" "${SOURCE_URL}"' -- "/work/repo/${TARGET_FILES[0]}")" || return 1
  [[ -n "${source_url}" ]] || return 1
  docker exec "${name}" install -m 644 "/opt/repo/${TARGET_FILES[1]}" /tmp/payload.sh || return 1
  docker exec -i "${name}" tee /usr/local/bin/wget > /dev/null << EOF || return 1
#!/usr/bin/env bash
set -euo pipefail
[[ \$# == 3 && \$1 == -qO && \$3 == "${source_url}" ]] || exit 2
cp /tmp/payload.sh "\$2"
EOF
  docker exec "${name}" chmod 755 /usr/local/bin/wget
}

run_installer() {
  local name="$1" log_file="$2"
  shift 2
  docker exec "${name}" install -m 755 "/opt/repo/${TARGET_FILES[0]}" /tmp/install.sh || return 125
  docker exec "$@" "${name}" bash /tmp/install.sh >> "${log_file}" 2>&1
}
