#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT
mkdir -p "$WORK_DIR/bin"

extract_function() {
  local name="$1"
  awk -v name="$name" '$0 ~ ("^" name "\\(\\)[[:space:]]*\\{") {copy=1} copy {print} copy && /^}/ {exit}' \
    "$ROOT_DIR/update.sh"
}
for function_name in EFFECTIVE_HEADLESS RUN_UPDATE_COMMAND APT_COMMAND; do
  extract_function "$function_name" >> "$WORK_DIR/functions.sh"
done

cat > "$WORK_DIR/bin/timeout" <<'TIMEOUT'
#!/usr/bin/env bash
printf '%s\n' "$1" >> "${TIMEOUT_LOG:?}"
shift
exec "$@"
TIMEOUT
cat > "$WORK_DIR/bin/apt-get" <<'APT_GET'
#!/usr/bin/env bash
phase=other
for argument in "$@"; do
  case "$argument" in
    update) phase=update ;;
    autoremove) phase=autoremove ;;
  esac
done
printf '%s\n' "$phase" >> "${APT_CALL_LOG:?}"
printf '<%s>\n' "$@" >> "${APT_ARGS_LOG:?}"
if [[ "${APT_FAKE_DELAY:-false}" == true ]]; then sleep 0.05; fi
if [[ "${APT_FAKE_RC:-0}" -ne 0 ]]; then
  if [[ "$phase" == update ]]; then
    printf 'E: Could not get lock /var/lib/apt/lists/lock\n' >&2
  else
    printf 'E: Could not get lock /var/lib/dpkg/lock-frontend\n' >&2
  fi
  exit "$APT_FAKE_RC"
fi
APT_GET
chmod 755 "$WORK_DIR/bin/timeout" "$WORK_DIR/bin/apt-get"

: > "$WORK_DIR/timeout.log"
: > "$WORK_DIR/apt-calls.log"
: > "$WORK_DIR/apt-args.log"

run_case() {
  local name="$1" phase="$2" fake_rc="$3" expected_rc="$4" delay="${5:-false}" rc=0
  if PATH="$WORK_DIR/bin:$PATH" \
    TIMEOUT_LOG="$WORK_DIR/timeout.log" APT_CALL_LOG="$WORK_DIR/apt-calls.log" \
    APT_ARGS_LOG="$WORK_DIR/apt-args.log" APT_FAKE_RC="$fake_rc" APT_FAKE_DELAY="$delay" \
    bash -c '
      source "$FUNCTIONS_FILE"
      APT_DPKG_LOCK_TIMEOUT=60 APT_INDEX_REFRESH_TIMEOUT=120
      HEADLESS=true IN_HEADLESS_MODE=false
      UPDATE_FAILURE=false SAFETY_FAILURE=false EXIT_ON_ERROR=false UPDATE_STEP_OUTPUT=""
      if RUN_UPDATE_COMMAND APT_COMMAND "$@"; then exit 0; else exit $?; fi
    ' _ "$phase" -y > "$WORK_DIR/$name.output" 2>&1; then
    rc=0
  else
    rc=$?
  fi
  [[ "$rc" -eq "$expected_rc" ]] || {
    cat "$WORK_DIR/$name.output" >&2
    printf '%s: expected exit %s, got %s\n' "$name" "$expected_rc" "$rc" >&2
    return 1
  }
}
export FUNCTIONS_FILE="$WORK_DIR/functions.sh"

# A temporarily held index lock can clear during the one bounded refresh;
# this is one invocation, not a retry of the command.
run_case index-lock-released update 0 0 true
grep -Fxq 120 "$WORK_DIR/timeout.log"
[[ $(grep -c '^update$' "$WORK_DIR/apt-calls.log") -eq 1 ]]
grep -Fxq '<DPkg::Lock::Timeout=60>' "$WORK_DIR/apt-args.log"

# A lock that remains held returns the original APT result and actionable
# lock-kind diagnostics. No second update attempt is made.
: > "$WORK_DIR/apt-calls.log"
run_case index-lock-held update 100 100
grep -Fq 'UU_APT_FAILURE phase=apt-index-refresh exit_code=100' "$WORK_DIR/index-lock-held.output"
grep -Fq 'UU_APT_LOCK_WAIT_FAILED lock=apt-index' "$WORK_DIR/index-lock-held.output"
[[ $(grep -c '^update$' "$WORK_DIR/apt-calls.log") -eq 1 ]]

# DPkg::Lock::Timeout is attached to mutations too. The index-refresh timeout
# wrapper is intentionally not used for a dpkg operation.
timeout_count_before=$(wc -l < "$WORK_DIR/timeout.log")
: > "$WORK_DIR/apt-calls.log"
run_case dpkg-lock-held autoremove 100 100
grep -Fq 'UU_APT_FAILURE phase=autoremove exit_code=100' "$WORK_DIR/dpkg-lock-held.output"
grep -Fq 'UU_APT_LOCK_WAIT_FAILED lock=dpkg' "$WORK_DIR/dpkg-lock-held.output"
[[ $(wc -l < "$WORK_DIR/timeout.log") -eq "$timeout_count_before" ]]
[[ $(grep -c '^autoremove$' "$WORK_DIR/apt-calls.log") -eq 1 ]]
grep -Fxq '<DPkg::Lock::Timeout=60>' "$WORK_DIR/apt-args.log"

echo 'APT bounded lock wait and diagnostics: PASS (3 fixtures)'
