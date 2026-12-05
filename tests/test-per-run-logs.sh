#!/usr/bin/env bash
set -euo pipefail

# Every run must write its own log file; LOG_FILE stays a fixed path that
# points at the newest run, and a killed run must not touch an earlier log.

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT

LOG_FILE="$WORK_DIR/var/ultimate-updater.log"
LOG_DIR="$WORK_DIR/var/ultimate-updater"
mkdir -p -- "$WORK_DIR/var" "$WORK_DIR/state" "$WORK_DIR/files"

# Run one OUTPUT_TO_FILE session in a child shell: $1 = marker, $2 = hang or end.
run_session() {
  local marker="$1" mode="$2"
  (
    export RICM=false
    export TEMP_STATE_DIR="$WORK_DIR/state"
    HOSTNAME=fixture
    export LOCAL_FILES="$WORK_DIR/files"
    LOG_FILE="$LOG_FILE"
    # shellcheck disable=SC1090
    source <(sed -n '/^# Logging$/,/^# Error handling$/ { /^# Error handling$/d; p; }' "$ROOT_DIR/update.sh")
    OUTPUT_TO_FILE
    printf 'first-line\n%s\n' "$marker"
    if [[ "$mode" == hang ]]; then
      sleep 30
    fi
    STOP_LOGGING
  ) > /dev/null 2>&1
}

fail() { echo "FAIL: $*" >&2; exit 1; }

# An old install has a regular file at LOG_FILE: it must survive the first run.
printf 'old-install-log\n' > "$LOG_FILE"
chmod 640 "$LOG_FILE"

run_session RUN-ONE end
[[ -L "$LOG_FILE" ]] || fail "LOG_FILE is not a symlink after the first run"
grep -Fq 'RUN-ONE' "$LOG_FILE" || fail "LOG_FILE does not show the first run"
grep -Flq 'old-install-log' "$LOG_DIR"/run-*-legacy.log || fail "legacy log was not kept"
[[ "$(stat -L -c '%a' "$LOG_FILE")" == 640 ]] || fail "mode of the old log was not kept"
first_run=$(readlink "$LOG_FILE")

sleep 1
run_session RUN-TWO end
grep -Fq 'RUN-TWO' "$LOG_FILE" || fail "LOG_FILE does not show the second run"
grep -Fq 'RUN-ONE' "$first_run" || fail "second run overwrote the first run log"

# A run killed mid-way must leave the previous run's log byte for byte intact.
second_run=$(readlink "$LOG_FILE")
sum_before=$(sha256sum < "$second_run")
sleep 1
run_session RUN-KILLED hang &
killed_pid=$!
for _ in $(seq 1 50); do
  grep -Fq 'RUN-KILLED' "$LOG_FILE" 2>/dev/null && break
  sleep 0.1
done
pkill -9 -P "$killed_pid" 2>/dev/null || true
kill -9 "$killed_pid" 2>/dev/null || true
wait "$killed_pid" 2>/dev/null || true
sum_after=$(sha256sum < "$second_run")
[[ "$sum_before" == "$sum_after" ]] || fail "killed run changed the previous run log"
grep -Fq 'RUN-KILLED' "$LOG_FILE" || fail "LOG_FILE does not show the killed run"

# Pruning keeps the newest 14 run logs.
for n in $(seq 1 20); do
  printf 'filler\n' > "$LOG_DIR/run-20200101-0000$(printf '%02d' "$n")-1.log"
done
run_session RUN-LAST end
count=$(find "$LOG_DIR" -maxdepth 1 -name 'run-*.log' | wc -l)
[[ "$count" -eq 14 ]] || fail "expected 14 run logs, found $count"
grep -Fq 'RUN-LAST' "$LOG_FILE" || fail "newest run log was pruned"

echo "per-run log regression tests: PASS"
