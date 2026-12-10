#!/usr/bin/env bash
# Exercise the real UPDATE_HOST handoff for a remote node whose host target is
# excluded but whose selected guests must still be updated.
set -euo pipefail

ROOT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT

awk '/^MARK_PACKAGE_DATA_INVALIDATED\(\) \{/{copy=1} /^CLEAR_PACKAGE_MUTATION_RESERVATIONS\(\) \{/{if(copy) exit} copy' \
  "$ROOT_DIR/update.sh" > "$WORK_DIR/functions.sh"
awk '/^UPDATE_HOST \(\) \{/{copy=1} copy{print} copy && /^}/ {exit}' \
  "$ROOT_DIR/update.sh" >> "$WORK_DIR/functions.sh"

cat > "$WORK_DIR/run.sh" <<'HARNESS'
#!/usr/bin/env bash
set -uo pipefail
ROOT_DIR=$1
WORK_DIR=$2
IDENTITY_MODE=${3:-valid}
export LOCAL_FILES="$WORK_DIR/local" UU_LOCAL_FILES="$WORK_DIR/local"
mkdir -p "$LOCAL_FILES/VMs" "$LOCAL_FILES/exit"
touch "$LOCAL_FILES/update-extras.sh" "$LOCAL_FILES/update.conf" "$LOCAL_FILES/product-metadata.sh"
STATUS_MODEL_FILE="$WORK_DIR/status.json"
printf '%s\n' '{"schema_version":1,"targets":[{"id":"host:node2","type":"host","node":"node2","updates":{"available":4},"normal_updates":3,"security_updates":1,"package_data_invalidated":false,"package_mutation_in_progress":false,"reboot_required":true}]}' > "$STATUS_MODEL_FILE"
before=$(sha256sum "$STATUS_MODEL_FILE" | awk '{print $1}')
HOST_NODE=node2
HOST=192.0.2.12
LOCAL_ADDRESS=192.0.2.11
USE_INTERNAL_TARGET_SELECTION=false
SSH_PORT=22
WELCOME_SCREEN=false
WITH_HOST=true
UPDATE_FAILURE=false
UPDATE_WARNING_RC=10
SCRIPT_DIR=$ROOT_DIR
REMOTE_UPDATE_STATUS=
MARKS="$WORK_DIR/marks"
SSH_LOG="$WORK_DIR/ssh.log"
RUNNER_LOG="$WORK_DIR/runner.log"
export MARKS SSH_LOG RUNNER_LOG WORK_DIR STATUS_MODEL_FILE
source "$WORK_DIR/functions.sh"

cat > "$LOCAL_FILES/job-runner.sh" <<'RUNNER'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$RUNNER_LOG"
exit 0
RUNNER
chmod +x "$LOCAL_FILES/job-runner.sh"

hostname() { [[ "${1:-}" != -i ]] || printf '%s\n' "$LOCAL_ADDRESS"; }
cluster_target_local_node() { printf node1; }
cluster_target_resolve() {
  case "$1" in
    191) CLUSTER_TARGET_KIND=container; CLUSTER_TARGET_NODE=node2 ;;
    210)
      CLUSTER_TARGET_KIND=vm
      [[ "$IDENTITY_MODE" == valid ]] && CLUSTER_TARGET_NODE=node2 || CLUSTER_TARGET_NODE=node3
      ;;
    *) return 1 ;;
  esac
}
STATUS_MODEL_NEW_OPERATION_ID() { printf 'uu-op-cluster-20261210T120000-test\n'; }
REQUIRE_PACKAGE_DATA_INVALIDATION() { return 0; }
MARK_PACKAGE_DATA_INVALIDATED() {
  printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" >> "$MARKS"
}
ssh() { printf '%s\n' "$*" >> "$SSH_LOG"; return 0; }
scp() { return 0; }
EFFECTIVE_HEADLESS() { return 0; }

UU_INTERNAL_SKIP_HOST_TARGET=true
UU_SELECTED_GUEST_TARGETS='191,210'
UU_SELECTED_GUEST_KINDS='191:lxc,210:vm'
export UU_INTERNAL_SKIP_HOST_TARGET UU_SELECTED_GUEST_TARGETS UU_SELECTED_GUEST_KINDS
if UPDATE_HOST "$HOST"; then rc=0; else rc=$?; fi
after=$(sha256sum "$STATUS_MODEL_FILE" | awk '{print $1}')
printf 'rc=%s\nbefore=%s\nafter=%s\n' "$rc" "$before" "$after"
HARNESS

chmod +x "$WORK_DIR/run.sh"

mkdir "$WORK_DIR/valid"
cp "$WORK_DIR/functions.sh" "$WORK_DIR/valid/functions.sh"
valid_output=$(bash "$WORK_DIR/run.sh" "$ROOT_DIR" "$WORK_DIR/valid" valid)
grep -Fq $'191\tlxc\tnode2\tuu-op-cluster-20261210T120000-test' "$WORK_DIR/valid/marks"
grep -Fq $'210\tvm\tnode2\tuu-op-cluster-20261210T120000-test' "$WORK_DIR/valid/marks"
[[ $(wc -l < "$WORK_DIR/valid/marks") -eq 2 ]]
grep -Fq 'record-remote ' "$WORK_DIR/valid/runner.log"
grep -Fq 'selected-guests 191,210' "$WORK_DIR/valid/runner.log"
grep -Fq 'UU_SELECTED_GUEST_DISPATCH=true' "$WORK_DIR/valid/ssh.log"
grep -Fq 'UU_SELECTED_GUEST_TARGETS=191\,210' "$WORK_DIR/valid/ssh.log"
grep -Fq 'UU_SELECTED_GUEST_KINDS=191:lxc\,210:vm' "$WORK_DIR/valid/ssh.log"
grep -Fq 'UU_PACKAGE_MUTATION_OPERATION_ID=uu-op-cluster-20261210T120000-test' "$WORK_DIR/valid/ssh.log" || {
  cat "$WORK_DIR/valid/ssh.log" >&2
  exit 1
}
grep -Fq 'before=' <<< "$valid_output"
[[ "$(sed -n 's/^before=//p' <<< "$valid_output")" == "$(sed -n 's/^after=//p' <<< "$valid_output")" ]]
if grep -Fq 'host:node2' "$WORK_DIR/valid/marks"; then
  echo 'guest-only dispatch must not invalidate the excluded host record' >&2
  exit 1
fi

# A selected guest whose current cluster identity moved to another node must
# reject the whole dispatch before any package reservation or remote worker.
mkdir "$WORK_DIR/mismatch"
cp "$WORK_DIR/functions.sh" "$WORK_DIR/mismatch/functions.sh"
mismatch_output=$(bash "$WORK_DIR/run.sh" "$ROOT_DIR" "$WORK_DIR/mismatch" mismatch)
grep -Fq 'rc=46' <<< "$mismatch_output"
test ! -s "$WORK_DIR/mismatch/marks"
test ! -s "$WORK_DIR/mismatch/runner.log"

echo 'cluster selected-guest dispatch tests: PASS'
