#!/usr/bin/env bash
# Exercise the UI/API remote staging command, systemd environment handoff, and
# the production updater self-check guard without SSH, systemd, or mutations.
# shellcheck disable=SC2034 # Production remote_update_job consumes these fixture globals.
set -euo pipefail

ROOT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT
grep -Fq 'str(self.server.cli), "update-node", action_target' "$ROOT_DIR/web-ui/server.py" || {
  echo 'Web UI node-update endpoint no longer dispatches through update-node' >&2
  exit 1
}
mkdir -p "$WORK_DIR/controller" "$WORK_DIR/worker" "$WORK_DIR/bin" \
  "$WORK_DIR/jobs" "$WORK_DIR/worker/temp"

for file in job-runner.sh update.sh update.conf product-metadata.sh; do
  printf '#!/usr/bin/env bash\nexit 0\n' > "$WORK_DIR/controller/$file"
  chmod 750 "$WORK_DIR/controller/$file"
done
cp "$ROOT_DIR/status-model.sh" "$WORK_DIR/controller/status-model.sh"
chmod 640 "$WORK_DIR/controller/status-model.sh"

cat > "$WORK_DIR/controller/record-runner" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$UU_RECORD_CALLS"
EOF
chmod 750 "$WORK_DIR/controller/record-runner"

cat > "$WORK_DIR/bin/ssh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
command=${!#}
printf '%s\n' "$command" >> "$UU_REMOTE_COMMANDS"
case "$command" in
  *'exec /usr/bin/env'*)
    printf 'Update job started\nTarget: host\nJob: ultimate-updater-update-host-ui-fixture\n'
    ;;
esac
EOF
cat > "$WORK_DIR/bin/scp" <<'EOF'
#!/usr/bin/env bash
source_file="${@: -2:1}"
destination="${@: -1}"
case "$destination" in
  *controller-status-context.json)
    cp -- "$source_file" "$UU_CAPTURE_CONTEXT"
    ;;
esac
exit 0
EOF
cat > "$WORK_DIR/bin/systemd-run" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$UU_SYSTEMD_ARGS"
EOF
cat > "$WORK_DIR/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
cat > "$WORK_DIR/bin/systemd" <<'EOF'
#!/usr/bin/env bash
printf 'systemd 252\n'
EOF
chmod 750 "$WORK_DIR/bin/ssh" "$WORK_DIR/bin/scp" \
  "$WORK_DIR/bin/systemd-run" "$WORK_DIR/bin/systemctl" "$WORK_DIR/bin/systemd"

# Load the same remote_update_job() called by the CLI's update-node route.
export UU_LOCAL_FILES="$WORK_DIR/controller"
export UU_REMOTE_COMMANDS="$WORK_DIR/remote.commands"
export UU_RECORD_CALLS="$WORK_DIR/record.calls"
export UU_CAPTURE_CONTEXT="$WORK_DIR/captured-context.json"
export PATH="$WORK_DIR/bin:$PATH"
source "$ROOT_DIR/ultimate-updater" help >/dev/null 2>&1
JOB_RUNNER="$WORK_DIR/controller/record-runner"
UPDATE_SCRIPT="$WORK_DIR/controller/update.sh"
STATUS_FILE="$WORK_DIR/controller/status.json"
REMOTE_NODE_ARGS=()
REMOTE_NODE_USER=root
REMOTE_NODE_PORT=22
REMOTE_UPDATE_OPERATION_ID=uu-op-fixture-20261205T120000-1
python3 - "$STATUS_FILE" "$REMOTE_UPDATE_OPERATION_ID" <<'PY'
import json, sys
with open(sys.argv[1], "w", encoding="utf-8") as output:
    json.dump({"schema_version": 1, "targets": [{
        "id": "host:node3", "type": "host", "node": "node3",
        "package_data_invalidated": True,
        "package_data_invalidated_at": "2026-12-05T12:00:00Z",
        "package_mutation_generation": 1,
        "package_mutation_in_progress": True,
        "package_mutation_operation_id": sys.argv[2],
    }]}, output)
    output.write("\n")
PY
remote_update_job host node-node3 node3 192.0.2.33 \
  uu-op-fixture-20261205T120000-1 > "$WORK_DIR/dispatch.out"
python3 - "$UU_CAPTURE_CONTEXT" "$REMOTE_UPDATE_OPERATION_ID" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as source:
    payload=json.load(source)
assert len(payload["targets"]) == 1
record=payload["targets"][0]
assert record["id"] == "host:node3" and record["node"] == "node3"
assert record["type"] == "host"
assert record["package_mutation_operation_id"] == sys.argv[2]
assert record["package_mutation_in_progress"] is True
assert record["package_data_invalidated"] is True
assert record["package_mutation_generation"] == 1
assert set(record) == {
    "id", "type", "node", "package_mutation_generation",
    "package_mutation_in_progress", "package_mutation_operation_id",
    "package_data_invalidated", "package_data_invalidated_at",
}
PY

grep -Fq 'UU_TEMPORARY_WORKER=true' "$WORK_DIR/remote.commands" || {
  echo 'UI/API remote start command omitted the temporary-worker marker' >&2
  exit 1
}
grep -Fq 'UU_UPDATE_SCOPE=host' "$WORK_DIR/remote.commands"
grep -Fq '/job-runner.sh start ' "$WORK_DIR/remote.commands"
grep -Fq '/update.sh host' "$WORK_DIR/remote.commands"

# Extract the production self-update and host argument functions for the
# temporary worker. Test fakes replace only network/system/package operations.
python3 - "$ROOT_DIR/update.sh" "$WORK_DIR/update-functions.sh" <<'PY'
import re
import sys
from pathlib import Path

source = Path(sys.argv[1]).read_text(encoding="utf-8")
names = (
    "UPDATER_SELF_UPDATE_DISABLED",
    "RUN_DOWNLOADED_INSTALLER",
    "CLEAR_UPDATE_HEADER",
    "HEADER_INFO",
    "RUN_BRANCH_UPDATE",
    "SHOW_UPDATE_NOTICE",
    "VERSION_CHECK",
    "SAME_INSTALLED_TARGET_IDENTITY",
    "UPDATE",
    "ARGUMENTS",
)
functions = []
for name in names:
    match = re.search(r"(?m)^" + re.escape(name) + r"\s*\(\)\s*\{.*?^\}", source, re.DOTALL)
    assert match, f"missing production function {name}"
    functions.append(match.group(0))
Path(sys.argv[2]).write_text("\n\n".join(functions) + "\n", encoding="utf-8")
PY

# A root guard is the only production line adapted in this test copy: the
# real systemd-run invocation and job-runner logic remain intact.
awk '/Starting update jobs requires root/ { print "  :"; next } { print }' \
  "$ROOT_DIR/job-runner.sh" > "$WORK_DIR/worker/job-runner.sh"
chmod 750 "$WORK_DIR/worker/job-runner.sh"
touch "$WORK_DIR/worker/update.conf" "$WORK_DIR/worker/temp/post-update-status.rc"
cat > "$WORK_DIR/worker/check-updates.sh" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod 750 "$WORK_DIR/worker/check-updates.sh"

cat > "$WORK_DIR/worker/update.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
source "$UU_TEST_FUNCTIONS"
LOCAL_FILES="$UU_LOCAL_FILES"
WORK_DIR="$UU_TEST_ROOT"
FETCH_CALLS="$WORK_DIR/fetch.calls"
DOWNLOAD_CALLS="$WORK_DIR/download.calls"
HOST_UPDATE_CALLS="$WORK_DIR/host-update.calls"
TEST_INSTALLER_MARKER="$WORK_DIR/installer.marker"
CHECK_ROOT() { :; }
CHECK_INTERNET() { :; }
EFFECTIVE_HEADLESS() { return 1; }
API_UPDATE_TARGET_IDENTITY_GUARD() { return 0; }
UPDATE_HOST_ITSELF() { printf 'host-package-update\n' >> "$HOST_UPDATE_CALLS"; }
CHECK_EXTERNAL_RELEASE_PIN() { return 0; }
version_is_less() { [[ "$1" != "$2" && "$1" < "$2" ]]; }
FETCH_REMOTE_VERSION() {
  printf '%s\n' "$1" >> "$FETCH_CALLS"
  printf '9.9\n'
}
FETCH_REMOTE_COMMIT() { printf '0123456789abcdef0123456789abcdef01234567\n'; }
FETCH_REMOTE_BETA() { printf '5\n'; }
DOWNLOAD_SHELL_FILE() {
  printf '%s\n' "$1" >> "$DOWNLOAD_CALLS"
  printf '#!/usr/bin/env bash\nprintf installer > %q\n' "$TEST_INSTALLER_MARKER" > "$WORK_DIR/mock-installer.sh"
  chmod 700 "$WORK_DIR/mock-installer.sh"
  printf '%s\n' "$WORK_DIR/mock-installer.sh"
}
CHECK_ROOT=true
HOSTNAME=node3
IP=192.0.2.33
MODE='  Host  '
INFO=true
CHECK_VERSION=true
RICM=false
WITH_HOST=true
WITH_LXC=false
WITH_VM=false
EXIT_ON_ERROR=true
UU_UPDATE_SCOPE=host
INSTALLED_VERSION=5.2
INSTALLED_BUILD_IDENTITY='5.2 Beta 4'
INSTALLED_BRANCH=beta
INSTALLED_COMMIT=0123456789abcdef0123456789abcdef01234567
INSTALLED_BETA=4
BRANCH=beta
EXPLICIT_BRANCH=false
UU_NONINTERACTIVE=true
ARGUMENTS host > "$WORK_DIR/worker.output" 2>&1
EOF
chmod 750 "$WORK_DIR/worker/update.sh"

cat > "$WORK_DIR/bin/systemd-run" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$UU_SYSTEMD_ARGS"
printf 'Running as unit: fixture-unit\n'
EOF
chmod 750 "$WORK_DIR/bin/systemd-run"

UU_TEST_FUNCTIONS="$WORK_DIR/update-functions.sh" UU_TEST_ROOT="$WORK_DIR" \
UU_SYSTEMD_ARGS="$WORK_DIR/systemd.args" UU_JOB_STATE_DIR="$WORK_DIR/jobs" \
UU_LOCAL_FILES="$WORK_DIR/worker" UU_REMOTE_WORK_DIR="$WORK_DIR/worker" \
UU_UPDATE_SCOPE=host UU_TEMPORARY_WORKER=true PATH="$WORK_DIR/bin:$PATH" \
  "$WORK_DIR/worker/job-runner.sh" start "$WORK_DIR/worker/update.sh" host >/dev/null
grep -Fqx -- '--setenv=UU_TEMPORARY_WORKER=true' "$WORK_DIR/systemd.args" || {
  echo 'job-runner did not export the temporary-worker marker to systemd' >&2
  exit 1
}

# A normal controller-local job must not gain the temporary-worker marker.
UU_SYSTEMD_ARGS="$WORK_DIR/controller-systemd.args" \
UU_JOB_STATE_DIR="$WORK_DIR/controller-jobs" UU_LOCAL_FILES="$WORK_DIR/controller" \
UU_UPDATE_SCOPE=host PATH="$WORK_DIR/bin:$PATH" \
  "$WORK_DIR/worker/job-runner.sh" start "$WORK_DIR/worker/update.sh" host >/dev/null
if grep -Fq -- '--setenv=UU_TEMPORARY_WORKER=true' "$WORK_DIR/controller-systemd.args"; then
  echo 'controller-local job was incorrectly marked as a temporary worker' >&2
  exit 1
fi

unit=$(basename -- "$(find "$WORK_DIR/jobs" -maxdepth 1 -name '*.state' -print -quit)")
unit=${unit%.state}
[[ -n "$unit" ]]
# This is the environment systemd received from the captured setenv argument.
UU_TEST_FUNCTIONS="$WORK_DIR/update-functions.sh" UU_TEST_ROOT="$WORK_DIR" \
UU_JOB_STATE_DIR="$WORK_DIR/jobs" UU_LOCAL_FILES="$WORK_DIR/worker" \
UU_REMOTE_WORK_DIR="$WORK_DIR/worker" UU_UPDATE_SCOPE=host \
UU_TEMPORARY_WORKER=true PATH="$WORK_DIR/bin:$PATH" \
  "$WORK_DIR/worker/job-runner.sh" run "$unit" host "$WORK_DIR/worker/update.sh" \
  > "$WORK_DIR/job-run.output" 2>&1

[[ -s "$WORK_DIR/host-update.calls" ]] || {
  echo 'remote host package-update path did not run' >&2
  cat "$WORK_DIR/job-run.output" >&2
  exit 1
}
[[ ! -s "$WORK_DIR/fetch.calls" ]] || { echo 'temporary worker performed a version fetch' >&2; exit 1; }
[[ ! -s "$WORK_DIR/download.calls" && ! -e "$WORK_DIR/installer.marker" ]] || {
  echo 'temporary worker downloaded or ran an updater installer' >&2
  exit 1
}
if grep -Fq 'A newer version is available' "$WORK_DIR/worker.output" ||
   grep -Fq 'Want to update The Ultimate Updater first?' "$WORK_DIR/worker.output"; then
  echo 'temporary worker displayed an updater self-update notice' >&2
  exit 1
fi

echo 'UI remote host update self-update suppression: PASS'
