#!/usr/bin/env bash
# shellcheck disable=SC2016 # Assertions intentionally match literal shell fragments.
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT
FUNCTIONS="$WORK_DIR/functions.sh"

# Exercise the exact production filter preparation without requiring root or
# launching systemd-run.  The updater's regular output filter covers systems
# whose systemd is too old to provide this journal-level fallback.
awk '/^configured_debug_enabled\(\)/ {copy=1} /^state_file\(\)/ {copy=0} copy' \
  "$ROOT_DIR/job-runner.sh" > "$FUNCTIONS"
# shellcheck source=/dev/null
source "$FUNCTIONS"

systemd() { printf 'systemd %s\n' "${UU_TEST_SYSTEMD_VERSION:-253}"; }
UPDATE_CONFIG_FILE="$WORK_DIR/update.conf"
printf 'DEBUG="false"\n' > "$UPDATE_CONFIG_FILE"
unset DEBUG || true

prepare_systemd_log_filters
[[ ${#SYSTEMD_LOG_FILTER_ARGS[@]} -gt 0 ]]
[[ "${SYSTEMD_LOG_FILTER_ARGS[*]}" == *'starting task UPID:'* ]]
[[ "${SYSTEMD_LOG_FILTER_ARGS[*]}" == *'end task UPID:.*: OK$'* ]]
[[ "${SYSTEMD_LOG_FILTER_ARGS[*]}" != *'end task UPID:).*'* ]]
[[ "${SYSTEMD_LOG_FILTER_ARGS[*]}" == *'snapshot|delete snapshot'* ]]
[[ "${SYSTEMD_LOG_FILTER_ARGS[*]}" == *'starting|shutdown'* ]]
[[ "${SYSTEMD_LOG_FILTER_ARGS[*]}" == *'VM [0-9]+ started with PID'* ]]
[[ "${SYSTEMD_LOG_FILTER_ARGS[*]}" == *'^push_file([[:space:]]+[^[:space:]:]+)?$'* ]]
if [[ "${SYSTEMD_LOG_FILTER_ARGS[*]}" == *'push_file([[:space:]]|$).*'* ]]; then
  echo 'broad push_file filter could hide transfer errors' >&2
  exit 1
fi

# shellcheck disable=SC2034 # DEBUG is consumed by the sourced production function.
DEBUG=true
prepare_systemd_log_filters
[[ ${#SYSTEMD_LOG_FILTER_ARGS[@]} -eq 0 ]]

# shellcheck disable=SC2034 # DEBUG is consumed by the sourced production function.
DEBUG=false
UU_TEST_SYSTEMD_VERSION=252
prepare_systemd_log_filters
[[ ${#SYSTEMD_LOG_FILTER_ARGS[@]} -eq 0 ]]

# All job-start entrypoints must pass the prepared array, but newer output
# handling remains independent of this optional systemd property.
[[ "$(grep -F -c '"${SYSTEMD_LOG_FILTER_ARGS[@]}"' "$ROOT_DIR/job-runner.sh")" -ge 4 ]]

printf 'job runner Proxmox journal filter gating: PASS\n'
