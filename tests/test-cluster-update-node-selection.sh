#!/usr/bin/env bash
# Exercise the production cluster update dispatcher with canonical cluster
# inventory and the real target-selection rules. No SSH or package operation
# is performed; UPDATE_HOST records the exact node scope it receives.
set -euo pipefail

ROOT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT

awk '/^HOST_UPDATE_START \(\) \{/{copy=1} copy{print} copy && /^}/ {exit}' \
  "$ROOT_DIR/update.sh" > "$WORK_DIR/dispatcher.sh"
awk '/^UPDATE_FINAL_RC\(\) \{/{copy=1} copy{print} copy && /^}/ {exit}' \
  "$ROOT_DIR/update.sh" >> "$WORK_DIR/dispatcher.sh"

cat > "$WORK_DIR/resources.json" <<'JSON'
[
  {"type":"lxc","vmid":105,"node":"node1","name":"local-guest"},
  {"type":"lxc","vmid":191,"node":"node2","name":"remote-guest-a"},
  {"type":"qemu","vmid":210,"node":"node3","name":"remote-guest-b"}
]
JSON

cat > "$WORK_DIR/run.sh" <<'HARNESS'
#!/usr/bin/env bash
set -uo pipefail
WORK_DIR=$1
RULES=$2
WITH_HOST=$3
WITH_LXC=true
WITH_VM=true
HOSTS='192.0.2.11 192.0.2.12 192.0.2.13'
SSH_PORT=22
RICM=false
CHECK_OUTPUT_FILE="$WORK_DIR/check-output"
USE_INTERNAL_TARGET_SELECTION=true
UU_JOB_RUNTIME_MANAGED=true
UU_JOB_WORK_DIR="$WORK_DIR"
export UU_JOB_RUNTIME_MANAGED UU_JOB_WORK_DIR
UU_TARGET_SELECTION_FILE="$WORK_DIR/selection.json"
TARGET_SELECTION_FILE="$UU_TARGET_SELECTION_FILE"
UU_LOCAL_FILES="$WORK_DIR"
LOCAL_FILES="$WORK_DIR"
UPDATE_FAILURE=false
SAFETY_FAILURE=false
UPDATE_WARNING=false
UPDATE_WARNING_RC=10
UPDATE_RESULT_RECORDED=false
REMOTE_TARGET_DISPATCHED=false
UPDATE_SELECTION_NOOP=false
CALLS="$WORK_DIR/calls"
RESERVATIONS="$WORK_DIR/host-reservations"
STATUS_MODEL_FILE="$WORK_DIR/status.json"
cat > "$STATUS_MODEL_FILE" <<'STATUS'
{"schema_version":1,"targets":[
  {"id":"host:node1","type":"host","node":"node1","reachable":true,"check_status":"updates_available","updates":{"available":0},"normal_updates":0,"security_updates":0,"package_checked_at":"2026-12-10T08:00:00Z","package_data_invalidated":false,"package_mutation_in_progress":false,"reboot_required":false},
  {"id":"host:node2","type":"host","node":"node2","reachable":true,"check_status":"updates_available","updates":{"available":229},"normal_updates":171,"security_updates":58,"package_checked_at":"2026-12-10T08:01:00Z","package_data_invalidated":false,"package_mutation_in_progress":false,"reboot_required":true},
  {"id":"host:node3","type":"host","node":"node3","reachable":true,"check_status":"updates_available","updates":{"available":233},"normal_updates":174,"security_updates":59,"package_checked_at":"2026-12-10T08:02:00Z","package_data_invalidated":false,"package_mutation_in_progress":false,"reboot_required":true}
]}
STATUS
status_before=$(sha256sum "$STATUS_MODEL_FILE" | awk '{print $1}')
cp -- "$RULES" "$UU_TARGET_SELECTION_FILE"

cluster_target_node_for_host() {
  case "$1" in
    192.0.2.11) printf node1 ;;
    192.0.2.12) printf node2 ;;
    192.0.2.13) printf node3 ;;
    *) return 1 ;;
  esac
}
cluster_target_resources_json() {
  [[ -r "$WORK_DIR/resources.json" ]] || return 1
  cat "$WORK_DIR/resources.json"
}
INTERNAL_SSH_RESOLVE_NODE() {
  INTERNAL_SSH_HOST=$2
  INTERNAL_SSH_PORT=$3
  INTERNAL_SSH_ENABLED=true
}
INTERNAL_SSH_USE_IDENTITY() { :; }
ssh() { return 0; }
UPDATE_HOST() {
  local skip=${UU_INTERNAL_SKIP_HOST_TARGET:-false}
  printf '%s\t%s\t%s\n' "$HOST_NODE" "$skip" "${UU_SELECTED_GUEST_TARGETS:-}" >> "$CALLS"
  if [[ "$skip" != true ]]; then printf '%s\n' "$HOST_NODE" >> "$RESERVATIONS"; fi
  UPDATE_RESULT_RECORDED=true
  return 0
}

source "$ROOT_DIR/target-selection.sh"
source "$WORK_DIR/dispatcher.sh"
HOST_UPDATE_START
if UPDATE_FINAL_RC 0; then final=0; else final=$?; fi
printf 'final=%s\n' "$final"
printf 'status_before=%s\n' "$status_before"
printf 'status_after=%s\n' "$(sha256sum "$STATUS_MODEL_FILE" | awk '{print $1}')"
HARNESS
chmod +x "$WORK_DIR/run.sh"

run_case() {
  local name=$1 rules=$2 with_host=$3 expected=$4 inventory=${5:-present}
  printf '%s\n' "$rules" > "$WORK_DIR/rules-$name.json"
  mkdir "$WORK_DIR/$name"
  cp -- "$WORK_DIR/dispatcher.sh" "$WORK_DIR/$name/dispatcher.sh"
  cp "$WORK_DIR/resources.json" "$WORK_DIR/$name/resources.json"
  [[ "$inventory" != missing ]] || rm -f -- "$WORK_DIR/$name/resources.json"
  output=$(ROOT_DIR="$ROOT_DIR" bash "$WORK_DIR/run.sh" "$WORK_DIR/$name" "$WORK_DIR/rules-$name.json" "$with_host")
  printf '%s\n' "$output" > "$WORK_DIR/$name/output"
  [[ "$output" == *"final=$expected"* ]]
}

assert_excluded_host_status_unchanged() {
  local case_dir="$1"
  [[ "$(sed -n 's/^status_before=//p' "$case_dir/output")" == \
     "$(sed -n 's/^status_after=//p' "$case_dir/output")" ]]
  python3 - "$case_dir/status.json" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as source:
    records = {item["id"]: item for item in json.load(source)["targets"]}
for node, normal, security, available in (("node2", 171, 58, 229), ("node3", 174, 59, 233)):
    record = records[f"host:{node}"]
    assert record["normal_updates"] == normal
    assert record["security_updates"] == security
    assert record["updates"]["available"] == available
    assert record["package_data_invalidated"] is False
    assert record["package_mutation_in_progress"] is False
    assert record["reboot_required"] is True
PY
}

# Only a local guest is selected: remote nodes do not get workers or host
# reservations, while the local node receives a guest-only scope.
run_case local-only '{"schema_version":1,"update":{"105":"only"}}' true 0
grep -Fxq $'node1\ttrue\t105' "$WORK_DIR/local-only/calls"
[[ $(wc -l < "$WORK_DIR/local-only/calls") -eq 1 ]]
test ! -s "$WORK_DIR/local-only/host-reservations"

# Only the guest on node2 is selected. Nodes 1 and 3 remain untouched and the
# worker boundary marks host as excluded while carrying the exact guest set.
run_case remote-only '{"schema_version":1,"update":{"guest:191":"only"}}' true 0
grep -Fxq $'node2\ttrue\t191' "$WORK_DIR/remote-only/calls"
[[ $(wc -l < "$WORK_DIR/remote-only/calls") -eq 1 ]]
test ! -s "$WORK_DIR/remote-only/host-reservations"
assert_excluded_host_status_unchanged "$WORK_DIR/remote-only"

# The host can be selected while all guests are excluded; only that node gets
# a host mutation scope.
run_case host-only '{"schema_version":1,"update":{"host:node2":"only","guest:105":"exclude","guest:191":"exclude","guest:210":"exclude"}}' true 0
grep -Fxq $'node2\tfalse\t' "$WORK_DIR/host-only/calls"
[[ $(wc -l < "$WORK_DIR/host-only/calls") -eq 1 ]]
grep -Fxq node2 "$WORK_DIR/host-only/host-reservations"

# A completely excluded cluster is a verified no-op: no remote dispatch,
# package invalidation, or fabricated per-node result is created.
run_case excluded '{"schema_version":1,"update":{"host:node1":"exclude","host:node2":"exclude","host:node3":"exclude","105":"exclude","191":"exclude","210":"exclude"}}' true 10
test ! -s "$WORK_DIR/excluded/calls"
test ! -e "$WORK_DIR/excluded/host-reservations"
grep -Fxq 'schema_version=1' "$WORK_DIR/excluded/cluster-selection-noop"
grep -Fxq 'reason=no-selected-targets' "$WORK_DIR/excluded/cluster-selection-noop"
assert_excluded_host_status_unchanged "$WORK_DIR/excluded"

# An unreadable cluster guest inventory must fail closed rather than treating
# every remote node as an empty selection.
run_case missing-inventory '{"schema_version":1,"update":{"191":"only"}}' true 1 missing
test ! -s "$WORK_DIR/missing-inventory/calls"
test ! -e "$WORK_DIR/missing-inventory/host-reservations"

echo 'cluster update node selection tests: PASS'
