#!/usr/bin/env bash
# shellcheck disable=SC2016 # Source assertions intentionally use literals.
set -euo pipefail

ROOT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT

mkdir "$WORK_DIR/fake-bin"
cat > "$WORK_DIR/fake-bin/apt-get" <<'SH'
#!/usr/bin/env bash
has_update=false
for argument in "$@"; do
  [[ "$argument" == update ]] && has_update=true
done
[[ "$has_update" == true ]] || exit 64
printf 'refresh\n' >> "$APT_REFRESH_LOG"
exit "${APT_REFRESH_RC:-0}"
SH
chmod 755 "$WORK_DIR/fake-bin/apt-get"
cat > "$WORK_DIR/fake-bin/id" <<'SH'
#!/usr/bin/env bash
[[ "${1:-}" == -u ]] && printf '%s\n' "${FAKE_ID_UID:-0}" || /usr/bin/id "$@"
SH
chmod 755 "$WORK_DIR/fake-bin/id"
cat > "$WORK_DIR/fake-bin/sudo" <<'SH'
#!/usr/bin/env bash
[[ "${1:-}" == -n ]] && shift
printf '%s\n' "$*" >> "$SUDO_ARGS_LOG"
exec "$@"
SH
chmod 755 "$WORK_DIR/fake-bin/sudo"

cat > "$WORK_DIR/apt-count.py" <<'PY'
import os

with open(os.environ["APT_COUNT_LOG"], "a", encoding="utf-8") as log:
    log.write("count\n")
print("APT_COUNTS|2|1|1|true")
PY

cat > "$WORK_DIR/apt-count.sh" <<'SH'
#!/usr/bin/env sh
printf 'count\n' >> "$APT_COUNT_LOG"
printf 'APT_COUNTS|2|1|1|true\n'
SH
chmod 755 "$WORK_DIR/apt-count.sh"

export PATH="$WORK_DIR/fake-bin:$PATH"
export LOCAL_FILES="$WORK_DIR"
export APT_COUNT_SCRIPT="$WORK_DIR/apt-count.py"
export APT_COUNT_SHELL_SCRIPT="$WORK_DIR/apt-count.sh"
export APT_REFRESH_LOG="$WORK_DIR/refresh.log"
export APT_COUNT_LOG="$WORK_DIR/count.log"
export SUDO_ARGS_LOG="$WORK_DIR/sudo-args.log"

source "$ROOT_DIR/target-runtime.sh"

READ_APT_UPDATE_COUNTS
[[ "$APT_COUNTS_TOTAL" == 2 ]]
[[ "$NORMAL_APT_UPDATES" == 1 ]]
[[ "$SECURITY_APT_UPDATES" == 1 ]]
[[ "$(cat "$WORK_DIR/refresh.log")" == refresh ]]
[[ "$(cat "$WORK_DIR/count.log")" == count ]]

: > "$WORK_DIR/refresh.log"
: > "$WORK_DIR/count.log"
export APT_REFRESH_RC=42
apt_refresh_rc=0
if READ_APT_UPDATE_COUNTS; then
  echo 'failed APT refresh unexpectedly succeeded' >&2
  exit 1
else
  apt_refresh_rc=$?
fi
[[ "$apt_refresh_rc" -eq 42 ]]
[[ "$APT_CHECK_FAILURE_REASON" == APT_REFRESH_FAILED ]]
[[ "$APT_CHECK_FAILURE_RC" -eq 42 ]]
[[ "$APT_COUNTS_TOTAL" == null ]]
[[ "$NORMAL_APT_UPDATES" == null ]]
[[ "$SECURITY_APT_UPDATES" == null ]]
[[ "$(cat "$WORK_DIR/refresh.log")" == refresh ]]
[[ ! -s "$WORK_DIR/count.log" ]]
unset APT_REFRESH_RC

# CHECK_HOST_ITSELF must preserve the failed APT check as a non-zero
# invocation even when the status-record writer itself succeeds.
sed -n '/^CHECK_HOST_ITSELF () {/,/^}/p' "$ROOT_DIR/check-updates.sh" > "$WORK_DIR/check-host-function.sh"
source "$WORK_DIR/check-host-function.sh"
printf -v HOSTNAME '%s' 'node-fixture'
# shellcheck disable=SC2034 # Read by the extracted CHECK_HOST_ITSELF fixture.
printf -v STATUS_MODEL_NODE '%s' 'node-fixture'
STATUS_MODEL_CAPTURE_TARGET_GENERATION() { :; }
READ_APT_UPDATE_COUNTS() {
  APT_CHECK_FAILURE_REASON=APT_REFRESH_FAILED
  APT_CHECK_FAILURE_RC=42
  return 42
}
STATUS_MODEL_RECORD() { :; }
STATUS_MODEL_DIAGNOSTIC() { printf '%s\n' "$*" >> "$WORK_DIR/diagnostics.log"; }
host_check_rc=0
if CHECK_HOST_ITSELF 2> "$WORK_DIR/host-check.err"; then
  echo 'failed host APT check unexpectedly returned success' >&2
  exit 1
else
  host_check_rc=$?
fi
[[ "$host_check_rc" -eq 42 ]]
grep -Fq 'HOST_APT_CHECK_FAILED node=node-fixture reason=APT_REFRESH_FAILED rc=42' "$WORK_DIR/host-check.err"
grep -Fq 'HOST_APT_CHECK_FAILED node=node-fixture reason=APT_REFRESH_FAILED rc=42' "$WORK_DIR/diagnostics.log"

remote_command=$(APT_COUNT_REMOTE_COMMAND)
: > "$WORK_DIR/refresh.log"
: > "$WORK_DIR/count.log"
remote_output=$(bash -c "$remote_command")
[[ "$remote_output" == 'APT_COUNTS|2|1|1|true' ]]
[[ "$(cat "$WORK_DIR/refresh.log")" == refresh ]]
[[ "$(cat "$WORK_DIR/count.log")" == count ]]

# The non-root remote path still requires its existing non-interactive sudo
# policy, and must pass the same bounded dpkg lock wait explicitly.
: > "$WORK_DIR/refresh.log"
: > "$WORK_DIR/count.log"
FAKE_ID_UID=1000 bash -c "$remote_command" > "$WORK_DIR/remote-sudo.out"
[[ "$(cat "$WORK_DIR/remote-sudo.out")" == 'APT_COUNTS|2|1|1|true' ]]
grep -Fq -- '-o DPkg::Lock::Timeout=60 update -y' "$WORK_DIR/sudo-args.log"
[[ "$(cat "$WORK_DIR/refresh.log")" == refresh ]]
[[ "$(cat "$WORK_DIR/count.log")" == count ]]

export APT_REFRESH_RC=42
if bash -c "$remote_command" > "$WORK_DIR/remote-failed.out"; then
  echo 'failed remote APT refresh unexpectedly succeeded' >&2
  exit 1
fi
[[ ! -s "$WORK_DIR/remote-failed.out" ]]
unset APT_REFRESH_RC

# The same generated command is used by pct/LXC, SSH VM, QGA VM and the
# External-APT SSH protocol; only the surrounding transport differs.
grep -Fq 'RUN_PCT_COMMAND "$CONTAINER" bash -c "$apt_count_command"' "$ROOT_DIR/check-updates.sh"
grep -Fq 'RUN_SSH_COMMAND "$IP" "$SSH_VM_PORT" "$USER" "$apt_count_command"' "$ROOT_DIR/check-updates.sh"
grep -Fq 'QEMU_GUEST_EXEC_READONLY "$VM" --timeout 120 -- bash -c "$apt_count_command"' "$ROOT_DIR/check-updates.sh"
grep -Fq 'bash -c "$UU_APT_COUNT_COMMAND"' "$ROOT_DIR/external-apt.sh"
grep -Fq 'sudo -n env DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=60 update -y' "$ROOT_DIR/check-updates.sh"
grep -Fq 'sudo -n env DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=60 update -y' "$ROOT_DIR/target-runtime.sh"

echo 'APT check refresh and fail-closed tests: PASS'
