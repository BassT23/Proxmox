#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf "$WORK_DIR"' EXIT

# Direct CLI checks must enter the same target-aware runner as WebUI checks;
# otherwise a direct check could bypass an active update lock.
# shellcheck disable=SC2016 # literal shell fragments are assertion targets.
grep -Fq '"$JOB_RUNNER" start-check "$target" "$SCRIPT_DIR/ultimate-updater" target' "$ROOT_DIR/ultimate-updater"
grep -Fq '"--setenv=LOCAL_FILES=$UU_LOCAL_FILES"' "$ROOT_DIR/job-runner.sh"
grep -Fq '"--setenv=UU_LOCAL_FILES=$UU_LOCAL_FILES"' "$ROOT_DIR/job-runner.sh"
# shellcheck disable=SC2016 # literal shell fragments are assertion targets.
grep -Fq 'UU_CHECK_JOB_EXECUTION=true "$cli" check "$target"' "$ROOT_DIR/job-runner.sh"

mkdir -p "$WORK_DIR/bin" "$WORK_DIR/jobs"

# The real entrypoint requires root to create a systemd unit. This fixture
# exercises the production conflict/state code with systemd-run and systemctl
# replaced by local shims, so bypass only that privilege gate in a private copy.
awk '
  /Starting update jobs requires root/ { print "  :"; next }
  /Starting check jobs requires root/ { print "  :"; next }
  { print }
' "$ROOT_DIR/job-runner.sh" > "$WORK_DIR/job-runner.sh"
chmod 750 "$WORK_DIR/job-runner.sh"

cat > "$WORK_DIR/bin/systemd-run" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$WORK_DIR/bin/systemd-run"

cat > "$WORK_DIR/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
chmod +x "$WORK_DIR/bin/systemctl"

printf '#!/usr/bin/env bash\nsleep 1\n' > "$WORK_DIR/update.sh"
chmod +x "$WORK_DIR/update.sh"
printf '#!/usr/bin/env bash\nexit 0\n' > "$WORK_DIR/check.sh"
chmod +x "$WORK_DIR/check.sh"

runner=(env UU_JOB_STATE_DIR="$WORK_DIR/jobs" PATH="$WORK_DIR/bin:$PATH" "$WORK_DIR/job-runner.sh")

first=$("${runner[@]}" start "$WORK_DIR/update.sh" 191)
grep -Fq 'Update job started' <<< "$first"
first_unit=$(awk '/^Job:/{print $2}' <<< "$first")

if second=$("${runner[@]}" start "$WORK_DIR/update.sh" 191 2>&1); then
  echo 'duplicate update was accepted' >&2
  exit 1
fi
grep -Fq 'A job is already running for target 191' <<< "$second"
grep -Fxq 'state=running' "$WORK_DIR/jobs/$first_unit.state"

if check_conflict=$("${runner[@]}" start-check 191 "$WORK_DIR/check.sh" target 2>&1); then
  echo 'check/update conflict was accepted' >&2
  exit 1
fi
grep -Fq 'A job is already running for target 191' <<< "$check_conflict"
grep -Fxq 'state=running' "$WORK_DIR/jobs/$first_unit.state"

other=$("${runner[@]}" start-check 230 "$WORK_DIR/check.sh" target)
grep -Fq 'Check job started' <<< "$other"
other_unit=$(awk '/^Job:/{print $2}' <<< "$other")
grep -Fxq 'state=running' "$WORK_DIR/jobs/$other_unit.state"

if global_conflict=$("${runner[@]}" start-global "$WORK_DIR/update.sh" 2>&1); then
  echo 'global update conflict was accepted' >&2
  exit 1
fi
grep -Fq 'A job is already running; the full update was not started' <<< "$global_conflict"
grep -Fxq 'state=running' "$WORK_DIR/jobs/$first_unit.state"

# An unavailable systemd query must not convert an active state file to
# interrupted merely because stale detection cannot prove the unit is gone.
list_output=$("${runner[@]}" list)
grep -Fq "$first_unit" <<< "$list_output"
grep -Fq "$other_unit" <<< "$list_output"
grep -Fq $'\trunning\t' <<< "$list_output"

echo 'job concurrency and stale safety: PASS'
