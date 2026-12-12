#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT
mkdir -p "$WORK_DIR/bin" "$WORK_DIR/local/exit"

operation_id=uu-op-fixture-20261206T093800-1
cat > "$WORK_DIR/local/status.json" <<JSON
{"schema_version":1,"targets":[{"id":"host:node3","type":"host","node":"node3",
"package_data_invalidated":true,"package_mutation_in_progress":true,
"package_mutation_generation":1,"package_mutation_operation_id":"$operation_id",
"package_data_invalidated_at":"2026-12-06T09:38:00Z"}]}
JSON
printf 'IN_HEADLESS_MODE="true"\n' > "$WORK_DIR/local/update.conf"
printf '#!/usr/bin/env bash\nexit 0\n' > "$WORK_DIR/local/update.sh"
cp "$ROOT_DIR/product-metadata.sh" "$WORK_DIR/local/product-metadata.sh"
printf '#!/usr/bin/env bash\nexit 0\n' > "$WORK_DIR/remote-job-runner"
chmod 750 "$WORK_DIR/local/update.sh" "$WORK_DIR/remote-job-runner"

cat > "$WORK_DIR/bin/ssh" <<'EOF'
#!/bin/sh
last=
for arg do last=$arg; done
case "$last" in
  *'exec /usr/bin/env'*)
    if [ "${REMOTE_START_FAIL:-false}" = true ]; then
      printf '%s\n' "${REMOTE_START_DIAGNOSTIC:-remote start failed}" >&2
      exit "${REMOTE_START_EXIT:-1}"
    fi
    printf 'Update job started\nTarget: node-node3\nJob: ultimate-updater-update-node3-fixture\n'
    ;;
esac
exit 0
EOF
cat > "$WORK_DIR/bin/scp" <<'EOF'
#!/bin/sh
source_file=
destination=
for arg do
  source_file=${destination:-$arg}
  destination=$arg
done
case "$destination" in
  *controller-status-context.json)
    cp -- "$source_file" "$CAPTURED_RESERVATION_CONTEXT"
    ;;
esac
exit 0
EOF
chmod 750 "$WORK_DIR/bin/ssh" "$WORK_DIR/bin/scp"
export CAPTURED_RESERVATION_CONTEXT="$WORK_DIR/captured-controller-context.json"

run_remote_start() {
  local output_file="$1" error_file="$2"
  shift 2
  # shellcheck disable=SC2016 # The script is intentionally evaluated by the child Bash.
  "$@" bash -c '
    UU_LOCAL_FILES="$2/local"
    source "$1/ultimate-updater" help >/dev/null 2>&1
    JOB_RUNNER="$2/remote-job-runner"
    UPDATE_SCRIPT="$2/local/update.sh"
    STATUS_FILE="$2/local/status.json"
    REMOTE_NODE_ARGS=()
    REMOTE_NODE_USER=root
    REMOTE_NODE_PORT=22
    UU_NONINTERACTIVE=true
    remote_update_job host node-node3 node3 192.0.2.30 "$3"
  ' _ "$ROOT_DIR" "$WORK_DIR" "$operation_id" >"$output_file" 2>"$error_file"
}

assert_absent() {
  if grep -Fq "$1" "$2"; then
    printf 'unexpected diagnostic content: %s\n' "$1" >&2
    exit 1
  fi
}

set +e
run_remote_start "$WORK_DIR/ssh-failure.out" "$WORK_DIR/ssh-failure.err" \
  env PATH="$WORK_DIR/bin:$PATH" REMOTE_START_FAIL=true REMOTE_START_EXIT=255 \
  'REMOTE_START_DIAGNOSTIC=Permission denied (publickey,password). token=fixture-secret'
ssh_failure_rc=$?
set -e
[[ "$ssh_failure_rc" -eq 6 ]]
if ! grep -Fqx 'UU_REMOTE_UPDATE_START_FAILURE stage=remote_ssh_start ssh_exit=255 reason=ssh_authentication_failed' \
  "$WORK_DIR/ssh-failure.err"; then
  cat "$WORK_DIR/ssh-failure.err" >&2
  exit 1
fi
grep -Fq 'Could not start update job on node3.' "$WORK_DIR/ssh-failure.err"
assert_absent 'fixture-secret' "$WORK_DIR/ssh-failure.err"
assert_absent 'Permission denied' "$WORK_DIR/ssh-failure.err"
python3 - "$CAPTURED_RESERVATION_CONTEXT" "$operation_id" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as source:
    payload=json.load(source)
assert payload == {
    "schema_version": 1,
    "targets": [{
        "id": "host:node3", "type": "host", "node": "node3",
        "package_mutation_generation": 1,
        "package_mutation_in_progress": True,
        "package_mutation_operation_id": sys.argv[2],
        "package_data_invalidated": True,
        "package_data_invalidated_at": "2026-12-06T09:38:00Z",
    }],
}
assert "updates" not in payload["targets"][0]
PY

set +e
run_remote_start "$WORK_DIR/systemd-failure.out" "$WORK_DIR/systemd-failure.err" \
  env PATH="$WORK_DIR/bin:$PATH" REMOTE_START_FAIL=true REMOTE_START_EXIT=1 \
  'REMOTE_START_DIAGNOSTIC=Failed to start transient service unit: Access denied; token=fixture-secret'
systemd_failure_rc=$?
set -e
[[ "$systemd_failure_rc" -eq 6 ]]
if ! grep -Fqx 'UU_REMOTE_UPDATE_START_FAILURE stage=remote_ssh_start ssh_exit=1 reason=remote_systemd_access_denied' \
  "$WORK_DIR/systemd-failure.err"; then
  cat "$WORK_DIR/systemd-failure.err" >&2
  exit 1
fi
assert_absent 'fixture-secret' "$WORK_DIR/systemd-failure.err"
assert_absent 'Access denied' "$WORK_DIR/systemd-failure.err"

printf 'remote update start diagnostic tests: PASS\n'
