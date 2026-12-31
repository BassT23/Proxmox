#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)

WORK_DIR=$(mktemp -d)
trap 'rm -rf "$WORK_DIR"' EXIT

# The runner's unit-start privilege check is not under test here. Use a copy
# with only that guard bypassed; systemd-run remains a local argument-capture
# shim and no service or host state is touched.
awk '/Starting update jobs requires root/ { print "  :"; next } { print }' \
  "$ROOT_DIR/job-runner.sh" > "$WORK_DIR/job-runner.sh"
chmod 750 "$WORK_DIR/job-runner.sh"

mkdir -p "$WORK_DIR/bin" "$WORK_DIR/jobs" "$WORK_DIR/runtime"
cat > "$WORK_DIR/bin/systemd-run" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" > "$UU_SYSTEMD_ARGS"
exit 0
EOF
chmod +x "$WORK_DIR/bin/systemd-run"
printf '#!/usr/bin/env bash\nexit 0\n' > "$WORK_DIR/runtime/update.sh"
chmod +x "$WORK_DIR/runtime/update.sh"

run_start() {
  rm -f "$WORK_DIR/jobs"/*.state
  : > "$WORK_DIR/systemd.args"
  UU_SYSTEMD_ARGS="$WORK_DIR/systemd.args" UU_JOB_STATE_DIR="$WORK_DIR/jobs" \
    UU_LOCAL_FILES="$WORK_DIR/runtime" \
    PATH="$WORK_DIR/bin:$PATH" "$@" "$WORK_DIR/job-runner.sh" start \
    "$WORK_DIR/runtime/update.sh" target
}

run_start env -u UU_TARGET_SELECTION_FILE
grep -Fq -- '--setenv=UU_LOCAL_FILES=/tmp/' "$WORK_DIR/systemd.args"
grep -Fq -- '--setenv=LOCAL_FILES=/tmp/' "$WORK_DIR/systemd.args"
if grep -Fq -- '--setenv=UU_TARGET_SELECTION_FILE=' "$WORK_DIR/systemd.args"; then
  exit 1
fi

run_start env UU_TARGET_SELECTION_FILE=/tmp/safe-selection-fixture.json
grep -Fq -- '--setenv=UU_TARGET_SELECTION_FILE=/tmp/safe-selection-fixture.json' "$WORK_DIR/systemd.args"

run_start env UU_TARGET_SELECTION_FILE=
if grep -Fq -- '--setenv=UU_TARGET_SELECTION_FILE=' "$WORK_DIR/systemd.args"; then
  exit 1
fi

echo 'job target-selection environment propagation tests: PASS'
