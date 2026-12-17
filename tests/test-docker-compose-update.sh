#!/usr/bin/env bash
# shellcheck disable=SC1090,SC2034 # Production functions are sourced from extracted fixtures and consume these globals.
# Exercise the real update-extras.sh entry point with isolated Docker mocks.
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT
BIN_DIR="$WORK_DIR/bin"
LOCAL_DIR="$WORK_DIR/config"
PROJECT_ROOT="$WORK_DIR/compose projects"
CALLS="$WORK_DIR/calls"
OUTPUT="$WORK_DIR/output"
mkdir -p "$BIN_DIR" "$LOCAL_DIR" "$PROJECT_ROOT/alpha one" \
  "$PROJECT_ROOT/beta" "$PROJECT_ROOT/gamma"
touch "$PROJECT_ROOT/alpha one/docker-compose.yml" "$PROJECT_ROOT/alpha one/compose.yaml" \
  "$PROJECT_ROOT/beta/compose.yml" "$PROJECT_ROOT/gamma/docker-compose.yaml"

cat > "$BIN_DIR/docker" <<'MOCK'
#!/usr/bin/env bash
printf 'docker|%s|%s\n' "$PWD" "$*" >> "$CALLS"
if [[ "$*" == 'compose version' ]]; then
  case "${V2_VERSION_MODE:-good}" in
    good) printf 'Docker Compose version v2.30.0\n'; exit 0 ;;
    empty) exit 0 ;;
    *) printf 'compose plugin unavailable\n' >&2; exit "${V2_VERSION_RC:-23}" ;;
  esac
fi
case "$*" in
  'compose pull') step=pull ;;
  'compose up -d') step=up ;;
  'system prune -a -f'|'system prune -a --volumes -f')
    step=clean
    if [[ "${CLEAN_FAIL_ARGS:-}" == "$*" ]]; then exit "${FAIL_RC:-44}"; fi
    exit 0
    ;;
  *) printf 'unexpected docker invocation: %s\n' "$*" >&2; exit 97 ;;
esac
if [[ "${FAIL_STEP:-}" == "$step" && ( -z "${FAIL_PROJECT:-}" || "$PWD" == *"$FAIL_PROJECT"* ) ]]; then
  printf 'mock compose %s failure for %s\n' "$step" "$PWD" >&2
  exit "${FAIL_RC:-31}"
fi
exit 0
MOCK

cat > "$BIN_DIR/docker-compose" <<'MOCK'
#!/usr/bin/env bash
printf 'v1|%s|%s\n' "$PWD" "$*" >> "$CALLS"
if [[ "${1:-}" == version ]]; then
  case "${V1_VERSION_MODE:-good}" in
    good) printf 'docker-compose version 1.29.2, build fixture\n'; exit 0 ;;
    permission) printf '/usr/local/bin/docker-compose: Permission denied\n' >&2; exit 126 ;;
    *) printf 'legacy compose unavailable\n' >&2; exit "${V1_VERSION_RC:-19}" ;;
  esac
fi
step=$1
if [[ "${FAIL_STEP:-}" == "$step" && ( -z "${FAIL_PROJECT:-}" || "$PWD" == *"$FAIL_PROJECT"* ) ]]; then
  printf 'mock compose %s failure for %s\n' "$step" "$PWD" >&2
  exit "${FAIL_RC:-31}"
fi
exit 0
MOCK
chmod 750 "$BIN_DIR/docker" "$BIN_DIR/docker-compose"

write_config() {
  cat > "$LOCAL_DIR/update.conf" <<EOF
PIHOLE="false"
IOBROKER="false"
PTERODACTYL="false"
OCTOPRINT="false"
DOCKER_COMPOSE="$1"
COMPOSE_PATH="$PROJECT_ROOT"
INCLUDE_HELPER_SCRIPTS="false"
IN_HEADLESS_MODE="false"
EXIT_ON_ERROR="$2"
DEBUG="$3"
EOF
  if [[ ${4+x} ]]; then printf 'DOCKER_CLEANUP="%s"\n' "$4" >> "$LOCAL_DIR/update.conf"; fi
  if [[ ${5+x} ]]; then printf 'DOCKER_CLEANUP_VOLUMES="%s"\n' "$5" >> "$LOCAL_DIR/update.conf"; fi
}

run_extras() {
  local expected_rc="$1" rc=0
  shift
  : > "$CALLS"
  if env PATH="$BIN_DIR:/usr/bin:/bin" CALLS="$CALLS" LOCAL_FILES="$LOCAL_DIR" \
      UU_COMMUNITY_UPDATE_COMMAND=uu-no-community-update "$@" \
      bash "$ROOT_DIR/update-extras.sh" > "$OUTPUT" 2>&1; then
    rc=0
  else
    rc=$?
  fi
  [[ "$rc" -eq "$expected_rc" ]] || {
    cat "$OUTPUT" >&2
    printf 'update-extras rc=%s expected=%s\n' "$rc" "$expected_rc" >&2
    exit 1
  }
}

count_calls() { grep -c "^$1|" "$CALLS" || true; }
assert_no_deploy_calls() {
  ! grep -Eq '^(docker|v1)\|.*\|(pull|up|restart)( |$)|^docker\|.*\|compose (pull|up)' "$CALLS"
}
assert_no_clean_calls() { ! grep -Eq '^docker\|.*\|(container|system|image) prune' "$CALLS"; }

# Disabled configuration is a strict no-op: no version probe, deployment, or cleanup.
write_config false false false
run_extras 0 V2_VERSION_MODE=good V1_VERSION_MODE=good
[[ ! -s "$CALLS" ]]

# An empty project root is a clean no-op and does not trigger global pruning.
mkdir -p "$WORK_DIR/empty compose root"
write_config true false false
sed -i "s#COMPOSE_PATH=\".*\"#COMPOSE_PATH=\"$WORK_DIR/empty compose root\"#" "$LOCAL_DIR/update.conf"
run_extras 0 V2_VERSION_MODE=good V1_VERSION_MODE=good
[[ ! -s "$CALLS" ]]
grep -Fq 'No Docker Compose projects found' "$OUTPUT"

# v2 wins over v1, duplicate compose files produce one project run, and paths with
# whitespace remain intact. Cleaning happens once after every successful project.
write_config true false false
run_extras 0 V2_VERSION_MODE=good V1_VERSION_MODE=good
[[ "$(grep -c '^docker|.*|compose pull$' "$CALLS")" -eq 3 ]]
[[ "$(grep -c '^docker|.*|compose up -d$' "$CALLS")" -eq 3 ]]
[[ "$(grep -c '^v1|.*|pull$' "$CALLS" || true)" -eq 0 ]]
[[ "$(grep -c '^docker|.*|system prune -a -f$' "$CALLS")" -eq 1 ]]
[[ "$(grep -c '^docker|.*|system prune -a --volumes -f$' "$CALLS" || true)" -eq 0 ]]
! grep -Eq '^docker\|.*\|(container prune|image prune)' "$CALLS"
[[ "$(grep -c 'alpha one' "$CALLS")" -eq 2 ]]
grep -Fq 'All Docker Compose projects have been updated.' "$OUTPUT"
grep -Fq '✅ Project updated successfully.' "$OUTPUT"

# A non-functional v1 installation (including a permission-denied version
# invocation) must not prevent use of working v2.
write_config true false true
run_extras 0 V2_VERSION_MODE=good V1_VERSION_MODE=permission
[[ "$(grep -c '^docker|.*|compose pull$' "$CALLS")" -eq 3 ]]
[[ "$(grep -c '^v1|.*|pull$' "$CALLS" || true)" -eq 0 ]]
grep -Fq 'Docker Compose debug: Compose v1 version check failed' "$OUTPUT"

# Existing installations without the new keys retain cleanup by default, but
# volume cleanup defaults off. Explicit false cleanup leaves deployment active.
write_config true false false
run_extras 0 V2_VERSION_MODE=good V1_VERSION_MODE=good
[[ "$(grep -c '^docker|.*|system prune -a -f$' "$CALLS")" -eq 1 ]]
[[ "$(grep -c '^docker|.*|system prune -a --volumes -f$' "$CALLS" || true)" -eq 0 ]]
write_config true false false false true
run_extras 0 V2_VERSION_MODE=good V1_VERSION_MODE=good
[[ "$(grep -c '^docker|.*|compose pull$' "$CALLS")" -eq 3 ]]
assert_no_clean_calls

# Volume cleanup is gated by both switches and uses only Docker's anonymous-
# volume option; no named-volume-specific command is introduced.
write_config true false false true true
run_extras 0 V2_VERSION_MODE=good V1_VERSION_MODE=good
[[ "$(grep -c '^docker|.*|system prune -a --volumes -f$' "$CALLS")" -eq 1 ]]
! grep -Eq '^docker\|.*\|(volume prune|volume rm)' "$CALLS"
write_config false false false true true
run_extras 0 V2_VERSION_MODE=good V1_VERSION_MODE=good
[[ ! -s "$CALLS" ]]

# v1 remains the fallback if v2 is unavailable. Preserve its pull, build/up,
# and restart lifecycle, but invoke it only once per project.
write_config true false false
run_extras 0 V2_VERSION_MODE=bad V2_VERSION_RC=127 V1_VERSION_MODE=good
[[ "$(grep -c '^v1|.*|pull$' "$CALLS")" -eq 3 ]]
[[ "$(grep -c '^v1|.*|up --force-recreate --build -d$' "$CALLS")" -eq 3 ]]
[[ "$(grep -c '^v1|.*|restart$' "$CALLS")" -eq 3 ]]
[[ "$(grep -c '^docker|.*|compose pull$' "$CALLS" || true)" -eq 0 ]]
[[ "$(grep -c '^docker|.*|system prune -a -f$' "$CALLS")" -eq 1 ]]
grep -Fq 'Updating Docker Compose (legacy v1)' "$OUTPUT"

# Exit-zero but malformed v2 version output is not considered functional.
write_config true false false
run_extras 0 V2_VERSION_MODE=empty V1_VERSION_MODE=good
[[ "$(grep -c '^v1|.*|pull$' "$CALLS")" -eq 3 ]]
[[ "$(grep -c '^docker|.*|compose pull$' "$CALLS" || true)" -eq 0 ]]

# Failed v2 must not fall back to v1 after a deployment operation may have run.
write_config true true false
run_extras 31 V2_VERSION_MODE=good V1_VERSION_MODE=good FAIL_STEP=pull FAIL_RC=31
[[ "$(grep -c '^docker|.*|compose pull$' "$CALLS")" -eq 1 ]]
[[ "$(grep -c '^docker|.*|compose up -d$' "$CALLS" || true)" -eq 0 ]]
[[ "$(grep -c '^v1|.*|pull$' "$CALLS" || true)" -eq 0 ]]
assert_no_clean_calls
! grep -Fq 'All Docker Compose projects have been updated.' "$OUTPUT"
grep -Fq 'failed for' "$OUTPUT"

# Legacy pull and build/up failures preserve their command status and stop the
# remaining operations for that project.
write_config true true false
run_extras 34 V2_VERSION_MODE=bad V1_VERSION_MODE=good FAIL_STEP=pull FAIL_RC=34
[[ "$(grep -c '^v1|.*|pull$' "$CALLS")" -eq 1 ]]
[[ "$(grep -c '^v1|.*|up --force-recreate --build -d$' "$CALLS" || true)" -eq 0 ]]
assert_no_clean_calls
write_config true true false
run_extras 35 V2_VERSION_MODE=bad V1_VERSION_MODE=good FAIL_STEP=up FAIL_RC=35
[[ "$(grep -c '^v1|.*|pull$' "$CALLS")" -eq 1 ]]
[[ "$(grep -c '^v1|.*|up --force-recreate --build -d$' "$CALLS")" -eq 1 ]]
[[ "$(grep -c '^v1|.*|restart$' "$CALLS" || true)" -eq 0 ]]
assert_no_clean_calls

# Continue-after-errors controls project iteration; neither mode prunes after
# any failed deployment. The parent still receives the original child status.
write_config true false false
run_extras 31 V2_VERSION_MODE=good V1_VERSION_MODE=bad FAIL_STEP=pull FAIL_RC=31
[[ "$(grep -c '^docker|.*|compose pull$' "$CALLS")" -eq 3 ]]
assert_no_clean_calls
write_config true true false
run_extras 31 V2_VERSION_MODE=good V1_VERSION_MODE=bad FAIL_STEP=pull FAIL_RC=31
[[ "$(grep -c '^docker|.*|compose pull$' "$CALLS")" -eq 1 ]]
assert_no_clean_calls

# Up and legacy restart failures are visible and prevent further deployment
# steps and all cleanup.
write_config true true false
run_extras 32 V2_VERSION_MODE=good FAIL_STEP=up FAIL_RC=32
[[ "$(grep -c '^docker|.*|compose pull$' "$CALLS")" -eq 1 ]]
[[ "$(grep -c '^v1|.*|pull$' "$CALLS" || true)" -eq 0 ]]
assert_no_clean_calls
write_config true true false
run_extras 33 V2_VERSION_MODE=bad V1_VERSION_MODE=good FAIL_STEP=restart FAIL_RC=33
[[ "$(grep -c '^v1|.*|pull$' "$CALLS")" -eq 1 ]]
[[ "$(grep -c '^v1|.*|up --force-recreate --build -d$' "$CALLS")" -eq 1 ]]
[[ "$(grep -c '^v1|.*|restart$' "$CALLS")" -eq 1 ]]
assert_no_clean_calls

# Cleaning is attempted once only after all projects succeed. A cleaning error
# remains visible and is returned regardless of Continue after errors.
write_config true true false
run_extras 44 V2_VERSION_MODE=good CLEAN_FAIL_ARGS='system prune -a -f' FAIL_RC=44
[[ "$(grep -c '^docker|.*|compose pull$' "$CALLS")" -eq 3 ]]
[[ "$(grep -c '^docker|.*|system prune -a -f$' "$CALLS")" -eq 1 ]]
! grep -Fq 'All Docker Compose projects have been updated.' "$OUTPUT"
grep -Fq 'Docker cleaning failed' "$OUTPUT"
write_config true false false
run_extras 44 V2_VERSION_MODE=good CLEAN_FAIL_ARGS='system prune -a -f' FAIL_RC=44
! grep -Fq 'All Docker Compose projects have been updated.' "$OUTPUT"

# No working v1/v2 version means no project or prune command is executed.
write_config true false false
run_extras 19 V2_VERSION_MODE=bad V2_VERSION_RC=127 V1_VERSION_MODE=bad V1_VERSION_RC=19
assert_no_deploy_calls
assert_no_clean_calls
grep -Fq 'no working Compose v2 or v1 installation' "$OUTPUT"

# Invalid configured project roots fail visibly without probing Compose.
write_config true false false
sed -i "s#COMPOSE_PATH=\".*\"#COMPOSE_PATH=\"$WORK_DIR/missing root\"#" "$LOCAL_DIR/update.conf"
run_extras 2 V2_VERSION_MODE=good V1_VERSION_MODE=good
[[ ! -s "$CALLS" ]]
grep -Fq 'project path is not a directory' "$OUTPUT"

# A directory disappearing after discovery is reported as a change-directory
# failure; no compose operation is run against another directory.
RUNNER_FUNCTIONS="$WORK_DIR/runner-functions.sh"
awk '/^DOCKER_COMPOSE_RUN_PROJECT\(\)/ {copy=1} copy {print} copy && /^}/ {exit}' \
  "$ROOT_DIR/update-extras.sh" > "$RUNNER_FUNCTIONS"
source "$RUNNER_FUNCTIONS"
DOCKER_COMPOSE_V2_BIN="$BIN_DIR/docker"
if DOCKER_COMPOSE_RUN_PROJECT v2 "$WORK_DIR/project-that-does-not-exist" > "$OUTPUT" 2>&1; then
  echo 'missing Compose project directory unexpectedly succeeded' >&2
  exit 1
else
  project_rc=$?
fi
[[ "$project_rc" -ne 0 ]]
grep -Fq 'during change-directory' "$OUTPUT"

# A file resolved as docker-compose but lacking its executable bit is not run;
# functional v2 remains selected. This directly exercises the mode check.
NONEXEC_V1="$WORK_DIR/non-executable/docker-compose"
mkdir -p "$(dirname "$NONEXEC_V1")"
printf '#!/bin/sh\necho should-not-run\n' > "$NONEXEC_V1"
chmod 640 "$NONEXEC_V1"
DETECT_FUNCTIONS="$WORK_DIR/detect-functions.sh"
awk '/^DOCKER_COMPOSE_DEBUG\(\)/ {copy=1} /^DOCKER_COMPOSE_DISCOVER_PROJECTS\(\)/ {copy=0} copy' \
  "$ROOT_DIR/update-extras.sh" > "$DETECT_FUNCTIONS"
source "$DETECT_FUNCTIONS"
command() {
  if [[ "${1:-}" == -v && "${2:-}" == docker ]]; then
    printf '%s\n' "$BIN_DIR/docker"
  elif [[ "${1:-}" == -v && "${2:-}" == docker-compose ]]; then
    printf '%s\n' "$NONEXEC_V1"
  else
    builtin command "$@"
  fi
}
PATH="$BIN_DIR:/usr/bin:/bin" CALLS="$CALLS" V2_VERSION_MODE=good DEBUG=false
export PATH CALLS V2_VERSION_MODE DEBUG
: > "$CALLS"
DOCKER_COMPOSE_DETECT
[[ "$DOCKER_COMPOSE_V2_BIN" == "$BIN_DIR/docker" && -z "$DOCKER_COMPOSE_V1_BIN" ]]
[[ "$DOCKER_COMPOSE_V1_RC" -eq 126 ]]
! grep -Fq 'should-not-run' "$CALLS"
unset -f command

# The guest update wrapper records extra failures as warnings, keeps the
# package result completed_with_warnings, and sets run failure only when
# Continue after errors is disabled.
FUNCTIONS="$WORK_DIR/update-functions.sh"
awk '/^RECORD_UPDATE_RESULT\(\)/ {copy=1} /^MARK_OPTIONAL_PROTECTION_WARNING\(\)/ {copy=0} copy' \
  "$ROOT_DIR/update.sh" > "$FUNCTIONS"
awk '/^RUN_GUEST_EXTRA_UPDATES\(\)/ {copy=1} /^# Trim Filesystem/ {copy=0} copy' \
  "$ROOT_DIR/update.sh" >> "$FUNCTIONS"
awk '/^UPDATE_FINAL_RC\(\)/ {copy=1} /^ERROR_LOGGING \(\)/ {copy=0} copy' \
  "$ROOT_DIR/update.sh" >> "$FUNCTIONS"
source "$FUNCTIONS"
declare -A UPDATE_TARGET_OPTIONAL_WARNINGS=() UPDATE_PENDING_BEFORE=()
declare -A UPDATE_PENDING_BEFORE_OPERATION_ID=()
STATUS_MODEL_UPDATE_RESULT() { RECORDED_STATUS="$2"; RECORDED_RC="$3"; return 0; }
CAPTURE_UPDATE_PENDING_BEFORE() { UPDATE_PENDING_BEFORE["$1"]=4; }
GUEST_LIFECYCLE_MUTATION_GUARD() { return 0; }
EXTRAS() { return 31; }
UPDATE_FAILURE=false; UPDATE_WARNING=false; UPDATE_WARNING_REAL=false
UPDATE_ABORT_AFTER_CURRENT_TARGET=false; UPDATE_RESULT_RECORDED=false; UPDATE_RESULT_TARGET=""
SAFETY_FAILURE=false; REMOTE_TARGET_DISPATCHED=false; UPDATE_SELECTION_NOOP=false
EXIT_ON_ERROR=false
RUN_GUEST_EXTRA_UPDATES 310
RECORD_UPDATE_RESULT 310 success 0
[[ "$RECORDED_STATUS" == completed_with_warnings && "$RECORDED_RC" -eq 0 ]]
[[ "$UPDATE_FAILURE" == false && "$UPDATE_WARNING_REAL" == true ]]
if UPDATE_FINAL_RC 0; then
  echo 'continue-after-errors warning was converted to success exit 0' >&2
  exit 1
else
  final_rc=$?
fi
[[ "$final_rc" -eq 10 ]]
UPDATE_FAILURE=false; UPDATE_WARNING=false; UPDATE_WARNING_REAL=false
UPDATE_ABORT_AFTER_CURRENT_TARGET=false; UPDATE_RESULT_RECORDED=false; UPDATE_RESULT_TARGET=""
EXIT_ON_ERROR=true
RUN_GUEST_EXTRA_UPDATES 310
RECORD_UPDATE_RESULT 310 success 0
[[ "$RECORDED_STATUS" == completed_with_warnings && "$RECORDED_RC" -eq 0 ]]
[[ "$UPDATE_FAILURE" == true && "$UPDATE_ABORT_AFTER_CURRENT_TARGET" == true ]]
if UPDATE_FINAL_RC 0; then
  echo 'continue-after-errors disabled did not fail the overall run' >&2
  exit 1
else
  final_rc=$?
fi
[[ "$final_rc" -eq 1 ]]

[[ "$(grep -Fc 'RUN_GUEST_EXTRA_UPDATES "$CONTAINER"' "$ROOT_DIR/update.sh")" -eq 4 ]]
[[ "$(grep -Fc 'RUN_GUEST_EXTRA_UPDATES "$VM"' "$ROOT_DIR/update.sh")" -eq 4 ]]
! grep -Fq 'EXTRAS || return' "$ROOT_DIR/update.sh"

# QGA update implementation remains separate; Compose extras are not routed
# through pct/SSH from that branch.
awk '/^UPDATE_VM_QEMU \(\)/ {copy=1} /^UPDATE_VM_QEMU_WINDOWS \(\)/ {if(copy) exit} copy' \
  "$ROOT_DIR/update.sh" > "$WORK_DIR/qga-update.sh"
! grep -Fq 'RUN_GUEST_EXTRA_UPDATES' "$WORK_DIR/qga-update.sh"

# The complete central update.conf, including Docker cleanup choices, is
# staged unchanged to LXC, SSH VM, and remote-node worker paths. External APT
# targets and local host updates do not gain an optional Compose execution path.
grep -Fq 'pct push "$CONTAINER" -- "$LOCAL_FILES/update.conf" "$LOCAL_FILES/update.conf"' "$ROOT_DIR/update.sh"
grep -Fq 'scp $LOCAL_FILES/update.conf "$IP":$LOCAL_FILES/update.conf' "$ROOT_DIR/update.sh"
grep -Fq 'scp "$LOCAL_FILES/update.conf" "$HOST:$remote_workspace/update.conf"' "$ROOT_DIR/update.sh"
! grep -Fq 'RUN_GUEST_EXTRA_UPDATES' "$ROOT_DIR/external-apt.sh"

echo 'Docker Compose update and propagation tests: PASS'
