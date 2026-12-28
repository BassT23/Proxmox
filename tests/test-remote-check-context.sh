#!/bin/bash
set -euo pipefail

ROOT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT
mkdir -p "$WORK_DIR/local"
printf 'commit="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"\n' > "$WORK_DIR/local/build-metadata"
touch "$WORK_DIR/local/update.conf"
cat > "$WORK_DIR/job-runner" <<'RUNNER'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$PERSIST_LOG"
RUNNER
chmod 750 "$WORK_DIR/job-runner"

sed -n '/^remote_target_check_collect_diagnostics() /,/^remote_target_update() /{ /^remote_target_update() /!p; }' \
  "$ROOT_DIR/ultimate-updater" > "$WORK_DIR/remote-check.sh"

cat > "$WORK_DIR/harness.sh" <<'HARNESS'
#!/bin/bash
set -euo pipefail

ROOT_DIR=$1
WORK_DIR=$2
LOCAL_FILES="$WORK_DIR/local"
SCRIPT_DIR="$ROOT_DIR"
JOB_RUNNER="$WORK_DIR/job-runner"
UU_JOB_UNIT=ultimate-updater-check-930-test
export PERSIST_LOG="$WORK_DIR/provenance.log"
CHECK_SCRIPT="$ROOT_DIR/check-updates.sh"
STATUS_MODEL_SCRIPT="$ROOT_DIR/status-model.sh"
CLUSTER_TARGET_SCRIPT="$ROOT_DIR/cluster-target.sh"
STATUS_MODEL_FILE="$WORK_DIR/status.json"
STATUS_MODEL_RECORD_FILE="$WORK_DIR/status.records"
REMOTE_NODE_ARGS=()
UU_JOB_SOURCE=initial-inventory
UU_NONINTERACTIVE=true
UU_SCHEDULED_CHECK=false
UU_API_ACTION=check
UU_API_EXPECTED_TARGET_ID=930
UU_API_EXPECTED_TARGET_KIND=lxc
UU_API_EXPECTED_TARGET_NODE=node2
UU_API_EXPECTED_TARGET_LOCAL=false
REMOTE_COMMAND_CAPTURE=""
TIMEOUT_WITH_ARTIFACT=false
IMPORT_COUNT=0
IMPORT_ARGS=""
ERROR_RECORD=""

resolve_remote_node_transport() {
  REMOTE_NODE_HOST=remote-test-node
  REMOTE_NODE_PORT=22
  REMOTE_NODE_USER=root
  REMOTE_NODE_ARGS=()
  return 0
}

scp() { return 0; }
ssh() {
  local command="${!#}"
  if [[ "$command" == mkdir\ -m\ 700* || "$command" == mkdir\ -p* || "$command" == rm\ -rf* ]]; then
    return 0
  fi
  if [[ "$command" == *'bash -s -- ccontainer 930'* ]]; then
    REMOTE_COMMAND_CAPTURE="$command"
    bash -n -c "$REMOTE_COMMAND_CAPTURE"
    printf 'REMOTE_WORKER_PROVENANCE target=930 kind=lxc owner_node=node2 controller_commit=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa remote_installed_commit=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb worker_commit=cccccccccccccccccccccccccccccccccccccccc\n' >&2
    printf 'REMOTE_TARGET_CHECK_PHASE target=930 phase=qga_osinfo_end rc=0\n' >&2
    printf '{"schema_version":1,"targets":[{"id":"930","type":"lxc","transport":"ssh","reachable":true,"check_status":"ok"}]}\n'
    return 0
  fi
  if [[ "$command" == *'bash -s -- cvm 931'* ]]; then
    REMOTE_COMMAND_CAPTURE="$command"
    bash -n -c "$REMOTE_COMMAND_CAPTURE"
    printf 'REMOTE_WORKER_PROVENANCE target=931 kind=vm owner_node=node2 controller_commit=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa remote_installed_commit=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb worker_commit=dddddddddddddddddddddddddddddddddddddddd\n' >&2
    printf '{"schema_version":1,"targets":[{"id":"931","type":"vm","transport":"qga","reachable":true,"check_status":"ok"}]}\n'
    return 0
  fi
  if [[ "$command" == *'grep -E "^(REMOTE_TARGET_CHECK_PHASE|REMOTE_WORKER_PROVENANCE) "'* ]]; then
    printf 'REMOTE_WORKER_PROVENANCE target=930 kind=lxc owner_node=node2 controller_commit=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa remote_installed_commit=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb worker_commit=cccccccccccccccccccccccccccccccccccccccc\n'
    printf 'REMOTE_WORKER_PROVENANCE target=931 kind=vm owner_node=node2 controller_commit=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa remote_installed_commit=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb worker_commit=dddddddddddddddddddddddddddddddddddddddd\n'
    printf 'REMOTE_TARGET_CHECK_PHASE target=930 phase=qga_osinfo_end rc=124\n'
    return 0
  fi
  if [[ "$command" == *'REMOTE_TARGET_CHECK_PROCESS_COUNT='* ]]; then
    printf 'REMOTE_TARGET_CHECK_PROCESS_COUNT=0\n'
    return 0
  fi
  if [[ "$command" == *'python3 -c '* ]]; then return 0; fi
  REMOTE_COMMAND_CAPTURE="$command"
  bash -n -c "$REMOTE_COMMAND_CAPTURE"
  printf '{"schema_version":1,"targets":[{"id":"930","type":"lxc","transport":"ssh","reachable":true,"check_status":"ok"}]}\n'
}
timeout() {
  local duration=$1
  shift
  "$@" || return $?
  if [[ "$TIMEOUT_WITH_ARTIFACT" == true && "$duration" == 300 ]]; then return 124; fi
  return 0
}
STATUS_MODEL_INIT() { : > "$STATUS_MODEL_RECORD_FILE"; }
STATUS_MODEL_RECORD() { ERROR_RECORD="$*"; }
STATUS_MODEL_IMPORT_FILE() { IMPORT_COUNT=$((IMPORT_COUNT + 1)); IMPORT_ARGS="$*"; return 0; }
single_check_result() { return 0; }
finish_partial_status() { return 0; }
record_remote_target_error() { ERROR_RECORD="$*"; return "${6:-1}"; }

source "$WORK_DIR/remote-check.sh"
remote_target_check 930 container node2 ignored-host

[[ "$REMOTE_COMMAND_CAPTURE" == *'UU_JOB_SOURCE=initial-inventory'* ]]
[[ "$REMOTE_COMMAND_CAPTURE" == *'UU_NONINTERACTIVE=true'* ]]
[[ "$REMOTE_COMMAND_CAPTURE" == *'UU_SCHEDULED_CHECK=false'* ]]
[[ "$REMOTE_COMMAND_CAPTURE" == *'UU_API_ACTION=check'* ]]
[[ "$REMOTE_COMMAND_CAPTURE" == *'UU_API_EXPECTED_TARGET_ID=930'* ]]
[[ "$REMOTE_COMMAND_CAPTURE" == *'UU_API_EXPECTED_TARGET_KIND=lxc'* ]]
[[ "$REMOTE_COMMAND_CAPTURE" == *'UU_API_EXPECTED_TARGET_NODE=node2'* ]]
[[ "$REMOTE_COMMAND_CAPTURE" == *'UU_API_EXPECTED_TARGET_LOCAL=remote'* ]]
[[ "$REMOTE_COMMAND_CAPTURE" == *'STATUS_MODEL_DIAGNOSTICS_FILE='* ]]
[[ "$REMOTE_COMMAND_CAPTURE" == *'UU_REMOTE_TARGET_CHECK_DIAGNOSTICS=true'* ]]
[[ "$REMOTE_COMMAND_CAPTURE" == *'UU_REMOTE_TARGET_CHECK_TARGET_ID=930'* ]]
[[ "$REMOTE_COMMAND_CAPTURE" == *'UU_REMOTE_TARGET_CHECK_TARGET_KIND=lxc'* ]]
[[ "$REMOTE_COMMAND_CAPTURE" == *'UU_REMOTE_TARGET_CHECK_TARGET_NODE=node2'* ]]
[[ "$REMOTE_COMMAND_CAPTURE" == *'export UU_REMOTE_TARGET_CHECK_QUIESCENCE=true'* ]]
[[ "$REMOTE_COMMAND_CAPTURE" == *'UU_CONTROLLER_COMMIT=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'* ]]
[[ "$REMOTE_COMMAND_CAPTURE" == *'UU_WORKER_BUILD_METADATA='*'/build-metadata'* ]]
[[ "$REMOTE_COMMAND_CAPTURE" != *'UU_WORKER_COMMIT='* ]]
[[ "$REMOTE_COMMAND_CAPTURE" == *'bash -s -- ccontainer 930 >/dev/null 2>'* ]]
[[ "$REMOTE_COMMAND_CAPTURE" == *'cat '*'/status.json'* ]]
[[ "$REMOTE_COMMAND_CAPTURE" == *'REMOTE_TARGET_CHECK_PHASE|REMOTE_WORKER_PROVENANCE'* ]]
[[ "$REMOTE_COMMAND_CAPTURE" != *'rm -rf -- /tmp/ultimate-updater-check-target-'* ]]
status_file=$(sed -nE 's/.*STATUS_MODEL_FILE=([^ ]+).*/\1/p' <<< "$REMOTE_COMMAND_CAPTURE")
status_model_file=$(sed -nE 's/.*STATUS_MODEL_SCRIPT=([^ ]+).*/\1/p' <<< "$REMOTE_COMMAND_CAPTURE")
status_file=${status_file%;}
status_model_file=${status_model_file%;}
[[ "$status_file" == /tmp/ultimate-updater-check-target-*/status.json ]] || {
  printf 'unexpected remote status path: %s\n' "$status_file" >&2; exit 1;
}
[[ "$status_model_file" == "${status_file%/status.json}/status-model.sh" ]] || {
  printf 'remote status model path does not match artifact: %s vs %s\n' "$status_model_file" "$status_file" >&2; exit 1;
}
[[ "$IMPORT_ARGS" == *'remote-target-check 930 lxc node2' ]] || {
  printf 'remote status import did not receive target identity context: %s\n' "$IMPORT_ARGS" >&2; exit 1;
}
grep -Fq '930 lxc node2 none aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb cccccccccccccccccccccccccccccccccccccccc' "$PERSIST_LOG"
[[ "$REMOTE_COMMAND_CAPTURE" == *"if [[ -f $status_model_file ]]; then STATUS_MODEL_NODE=node2; STATUS_MODEL_FILE=$status_file;"* ]] || {
  printf 'status finalizer does not test the staged status-model script\n' >&2; exit 1;
}

# The same production dispatcher must stage the shared status-model helper for
# remote VM workers and preserve the VM-specific target identity in handback.
UU_API_EXPECTED_TARGET_ID=931
UU_API_EXPECTED_TARGET_KIND=vm
IMPORT_ARGS=""
remote_target_check 931 vm node2 ignored-host
[[ "$REMOTE_COMMAND_CAPTURE" == *'UU_API_EXPECTED_TARGET_ID=931'* ]]
[[ "$REMOTE_COMMAND_CAPTURE" == *'UU_API_EXPECTED_TARGET_KIND=vm'* ]]
[[ "$REMOTE_COMMAND_CAPTURE" == *'UU_REMOTE_TARGET_CHECK_TARGET_KIND=vm'* ]]
[[ "$REMOTE_COMMAND_CAPTURE" == *'bash -s -- cvm 931 >/dev/null 2>'* ]]
[[ "$IMPORT_ARGS" == *'remote-target-check 931 vm node2' ]] || {
  printf 'remote VM status import did not receive target identity context: %s\n' "$IMPORT_ARGS" >&2
  exit 1
}
grep -Fq '931 vm node2 none aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb dddddddddddddddddddddddddddddddddddddddd' "$PERSIST_LOG"

TIMEOUT_WITH_ARTIFACT=true
UU_API_EXPECTED_TARGET_ID=930
UU_API_EXPECTED_TARGET_KIND=lxc
IMPORT_COUNT=0
if remote_target_check 930 container node2 ignored-host; then
  echo 'a timed-out remote check with a nonempty artifact was accepted' >&2
  exit 1
else
  rc=$?
fi
[[ "$rc" -eq 124 ]]
[[ "$IMPORT_COUNT" -eq 0 ]]
[[ "$ERROR_RECORD" == *REMOTE_CHECK_TIMEOUT* ]]
[[ "$ERROR_RECORD" == *'Remote guest check timed out on node node2'* ]]
HARNESS

chmod 750 "$WORK_DIR/harness.sh"
bash "$WORK_DIR/harness.sh" "$ROOT_DIR" "$WORK_DIR"

echo 'remote API check context propagation: PASS'
