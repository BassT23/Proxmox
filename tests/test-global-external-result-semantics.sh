#!/usr/bin/env bash
set -euo pipefail
ROOT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT

new_case() {
  local dir="$WORK_DIR/$1" started
  started=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
  mkdir -p "$dir/local" "$dir/jobs" "$dir/bin"
  cp "$ROOT_DIR"/{global-update.sh,external-apt.sh,external-selection.sh,target-inventory.sh,status-model.sh} "$dir/local/"
  cat >"$dir/local/update.conf" <<'CONFIG'
EXIT_ON_ERROR="false"
USE_INTERNAL_TARGET_SELECTION="false"
ONLY=""
EXCLUDE=""
ONLY_UPDATE_CHECK=""
EXCLUDE_UPDATE_CHECK=""
CONFIG
  cat >"$dir/local/targets.conf" <<'TARGETS'
[ext-a]
host=ext-a.example
transport=ssh
user=root
[ext-b]
host=ext-b.example
transport=ssh
user=root
TARGETS
  cat >"$dir/local/status.json" <<'JSON'
{"schema_version":1,"targets":[
 {"id":"host:node1","type":"host","node":"node1","transport":"local","reachable":true,"check_status":"ok","updates":{"available":0},"package_checked_at":"2026-12-01T00:00:00Z","package_mutation_generation":1,"package_mutation_in_progress":false,"package_data_invalidated":false,"last_update":{"status":"unknown","timestamp":null}},
 {"id":"ext-a","type":"external","node":null,"transport":"ssh","reachable":true,"check_status":"ok","updates":{"available":0},"package_checked_at":"2026-12-01T00:00:00Z","package_mutation_generation":1,"package_mutation_in_progress":false,"package_data_invalidated":false,"last_update":{"status":"unknown","timestamp":null}},
 {"id":"ext-b","type":"external","node":null,"transport":"ssh","reachable":true,"check_status":"ok","updates":{"available":0},"package_checked_at":"2026-12-01T00:00:00Z","package_mutation_generation":1,"package_mutation_in_progress":false,"package_data_invalidated":false,"last_update":{"status":"unknown","timestamp":null}}
]}
JSON
  cat >"$dir/local/fake-runtime.sh" <<'RUNTIME'
APT_COUNT_REMOTE_COMMAND() { printf '%s' ':'; }
RPM_COUNT_REMOTE_COMMAND() { printf '%s' ':'; }
CLASSIFY_SSH_EXIT() { printf 'REMOTE_COMMAND_FAILED'; }
RUN_SSH_COMMAND() {
  local host="$1" command_text="$4" count=0
  cat >/dev/null
  if [[ "$command_text" == *UU_EXTERNAL_UPDATE_PREFLIGHT=true* ]]; then
    case "${UU_TEST_REMOTE_MODE:-normal}" in
      unsupported) printf 'UU_RESULT|unsupported|Alpine Linux|3.25|null|null|apk|UNSUPPORTED_GUEST_OS|unsupported|||false|\n'; return 21 ;;
      filtered) printf 'UU_RESULT|skipped|Debian|13|null|null|apt|EXTERNAL_TARGET_FILTERED|filtered|||false|\n'; return 0 ;;
      refresh-error) printf 'UU_RESULT|error|Debian|13|null|null|apt|APT_REFRESH_FAILED|refresh failed||||\n'; return 31 ;;
    esac
    case "$host" in
      ext-a.example) count="${UU_TEST_COUNT_A:-0}" ;;
      ext-b.example) count="${UU_TEST_COUNT_B:-0}" ;;
      *) return 255 ;;
    esac
    printf 'UU_RESULT|ok|Debian|13|%s|false|apt|||%s|0|true|\n' "$count" "$count"
    return 0
  fi
  printf 'update:%s\n' "$host" >>"$UU_TEST_REMOTE_LOG"
  if [[ "${UU_TEST_TIMEOUT_BEFORE_COMPLETE:-false}" == true ]]; then
    printf 'remote update process may still be running\n'
    return 124
  fi
  if [[ "$host" == "${UU_TEST_CLEANING_FAIL_HOST:-}" ]]; then
    printf 'UU_APT_FAILURE phase=%s exit_code=53\nmock cleaning failure after completed package upgrade\n' \
      "${UU_TEST_CLEANING_FAIL_PHASE:-autoremove}"
    printf '%s|53\n' "$UU_EXTERNAL_UPDATE_COMPLETION_MARKER"
    return 53
  fi
  if [[ "$host" == "${UU_TEST_UPDATE_FAIL_HOST:-}" ]]; then
    printf 'mock update failed\n%s|7\n' "$UU_EXTERNAL_UPDATE_COMPLETION_MARKER"
    return 7
  fi
  printf 'mock update completed\n'
  if [[ "${UU_TEST_REMOTE_EXIT:-0}" != 0 ]]; then
    printf '%s|%s\n' "$UU_EXTERNAL_UPDATE_COMPLETION_MARKER" "$UU_TEST_REMOTE_EXIT"
    return "$UU_TEST_REMOTE_EXIT"
  fi
  printf '%s|0\n' "$UU_EXTERNAL_UPDATE_COMPLETION_MARKER"
}
RUNTIME
  chmod 755 "$dir/local"/*.sh
  cat >"$dir/local/external-backup-safety.sh" <<'SAFETY'
#!/usr/bin/env bash
set -eu
printf '%s\n' "$2" >>"$UU_TEST_SAFETY_LOG"
[[ "$2" != "${UU_TEST_SAFETY_FAIL_TARGET:-}" ]] || exit 42
SAFETY
  chmod 755 "$dir/local/external-backup-safety.sh"
  cat >"$dir/local/check-cli" <<'CHECK'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$UU_TEST_CHECK_LOG"
exit 0
CHECK
  chmod 755 "$dir/local/check-cli"
  cat >"$dir/bin/systemctl" <<'SYSTEMCTL'
#!/usr/bin/env bash
exit 1
SYSTEMCTL
  cat >"$dir/bin/mail" <<'MAIL'
#!/usr/bin/env bash
cat >/dev/null
exit 0
MAIL
  chmod 755 "$dir/bin/mail"
  chmod 755 "$dir/bin/systemctl"
  cat >"$dir/local/core-update.sh" <<'CORE'
#!/usr/bin/env bash
set -euo pipefail
source "$UU_STATUS_MODEL_SCRIPT"
record_host() {
  local count="$1" status="$2" result_rc=0 code=""
  [[ "$status" != failed ]] || result_rc=1
  [[ "$status" != skipped ]] || code=NO_UPDATES_AVAILABLE
  STATUS_MODEL_INIT
  STATUS_MODEL_CAPTURE_TARGET_GENERATION host:node1
  STATUS_MODEL_UPSERT host:node1 host local true Debian 13 apt "$count" false ok "" "" \
    "$count" 0 true now "$STATUS_MODEL_CHECK_GENERATION" \
    "$STATUS_MODEL_CHECK_STARTED_DURING_MUTATION" ""
  STATUS_MODEL_UPDATE_RESULT host:node1 "$status" "$result_rc" "" "" "" "$count" \
    "$code" "$([[ -n "$code" ]] && printf 'No updates in fresh check.')"
}
case "$UU_TEST_CORE_MODE" in
  success) record_host 2 success ;;
  noop|empty) printf 'schema_version=1\nreason=no-selected-targets\n' >"$UU_JOB_WORK_DIR/cluster-selection-noop"; exit 10 ;;
  current) record_host 0 skipped; exit 10 ;;
  missing) exit 10 ;;
  failed) record_host 2 failed; exit 1 ;;
  warning) record_host 2 completed_with_warnings ;;
  *) exit 99 ;;
esac
CORE
  chmod 755 "$dir/local/core-update.sh"
  cat >"$dir/jobs/ultimate-updater-update-result-fixture.state" <<STATE
schema_version=1
unit=ultimate-updater-update-result-fixture
target=all-systems
state=running
started_at=$started
finished_at=
exit_code=
type=update
source=
interactive=false
STATE
  printf '%s\n' "$dir"
}

run_global() {
  local dir="$1" core_mode="$2" expected_rc="$3" rc=0
  set +e
  PATH="$dir/bin:$PATH" \
    UU_JOB_STATE_DIR="$dir/jobs" UU_LOCAL_FILES="$dir/local" LOCAL_FILES="$dir/local" \
    UU_STATUS_MODEL_FILE="$dir/local/status.json" STATUS_MODEL_FILE="$dir/local/status.json" \
    UU_STATUS_MODEL_SCRIPT="$dir/local/status-model.sh" \
    UU_STATUS_MODEL_RECORD_FILE="$dir/local/status.records" UU_STATUS_MODEL_GENERATION_FILE="$dir/local/status.generations" \
    UU_UPDATE_CONFIG_FILE="$dir/local/update.conf" UU_CONFIG_FILE="$dir/local/update.conf" \
    UU_CHECK_CLI="$dir/local/check-cli" UU_DEFER_NOTIFICATION=true \
    UU_UPDATE_SCRIPT="$dir/local/core-update.sh" \
    UU_EXTERNAL_SCRIPT="${UU_TEST_EXTERNAL_SCRIPT:-$dir/local/external-apt.sh}" \
    UU_INVENTORY_SCRIPT="$dir/local/target-inventory.sh" UU_SELECTION_SCRIPT="$dir/local/external-selection.sh" \
    TARGET_INVENTORY_SCRIPT="$dir/local/target-inventory.sh" TARGET_INVENTORY_FILE="$dir/local/targets.conf" \
    TARGET_RUNTIME_SCRIPT="$dir/local/fake-runtime.sh" EXTERNAL_SAFETY_SCRIPT="$dir/local/external-backup-safety.sh" \
    UU_TEST_CORE_MODE="$core_mode" UU_TEST_REMOTE_LOG="$dir/remote.log" \
    UU_TEST_SAFETY_LOG="$dir/safety.log" UU_TEST_CHECK_LOG="$dir/check.log" \
    bash "$ROOT_DIR/job-runner.sh" run-global ultimate-updater-update-result-fixture \
      "$dir/local/global-update.sh" >"$dir/output" 2>&1
  rc=$?
  set -e
  [[ "$rc" -eq "$expected_rc" ]] || {
    printf 'case failed: core=%s expected_rc=%s actual_rc=%s\n' "$core_mode" "$expected_rc" "$rc" >&2
    cat "$dir/output" >&2
    cat "$dir/jobs/ultimate-updater-update-result-fixture.state" >&2 || true
    cat "$dir/local/status.json" >&2 || true
    return 1
  }
}

job_state() { awk -F= '$1 == "state" {print $2}' "$1/jobs/ultimate-updater-update-result-fixture.state"; }
target_result() {
  python3 - "$1/local/status.json" "$2" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as source:
    payload = json.load(source)
target = next((item for item in payload["targets"] if item.get("id") == sys.argv[2]), None)
if target is None:
    raise SystemExit(2)
print(json.dumps(target.get("last_update", {}), sort_keys=True))
PY
}
assert_state() { [[ "$(job_state "$1")" == "$2" ]] || { cat "$1/output" >&2; return 1; }; }

single_external() {
  local count="$1" expected="$2" rc=0
  local -a child_env=(env
    UU_LOCAL_FILES="$dir/local" LOCAL_FILES="$dir/local"
    UU_STATUS_MODEL_FILE="$dir/local/status.json" STATUS_MODEL_FILE="$dir/local/status.json"
    STATUS_MODEL_SCRIPT="$dir/local/status-model.sh"
    STATUS_MODEL_RECORD_FILE="$dir/local/status.records"
    STATUS_MODEL_GENERATION_FILE="$dir/local/status.generations"
    TARGET_INVENTORY_SCRIPT="$dir/local/target-inventory.sh"
    TARGET_INVENTORY_FILE="$dir/local/targets.conf" TARGET_RUNTIME_SCRIPT="$dir/local/fake-runtime.sh"
    EXTERNAL_SAFETY_SCRIPT="$dir/local/external-backup-safety.sh"
    UU_UPDATE_RUN_ID=ultimate-updater-update-single-fixture
    UU_UPDATE_RUN_STARTED_AT="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
    UU_TEST_COUNT_A="$count" UU_TEST_COUNT_B=0 UU_TEST_REMOTE_MODE=normal
    UU_TEST_REMOTE_LOG="$dir/remote.log" UU_TEST_SAFETY_LOG="$dir/safety.log")
  set +e
  "${child_env[@]}" bash "$dir/local/external-apt.sh" ext-a >"$dir/single.out" 2>&1
  rc=$?
  set -e
  [[ "$rc" -eq "$expected" ]] || { cat "$dir/single.out" >&2; return 1; }
}

# An unconfirmed remote SSH timeout must leave the exact mutation reservation
# active after the real single-target External entry point returns.
dir=$(new_case external-timeout-unverified)
UU_TEST_COUNT_A=2 UU_TEST_COUNT_B=0 UU_TEST_TIMEOUT_BEFORE_COMPLETE=true \
  single_external 2 124
python3 - "$dir/local/status.json" <<'PY'
import json, sys
target=json.load(open(sys.argv[1], encoding="utf-8"))["targets"]
target=next(item for item in target if item["id"] == "ext-a")
assert target["last_update"]["status"] == "failed", target
assert target["last_update"]["exit_code"] == 124, target
assert target["package_mutation_in_progress"] is True, target
assert target["package_data_invalidated"] is True, target
PY

# A. A successful Proxmox update remains successful with an External no-op.
dir=$(new_case a)
UU_TEST_COUNT_A=0 UU_TEST_COUNT_B=0 run_global "$dir" success 0
assert_state "$dir" completed
grep -q '"code": "NO_UPDATES_AVAILABLE"' <<<"$(target_result "$dir" ext-a)"
[[ ! -e "$dir/remote.log" ]]

# B. A fresh no-op on every selected target is a completed neutral run.
dir=$(new_case b)
UU_TEST_COUNT_A=0 UU_TEST_COUNT_B=0 run_global "$dir" current 10
assert_state "$dir" completed
grep -q '"status": "skipped"' <<<"$(target_result "$dir" host:node1)"
grep -q '"code": "NO_UPDATES_AVAILABLE"' <<<"$(target_result "$dir" ext-a)"

# C/D. Neutral External A must not prevent B's positive update, including
# when EXIT_ON_ERROR is enabled.
for exit_on_error in false true; do
  dir=$(new_case "c-$exit_on_error")
  sed -i "s/EXIT_ON_ERROR=\"false\"/EXIT_ON_ERROR=\"$exit_on_error\"/" "$dir/local/update.conf"
  UU_TEST_COUNT_A=0 UU_TEST_COUNT_B=2 run_global "$dir" success 0
  assert_state "$dir" completed
  grep -Fxq 'update:ext-b.example' "$dir/remote.log"
  ! grep -Fxq 'update:ext-a.example' "$dir/remote.log"
done

# Core exit 10 without its own run-bound result or a validated empty-selection
# marker is incomplete. A later successful External mutation cannot turn that
# missing Core result into a verified aggregate success.
dir=$(new_case i-core-missing)
UU_TEST_COUNT_A=2 run_global "$dir" missing 1
assert_state "$dir" failed
grep -Fq 'without a verifiable current Proxmox result' "$dir/output"
grep -Fxq 'update:ext-a.example' "$dir/remote.log"

# EXIT_ON_ERROR stops before External dispatch when the Core result itself is
# unverifiable, while preserving the same failed aggregate result.
dir=$(new_case i-core-missing-stop)
sed -i 's/EXIT_ON_ERROR="false"/EXIT_ON_ERROR="true"/' "$dir/local/update.conf"
run_global "$dir" missing 1
assert_state "$dir" failed
grep -Fq 'without a verifiable current Proxmox result' "$dir/output"
[[ ! -e "$dir/remote.log" ]]

# E. No Proxmox selection plus a selected External mutation is not a no-op.
dir=$(new_case e)
UU_TEST_COUNT_A=2 UU_TEST_COUNT_B=0 run_global "$dir" noop 0
assert_state "$dir" completed
grep -q '"status": "success"' <<<"$(target_result "$dir" ext-a)"

# F/G. External failures remain failures alongside either core-neutral or
# External-neutral results; neutral targets never mask the later failure.
dir=$(new_case f)
UU_TEST_COUNT_A=2 UU_TEST_COUNT_B=0 UU_TEST_UPDATE_FAIL_HOST=ext-a.example run_global "$dir" noop 7
assert_state "$dir" failed
grep -q '"status": "failed"' <<<"$(target_result "$dir" ext-a)"

dir=$(new_case g)
sed -i 's/EXIT_ON_ERROR="false"/EXIT_ON_ERROR="true"/' "$dir/local/update.conf"
UU_TEST_COUNT_A=0 UU_TEST_COUNT_B=2 UU_TEST_UPDATE_FAIL_HOST=ext-b.example run_global "$dir" success 7
assert_state "$dir" failed
! grep -Fxq 'update:ext-a.example' "$dir/remote.log"
grep -Fxq 'update:ext-b.example' "$dir/remote.log"

# H. A backup-safety failure (42) is not neutralized and is persisted against
# the exact target; no package command is run.
dir=$(new_case h)
UU_TEST_COUNT_A=1 UU_TEST_SAFETY_FAIL_TARGET=ext-a run_global "$dir" noop 42
assert_state "$dir" failed
grep -q '"exit_code": 42' <<<"$(target_result "$dir" ext-a)"
[[ ! -e "$dir/remote.log" ]]

# I. Exit 10 without a current, identity-matched result is a failure.
for result_mode in missing stale foreign wrong-type; do
  dir=$(new_case "i-$result_mode")
  cat >"$dir/local/unverified-external.sh" <<'EXTERNAL'
#!/usr/bin/env bash
set -euo pipefail
if [[ "${UU_TEST_RESULT_MODE}" == missing ]]; then exit 10; fi
if [[ "${UU_TEST_RESULT_MODE}" == wrong-type ]]; then
  python3 - "$UU_STATUS_MODEL_FILE" <<'PY'
import json, sys
p=sys.argv[1]; o=json.load(open(p, encoding="utf-8"))
next(x for x in o["targets"] if x["id"] == "ext-a")["type"]="host"
json.dump(o, open(p,"w",encoding="utf-8"))
PY
fi
source "$UU_STATUS_MODEL_SCRIPT"
if [[ "${UU_TEST_RESULT_MODE}" == foreign ]]; then
  UU_UPDATE_RUN_ID=ultimate-updater-update-foreign-fixture \
    STATUS_MODEL_UPDATE_RESULT ext-a skipped 10 "" "" "" "" EXTERNAL_TARGET_FILTERED fixture
else
  STATUS_MODEL_UPDATE_RESULT ext-a skipped 10 "" "" "" "" EXTERNAL_TARGET_FILTERED fixture
fi
if [[ "${UU_TEST_RESULT_MODE}" == stale ]]; then
  python3 - "$UU_STATUS_MODEL_FILE" <<'PY'
import json, sys
p=sys.argv[1]; o=json.load(open(p, encoding="utf-8"))
next(x for x in o["targets"] if x["id"] == "ext-a")["last_update"]["timestamp"]="2020-01-01T00:00:00Z"
json.dump(o, open(p,"w",encoding="utf-8"))
PY
fi
exit 10
EXTERNAL
  chmod 755 "$dir/local/unverified-external.sh"
  UU_TEST_RESULT_MODE="$result_mode" UU_TEST_EXTERNAL_SCRIPT="$dir/local/unverified-external.sh" \
    run_global "$dir" noop 1
  assert_state "$dir" failed
done

# J/K. External work removes the provisional internal-empty marker; a truly
# empty selection keeps it and remains skipped.
dir=$(new_case j)
UU_TEST_COUNT_A=2 UU_TEST_COUNT_B=0 run_global "$dir" noop 0
assert_state "$dir" completed
grep -q '"status": "success"' <<<"$(target_result "$dir" ext-a)"

dir=$(new_case k)
: >"$dir/local/targets.conf"
run_global "$dir" empty 10
assert_state "$dir" skipped
[[ ! -e "$dir/remote.log" ]]

# L. The production single-target External path keeps 10 for a fresh no-op
# and 0 for an update; cached controller counts are not used as a baseline.
dir=$(new_case l)
single_external 0 10
grep -q '"code": "NO_UPDATES_AVAILABLE"' <<<"$(target_result "$dir" ext-a)"
single_external 2 0
grep -q '"status": "success"' <<<"$(target_result "$dir" ext-a)"
grep -q '"pending_before": 2' <<<"$(target_result "$dir" ext-a)"

# O. A remote package upgrade that succeeds before cleaning fails must still
# refresh the remote package observation, retain the original failure, and
# persist a failed result rather than letting the successful check mask it.
for cleaning_phase in autoremove autoclean; do
  dir=$(new_case "o-$cleaning_phase")
  UU_TEST_COUNT_A=2 UU_TEST_COUNT_B=0 UU_TEST_CLEANING_FAIL_HOST=ext-a.example \
    UU_TEST_CLEANING_FAIL_PHASE="$cleaning_phase" single_external 2 53
  record=$(target_result "$dir" ext-a)
  grep -q '"status": "failed"' <<<"$record"
  grep -q '"exit_code": 53' <<<"$record"
  grep -q '"pending_before": 2' <<<"$record"
  ! grep -q '"result_code"' <<<"$record"
  python3 - "$dir/local/status.json" <<'PY'
import json, sys
target=json.load(open(sys.argv[1], encoding="utf-8"))["targets"]
target=next(item for item in target if item["id"] == "ext-a")
assert target["package_mutation_in_progress"] is False, target
assert target["package_data_invalidated"] is False, target
assert target.get("package_checked_at"), target
assert target["last_update"]["status"] == "failed", target
PY
  grep -Fxq 'update:ext-a.example' "$dir/remote.log"
  grep -q "UU_APT_FAILURE phase=$cleaning_phase exit_code=53" "$dir/single.out"
done

# A local SSH timeout without the operation-scoped completion marker cannot
# release the reservation. A remote command that itself exits 124 but returns
# the marker is known to have ended and may be checked/reconciled normally.
dir=$(new_case o-remote-exit-124)
UU_TEST_COUNT_A=2 UU_TEST_COUNT_B=0 UU_TEST_REMOTE_EXIT=124 \
  single_external 2 124
python3 - "$dir/local/status.json" <<'PY'
import json, sys
target=json.load(open(sys.argv[1], encoding="utf-8"))["targets"]
target=next(item for item in target if item["id"] == "ext-a")
assert target["last_update"]["status"] == "failed", target
assert target["last_update"]["exit_code"] == 124, target
assert target["package_mutation_in_progress"] is False, target
assert target["package_data_invalidated"] is False, target
PY

# M. Explicit filter and unsupported results are distinct from a fresh no-op.
for remote_mode in filtered unsupported; do
  dir=$(new_case "m-$remote_mode")
  UU_TEST_REMOTE_MODE="$remote_mode" run_global "$dir" noop 10
  assert_state "$dir" skipped
  record=$(target_result "$dir" ext-a)
  if [[ "$remote_mode" == filtered ]]; then
    grep -q '"code": "EXTERNAL_TARGET_FILTERED"' <<<"$record"
  else
    grep -q '"status": "unsupported"' <<<"$record"
    grep -q '"code": "UNSUPPORTED_GUEST_OS"' <<<"$record"
  fi
  ! grep -q 'NO_UPDATES_AVAILABLE' <<<"$record"
done

# N. completed_with_warnings is preserved as a warning, not a no-op or clean
# success, through status-model, dispatcher and the global job state.
dir=$(new_case n)
cat >"$dir/local/warning-external.sh" <<'WARNING'
#!/usr/bin/env bash
set -euo pipefail
source "$UU_STATUS_MODEL_SCRIPT"
STATUS_MODEL_UPDATE_RESULT "$1" completed_with_warnings 0 "" "" "" 1
WARNING
chmod 755 "$dir/local/warning-external.sh"
UU_TEST_EXTERNAL_SCRIPT="$dir/local/warning-external.sh" run_global "$dir" noop 0
assert_state "$dir" completed_with_warnings
grep -q '"status": "completed_with_warnings"' <<<"$(target_result "$dir" ext-a)"

echo 'global External result semantics: PASS (A-O)'
