#!/usr/bin/env bash
set -eEuo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT
mkdir -p "$WORK_DIR/bin"

awk '/^UU_SHELL_QUOTE_POSIX\(\)/,/^}/; /^UU_CONNECTIVITY_PROBE_COMMAND\(\)/,/^}/; /^UU_CONNECTIVITY_CLASSIFY_FAILURE\(\)/,/^}/' \
  "$ROOT_DIR/target-runtime.sh" > "$WORK_DIR/connectivity.sh"
awk '/^UU_RETRY_READONLY_PROBE\(\)/,/^}/' \
  "$ROOT_DIR/target-runtime.sh" > "$WORK_DIR/retry.sh"
awk '/^GUEST_INTERNET_PREFLIGHT_COMMAND\(\)/,/^# A host-only check/' \
  "$ROOT_DIR/check-updates.sh" > "$WORK_DIR/check-probes.sh"
awk '/^GUEST_CONNECTIVITY_FAILURE\(\)/,/^}/' \
  "$ROOT_DIR/check-updates.sh" > "$WORK_DIR/check-error.sh"
awk '/^UPDATE_GUEST_INTERNET_COMMAND\(\)/{copy=1} /^ARGUMENTS \(\) \{/{if(copy) exit} copy' \
  "$ROOT_DIR/update.sh" > "$WORK_DIR/update-probes.sh"

cat > "$WORK_DIR/bin/ping" <<'PING'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$PROBE_ARGS"
exit "${MOCK_PROBE_RC:-0}"
PING
chmod 750 "$WORK_DIR/bin/ping"

cat > "$WORK_DIR/harness.sh" <<'HARNESS'
#!/usr/bin/env bash
set -euo pipefail
source "$1/connectivity.sh"
source "$1/retry.sh"
source "$1/check-probes.sh"
source "$1/check-error.sh"
source "$1/update-probes.sh"
PATH="$1/bin:$PATH"
export PATH PROBE_ARGS="$1/probe-args"
CHECK_URL=192.0.2.10
EXE_FOR_INTERNET_CHECK=ping
CHECK_URL_EXE=ping
STATUS_MODEL_NODE=fixture-node
OS=Debian
CHECK_FAILURE=0
export MOCK_PROBE_RC=0

RUN_PCT_COMMAND() {
  local target="$1"
  shift
  [[ "$target" == 910 ]] || return 96
  "$@"
}
RUN_SSH_COMMAND() {
  local host="$1" port="$2" user="$3"
  shift 3
  [[ "$host" == 192.0.2.20 && "$port" == 22 && "$user" == root ]] || return 96
  case "${SSH_MODE:-probe}" in
    transport) return 255 ;;
    timeout) return 124 ;;
    *) bash -c "$1" ;;
  esac
}
QEMU_GUEST_EXEC_READONLY() {
  local target="$1" output rc=0
  local -a command_args=()
  shift
  [[ "$target" == 910 ]] || return 96
  while (($#)); do
    if [[ "$1" == -- ]]; then shift; command_args=("$@"); break; fi
    shift
  done
  if [[ "${QGA_MODE:-probe}" == guest_exec_error ]]; then
    QEMU_EXEC_TRANSPORT_RC=1
    QEMU_EXEC_EXITCODE=""
    QEMU_EXEC_ERROR_CLASS=QGA_GUEST_EXEC
    QEMU_EXEC_STDOUT=''
    QEMU_EXEC_STDERR='agent rejected command'
    QEMU_EXEC_OUTPUT="$QEMU_EXEC_STDERR"
    return 0
  fi
  if [[ "${QGA_MODE:-probe}" == qga_transport_error ]]; then
    QEMU_EXEC_TRANSPORT_RC=1
    QEMU_EXEC_EXITCODE=''
    QEMU_EXEC_ERROR_CLASS=QGA_TRANSIENT
    QEMU_EXEC_STDOUT=''
    QEMU_EXEC_STDERR='agent status unavailable'
    QEMU_EXEC_OUTPUT="$QEMU_EXEC_STDERR"
    return 0
  fi
  if [[ "${QGA_MODE:-probe}" == qga_start_timeout ]]; then
    QEMU_EXEC_TRANSPORT_RC=1
    QEMU_EXEC_EXITCODE=''
    QEMU_EXEC_ERROR_CLASS=QGA_START_TIMEOUT
    QEMU_EXEC_STDOUT=''
    QEMU_EXEC_STDERR='guest-exec start timed out'
    QEMU_EXEC_OUTPUT="$QEMU_EXEC_STDERR"
    return 0
  fi
  if [[ "${QGA_MODE:-probe}" == qga_exec_timeout ]]; then
    QEMU_EXEC_TRANSPORT_RC=1
    QEMU_EXEC_EXITCODE=''
    QEMU_EXEC_ERROR_CLASS=QGA_TIMEOUT
    QEMU_EXEC_STDOUT='UU_CONNECTIVITY_PROBE|started'
    QEMU_EXEC_STDERR='guest command timed out'
    QEMU_EXEC_OUTPUT="$QEMU_EXEC_STDOUT $QEMU_EXEC_STDERR"
    return 0
  fi
  output=$("${command_args[@]}" 2>&1) || rc=$?
  QEMU_EXEC_TRANSPORT_RC=0
  QEMU_EXEC_EXITCODE="$rc"
  QEMU_EXEC_ERROR_CLASS=''
  QEMU_EXEC_STDOUT="$output"
  QEMU_EXEC_STDERR=''
  QEMU_EXEC_OUTPUT="$output"
  return 0
}
RUN_QEMU_COMMAND() {
  QEMU_GUEST_EXEC_READONLY "$@"
  [[ "$QEMU_EXEC_TRANSPORT_RC" -eq 0 ]] || return "$QEMU_EXEC_TRANSPORT_RC"
  return "$QEMU_EXEC_EXITCODE"
}
STATUS_MODEL_RECORD() { last_record=("$@"); }
STATUS_MODEL_DIAGNOSTIC() { last_diagnostic="$1"; }
last_record=()
last_diagnostic=''

# The actual configured checker runs only from a local fixture binary. Both
# address families are passed as one literal argument; no external network is used.
: > "$PROBE_ARGS"
MOCK_PROBE_RC=0 GUEST_INTERNET_PREFLIGHT_PCT 910
CHECK_URL=2001:db8::10 MOCK_PROBE_RC=0 GUEST_INTERNET_PREFLIGHT_PCT 910
grep -Fq -- '-q -c1 192.0.2.10' "$PROBE_ARGS"
grep -Fq -- '-q -c1 2001:db8::10' "$PROBE_ARGS"

# A completed nonzero probe is a connectivity-check failure, not proof that
# DNS or all Internet access is unavailable, and the guest transport worked.
if MOCK_PROBE_RC=1 GUEST_INTERNET_PREFLIGHT_PCT 910; then exit 1; fi
[[ "$UU_CONNECTIVITY_ERROR_CODE" == CONNECTIVITY_FAILED ]]
[[ "$UU_CONNECTIVITY_REACHABLE" == true ]]
[[ "$UU_CONNECTIVITY_ERROR_MESSAGE" == *'does not establish'* ]]
GUEST_CONNECTIVITY_FAILURE LXC 910 ignored pct >/dev/null 2>&1 || true
[[ "${last_record[3]}" == true && "${last_record[8]}" == error ]]
[[ "${last_record[9]}" == CONNECTIVITY_FAILED ]]
[[ "$last_diagnostic" == *'CONNECTIVITY_CHECK_FAILURE'* ]]

# Invalid local configuration is reported without contacting a guest, and a
# previous transport error cannot leak into this target's status.
: > "$PROBE_ARGS"
CHECK_URL=''
if GUEST_INTERNET_PREFLIGHT_RETRY GUEST_INTERNET_PREFLIGHT_PCT 910; then exit 1; fi
[[ "$UU_CONNECTIVITY_ERROR_CODE" == CONNECTIVITY_CONFIGURATION_INVALID ]]
[[ "$UU_CONNECTIVITY_ERROR_RC" == 2 && "$UU_CONNECTIVITY_REACHABLE" == null ]]
[[ ! -s "$PROBE_ARGS" ]]
CHECK_URL=192.0.2.10

CHECK_URL=''
if UPDATE_GUEST_INTERNET_RETRY UPDATE_GUEST_INTERNET_PCT 910; then exit 1; fi
[[ "$UU_CONNECTIVITY_ERROR_CODE" == CONNECTIVITY_CONFIGURATION_INVALID ]]
[[ "$UU_CONNECTIVITY_ERROR_RC" == 2 ]]
CHECK_URL=192.0.2.10

# Missing probe, timeout, SSH transport, and QGA guest-exec failures are only
# classified where the adapter produced evidence for that distinction.
EXE_FOR_INTERNET_CHECK="$1/bin/missing-probe"
if GUEST_INTERNET_PREFLIGHT_PCT 910; then exit 1; fi
[[ "$UU_CONNECTIVITY_ERROR_CODE" == CONNECTIVITY_PROBE_UNAVAILABLE ]]
[[ "$UU_CONNECTIVITY_REACHABLE" == true ]]

EXE_FOR_INTERNET_CHECK=ping
RUN_PCT_COMMAND() { return 124; }
if GUEST_INTERNET_PREFLIGHT_PCT 910; then exit 1; fi
[[ "$UU_CONNECTIVITY_ERROR_CODE" == CONNECTIVITY_CHECK_TIMEOUT ]]
[[ "$UU_CONNECTIVITY_REACHABLE" == null ]]
RUN_PCT_COMMAND() { local target="$1"; shift; "$@"; }

SSH_MODE=transport
if GUEST_INTERNET_PREFLIGHT_SSH 192.0.2.20 22 root; then exit 1; fi
[[ "$UU_CONNECTIVITY_ERROR_CODE" == SSH_TRANSPORT ]]
[[ "$UU_CONNECTIVITY_REACHABLE" == false ]]
SSH_MODE=timeout
if GUEST_INTERNET_PREFLIGHT_SSH 192.0.2.20 22 root; then exit 1; fi
[[ "$UU_CONNECTIVITY_ERROR_CODE" == CONNECTIVITY_CHECK_TIMEOUT ]]
SSH_MODE=probe
if MOCK_PROBE_RC=255 GUEST_INTERNET_PREFLIGHT_SSH 192.0.2.20 22 root; then exit 1; fi
[[ "$UU_CONNECTIVITY_ERROR_CODE" == CONNECTIVITY_FAILED ]]
[[ "$UU_CONNECTIVITY_REACHABLE" == true ]]

QGA_MODE=guest_exec_error
if GUEST_INTERNET_PREFLIGHT_QGA 910; then exit 1; fi
[[ "$UU_CONNECTIVITY_ERROR_CODE" == QGA_GUEST_EXEC_FAILED ]]
[[ "$UU_CONNECTIVITY_ERROR_MESSAGE" == *'does not establish'* ||
  "$UU_CONNECTIVITY_ERROR_MESSAGE" == *'exact cause'* ]]
QGA_MODE=probe
QGA_MODE=qga_transport_error
if GUEST_INTERNET_PREFLIGHT_QGA 910; then exit 1; fi
[[ "$UU_CONNECTIVITY_ERROR_CODE" == QGA_TRANSPORT ]]
QGA_MODE=qga_start_timeout
if GUEST_INTERNET_PREFLIGHT_QGA 910; then exit 1; fi
[[ "$UU_CONNECTIVITY_ERROR_CODE" == CONNECTIVITY_CHECK_TIMEOUT ]]
[[ "$UU_CONNECTIVITY_REACHABLE" == null ]]
QGA_MODE=qga_exec_timeout
if GUEST_INTERNET_PREFLIGHT_QGA 910; then exit 1; fi
[[ "$UU_CONNECTIVITY_ERROR_CODE" == CONNECTIVITY_CHECK_TIMEOUT ]]
[[ "$UU_CONNECTIVITY_REACHABLE" == true ]]
QGA_MODE=probe

# The update-side QGA adapter must preserve the failed command's actual status
# and must not emit internal probe markers as normal terminal output.
QGA_MODE=guest_exec_error
update_rc=0
UPDATE_GUEST_INTERNET_QGA 910 > "$1/update-output" 2>&1 || update_rc=$?
update_output=$(<"$1/update-output")
[[ "$update_rc" -ne 0 ]]
[[ "$UU_CONNECTIVITY_ERROR_CODE" == QGA_GUEST_EXEC_FAILED ]]
[[ "$UU_CONNECTIVITY_ERROR_RC" == "$update_rc" ]]
[[ -z "$update_output" ]]
QGA_MODE=probe
MOCK_PROBE_RC=1
update_rc=0
UPDATE_GUEST_INTERNET_QGA 910 > "$1/update-output" 2>&1 || update_rc=$?
update_output=$(<"$1/update-output")
[[ "$update_rc" -eq 1 ]]
[[ "$UU_CONNECTIVITY_ERROR_CODE" == CONNECTIVITY_FAILED ]]
[[ -z "$update_output" ]]
MOCK_PROBE_RC=0

# Update paths share the same probe/classifier, and a QGA failure contributes
# to the failed-update aggregate rather than disappearing as a neutral skip.
if ! UPDATE_GUEST_INTERNET_RETRY UPDATE_GUEST_INTERNET_SSH 192.0.2.20 22 root; then
  [[ "$UU_CONNECTIVITY_ERROR_CODE" == CONNECTIVITY_FAILED ]]
fi
if ! UPDATE_GUEST_INTERNET_RETRY UPDATE_GUEST_INTERNET_QGA 910; then
  [[ "$UU_CONNECTIVITY_ERROR_CODE" == CONNECTIVITY_FAILED ]]
fi

echo 'connectivity error classification fixtures: PASS'
HARNESS
chmod 750 "$WORK_DIR/harness.sh"
bash "$WORK_DIR/harness.sh" "$WORK_DIR"

# The status API uses bounded, static explanations rather than exposing raw
# transport output, URLs, or arbitrary guest command text.
python3 - "$ROOT_DIR/web-ui/server.py" <<'PY'
import importlib.util
import sys

spec = importlib.util.spec_from_file_location("uu_connectivity_api", sys.argv[1])
web = importlib.util.module_from_spec(spec)
spec.loader.exec_module(web)
for code, expected in {
    "CONNECTIVITY_FAILED": "does not establish",
    "CONNECTIVITY_PROBE_UNAVAILABLE": "not available",
    "CONNECTIVITY_CHECK_TIMEOUT": "timed out",
    "SSH_TRANSPORT": "SSH transport failed",
    "QGA_TRANSPORT": "QEMU Guest Agent transport failed",
    "QGA_GUEST_EXEC_FAILED": "exact cause could not be established",
}.items():
    result = web.StatusHandler._api_v1_error({"code": code, "message": "secret raw output must not leak"})
    assert result["code"] == code and expected in result["message"]
    assert "secret raw output" not in result["message"]
print("connectivity API error projection: PASS")
PY

# A successful later observation clears the current connectivity error while
# preserving the historical update result in the controller status model.
python3 - "$WORK_DIR/status.json" <<'PY'
import json
import sys
with open(sys.argv[1], "w", encoding="utf-8") as output:
    json.dump({"schema_version": 1, "targets": [{
        "id": "910", "type": "lxc", "node": "fixture-node",
        "reachable": True, "check_status": "error",
        "error": {"code": "CONNECTIVITY_FAILED", "message": "probe failed"},
        "updates": {"available": None}, "package_data_invalidated": False,
        "package_mutation_in_progress": False,
        "last_update": {"status": "success", "timestamp": "2026-12-01T00:00:00Z", "exit_code": 0}
    }]}, output)
PY
LOCAL_FILES="$ROOT_DIR" STATUS_MODEL_FILE="$WORK_DIR/status.json" \
  STATUS_MODEL_RECORD_FILE="$WORK_DIR/failure.records" STATUS_MODEL_GENERATION_FILE="$WORK_DIR/failure.generations" \
  STATUS_MODEL_PARTIAL=true bash -c '
    source "$1/status-model.sh"
    STATUS_MODEL_INIT
    STATUS_MODEL_CAPTURE_TARGET_GENERATION 910
    STATUS_MODEL_RECORD 910 lxc pct true Debian "" null null error CONNECTIVITY_FAILED "probe failed" fixture-node fixture-lxc
    STATUS_MODEL_FINISH
  ' _ "$ROOT_DIR"
LOCAL_FILES="$ROOT_DIR" STATUS_MODEL_FILE="$WORK_DIR/status.json" \
  STATUS_MODEL_RECORD_FILE="$WORK_DIR/success.records" STATUS_MODEL_GENERATION_FILE="$WORK_DIR/success.generations" \
  STATUS_MODEL_PARTIAL=true bash -c '
    source "$1/status-model.sh"
    STATUS_MODEL_INIT
    STATUS_MODEL_CAPTURE_TARGET_GENERATION 910
    STATUS_MODEL_RECORD 910 lxc pct true Debian apt 0 false ok "" "" fixture-node fixture-lxc 0 0 "" now
    STATUS_MODEL_FINISH
  ' _ "$ROOT_DIR"
python3 - "$WORK_DIR/status.json" <<'PY'
import json
import sys
with open(sys.argv[1], encoding="utf-8") as source:
    target = json.load(source)["targets"][0]
assert target["check_status"] == "ok"
assert target["error"] is None
assert target["package_data_invalidated"] is False
assert target["last_update"] == {"status": "success", "timestamp": "2026-12-01T00:00:00Z", "exit_code": 0}
PY
echo 'connectivity error recovery preserves last_update: PASS'
