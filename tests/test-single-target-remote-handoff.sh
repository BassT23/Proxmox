#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT

awk '/^DISPATCH_SINGLE_TARGET_REMOTE\(\)/,/^}/' "$ROOT_DIR/update.sh" > "$WORK_DIR/dispatcher.sh"
awk '/^ARGUMENTS \(\)/{capture=1} /^# Usage$/{if(capture) exit} capture{print}' \
  "$ROOT_DIR/update.sh" > "$WORK_DIR/arguments.sh"

mkdir -p "$WORK_DIR/controller"
cat > "$WORK_DIR/controller/ultimate-updater" <<'DISPATCHER'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" > "$DISPATCH_LOG"
printf 'UU_NONINTERACTIVE=%s\n' "${UU_NONINTERACTIVE:-}" >> "$DISPATCH_LOG"
exit "${DISPATCH_RC:-0}"
DISPATCHER
chmod 750 "$WORK_DIR/controller/ultimate-updater"

cat > "$WORK_DIR/harness.sh" <<'HARNESS'
#!/usr/bin/env bash
set -euo pipefail

LOCAL_FILES="$1"
DISPATCH_LOG="$2"
export LOCAL_FILES DISPATCH_LOG UU_CLUSTER_RESOURCES_JSON='fixture'
COMMAND=false
SINGLE_UPDATE=false
HEADLESS=true
EXIT_ON_ERROR=true
REMOTE_TARGET_DISPATCHED=false
ONLY=''
MODE=''
HEADER_INFO() { :; }
CONTAINER_UPDATE_START() { :; }
VM_UPDATE_START() { :; }
USAGE() { :; }
API_UPDATE_TARGET_IDENTITY_GUARD() { return 0; }
cluster_target_resolve() {
  CLUSTER_TARGET_KIND=container
  CLUSTER_TARGET_LOCAL=false
  CLUSTER_TARGET_NODE=node2
  CLUSTER_TARGET_HOST=node2-transport
  return 0
}
source "$3"
source "$4"

ARGUMENTS 123456
[[ "$REMOTE_TARGET_DISPATCHED" == true ]]
[[ "$(sed -n '1p' "$DISPATCH_LOG")" == 'update 123456' ]]
grep -Fxq 'UU_NONINTERACTIVE=true' "$DISPATCH_LOG"

: > "$DISPATCH_LOG"
REMOTE_TARGET_DISPATCHED=false
DISPATCH_RC=6
export DISPATCH_RC
set +e
ARGUMENTS 123456
rc=$?
set -e
if [[ "$rc" -eq 0 ]]; then
  printf 'failed remote handoff was accepted\n' >&2
  exit 1
fi
[[ "$rc" -eq 6 ]]

echo 'single-target remote handoff tests: PASS'
HARNESS
chmod 750 "$WORK_DIR/harness.sh"

# The extracted dispatcher is sourced after the extracted argument function;
# this keeps the test tied to the production handoff helper without invoking
# any SSH, job runner, package manager, or Proxmox command.
bash "$WORK_DIR/harness.sh" "$WORK_DIR/controller" "$WORK_DIR/dispatch.log" \
  "$WORK_DIR/arguments.sh" "$WORK_DIR/dispatcher.sh"

# The legacy path must not retain its old direct call to a pre-installed
# /etc/ultimate-updater/job-runner.sh. The actual streamed staging path remains
# covered by the existing remote-update fixtures.
if grep -Fq '/etc/ultimate-updater/job-runner.sh' "$ROOT_DIR/update.sh"; then
  printf 'legacy direct remote job-runner path remains in update.sh\n' >&2
  exit 1
fi
grep -Fq 'DISPATCH_SINGLE_TARGET_REMOTE "$ARGUMENT"' "$ROOT_DIR/update.sh"
grep -Fq 'remote_update_job "$target" "$target"' "$ROOT_DIR/ultimate-updater"

echo 'single-target remote handoff source guards: PASS'
