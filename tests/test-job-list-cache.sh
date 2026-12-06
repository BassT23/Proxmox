#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT
mkdir -p "$WORK_DIR/jobs/remote" "$WORK_DIR/bin"

# Model only local systemd queries. The stopped fixture reproduces the
# externally stopped transient unit from the report; a separate active unit
# and a failed query protect the normal and fail-closed paths.
cat > "$WORK_DIR/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
set -eu
[[ "${1:-}" == show ]] || exit 2
case "${2:-}" in
  ultimate-updater-update-host-20261205-154055-034389016-3727462)
    cat <<'DETAILS'
ActiveState=failed
LoadState=loaded
SubState=failed
MainPID=0
Result=signal
ExecMainCode=killed
ExecMainStatus=15
DETAILS
    ;;
  ultimate-updater-update-host-active-test)
    cat <<'DETAILS'
ActiveState=active
LoadState=loaded
SubState=running
MainPID=572
Result=success
ExecMainCode=unknown
ExecMainStatus=0
DETAILS
    ;;
  ultimate-updater-update-host-query-error)
    exit 1
    ;;
  *)
    echo "unexpected systemctl query: $*" >&2
    exit 2
    ;;
esac
EOF
chmod 755 "$WORK_DIR/bin/systemctl"

# A cached list must not invoke SSH. If it does, this deliberately slow fake
# makes the regression visible without contacting a real host.
cat > "$WORK_DIR/bin/ssh" <<'EOF'
#!/usr/bin/env bash
sleep 10
exit 1
EOF
chmod 755 "$WORK_DIR/bin/ssh"
export PATH="$WORK_DIR/bin:$PATH"

for index in $(seq -w 1 50); do
  unit="ultimate-updater-check-test-${index}"
  cat > "$WORK_DIR/jobs/${unit}.state" <<EOF
schema_version=1
unit=${unit}
target=986
state=completed
started_at=2026-10-11T10:00:00Z
finished_at=2026-10-11T10:01:00Z
exit_code=0
type=check
source=
interactive=false
EOF
done

for unit in \
  ultimate-updater-update-host-20261205-154055-034389016-3727462 \
  ultimate-updater-update-host-active-test \
  ultimate-updater-update-host-query-error; do
  cat > "$WORK_DIR/jobs/${unit}.state" <<EOF
schema_version=1
unit=${unit}
target=host
state=running
started_at=2026-01-01T00:00:00Z
finished_at=
exit_code=
type=update
message=
source=webui
interactive=false
EOF
done

for index in $(seq -w 1 10); do
  unit="ultimate-updater-update-986-cache-${index}"
  cat > "$WORK_DIR/jobs/remote/${unit}.ref" <<EOF
schema_version=1
unit=${unit}
target=986
owner_node=test-node1
owner_host=127.0.0.1
port=22
registered_at=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
status_refresh=pending
workspace=
EOF
done

START=$(date +%s)
UU_JOB_STATE_DIR="$WORK_DIR/jobs" UU_REMOTE_JOB_STATE_DIR="$WORK_DIR/jobs/remote" \
  UU_MAX_COMPLETED_JOBS=0 \
  timeout 3 "$ROOT_DIR/job-runner.sh" list --cached > "$WORK_DIR/list"
ELAPSED=$(( $(date +%s) - START ))

test "$ELAPSED" -lt 3
test "$(wc -l < "$WORK_DIR/list")" -eq 63
grep -Fq $'ultimate-updater-check-test-01\t986\tcompleted' "$WORK_DIR/list"
grep -Fq $'ultimate-updater-update-986-cache-01\t986\tremote_unavailable' "$WORK_DIR/list"
grep -Fq $'ultimate-updater-update-host-20261205-154055-034389016-3727462\thost\tinterrupted' "$WORK_DIR/list"
grep -Fq $'ultimate-updater-update-host-active-test\thost\trunning' "$WORK_DIR/list"
grep -Fq $'ultimate-updater-update-host-query-error\thost\trunning' "$WORK_DIR/list"
grep -Fq 'exit_code=143' "$WORK_DIR/jobs/ultimate-updater-update-host-20261205-154055-034389016-3727462.state"
grep -Fq 'Result=signal' "$WORK_DIR/jobs/ultimate-updater-update-host-20261205-154055-034389016-3727462.state"
grep -Fq 'MainPID=0' "$WORK_DIR/jobs/ultimate-updater-update-host-20261205-154055-034389016-3727462.state"
grep -Fq 'ExecMainStatus=15' "$WORK_DIR/jobs/ultimate-updater-update-host-20261205-154055-034389016-3727462.state"
grep -Fq 'source=webui' "$WORK_DIR/jobs/ultimate-updater-update-host-20261205-154055-034389016-3727462.state"
test "$(awk -F '\t' '$3 == "running" { count++ } END { print count+0 }' "$WORK_DIR/list")" -eq 2
if awk -F '\t' '$1 == "ultimate-updater-update-host-20261205-154055-034389016-3727462" && $3 == "running" { found=1 } END { exit !found }' "$WORK_DIR/list"; then
  echo 'systemd-stopped job remained in the running list' >&2
  exit 1
fi

echo 'cached job list tests: PASS'
