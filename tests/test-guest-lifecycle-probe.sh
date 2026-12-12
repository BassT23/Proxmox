#!/usr/bin/env bash
# Exercise the exact guest-side readiness probe with a local systemd fixture.
set -euo pipefail

ROOT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT
mkdir -p "$WORK_DIR/bin" "$WORK_DIR/systemd-root/run/systemd/system"

# shellcheck source=/dev/null
source "$ROOT_DIR/target-runtime.sh"
cat > "$WORK_DIR/bin/systemctl" <<'MOCK'
#!/bin/sh
case "${1:-}" in
  is-system-running)
    cat "$FIXTURE_SYSTEMD_STATE/running"
    exit "$(cat "$FIXTURE_SYSTEMD_STATE/running-rc")"
    ;;
  is-active)
    unit=${2:-}
    if [ -f "$FIXTURE_SYSTEMD_STATE/active-$unit" ]; then
      printf 'active\n'
      exit 0
    fi
    printf 'inactive\n'
    exit 3
    ;;
  list-jobs)
    cat "$FIXTURE_SYSTEMD_STATE/jobs"
    exit "$(cat "$FIXTURE_SYSTEMD_STATE/jobs-rc")"
    ;;
esac
exit 2
MOCK
chmod 750 "$WORK_DIR/bin/systemctl"
export FIXTURE_SYSTEMD_STATE="$WORK_DIR/state"
export PATH="$WORK_DIR/bin:$PATH"
mkdir -p "$FIXTURE_SYSTEMD_STATE"
probe=$(PROXMOX_GUEST_LIFECYCLE_PROBE_SCRIPT)
probe=${probe//\/run\/systemd\/system/$WORK_DIR\/systemd-root\/run\/systemd\/system}

reset_state() {
  printf 'running\n' > "$FIXTURE_SYSTEMD_STATE/running"
  printf '0\n' > "$FIXTURE_SYSTEMD_STATE/running-rc"
  : > "$FIXTURE_SYSTEMD_STATE/jobs"
  printf '0\n' > "$FIXTURE_SYSTEMD_STATE/jobs-rc"
  rm -f "$FIXTURE_SYSTEMD_STATE"/active-*
}
run_probe() {
  local expected=$1 rc=0 output
  output=$(sh -c "$probe" 2>&1) || rc=$?
  [[ "$rc" == "$expected" ]] || {
    printf 'probe rc=%s expected=%s output=%s\n' "$rc" "$expected" "$output" >&2
    return 1
  }
  PROBE_OUTPUT="$output"
}

reset_state
run_probe 0
grep -Eq '^UU_GUEST_READY\|systemd\|[^[:space:]]+$' <<< "$PROBE_OUTPUT"

# systemd reports startup as a transient state; it is retried by the bounded
# caller instead of being mistaken for a shutdown or unsafe lifecycle state.
for transient_state in starting initializing; do
  reset_state
  printf '%s\n' "$transient_state" > "$FIXTURE_SYSTEMD_STATE/running"
  run_probe 44
  grep -Fq "UU_GUEST_UNKNOWN|systemd|$transient_state" <<< "$PROBE_OUTPUT"
done

printf '0\n' > "$WORK_DIR/wait-calls"
wait_sleep() { [[ "$1" == 2 ]]; }
sleep() { wait_sleep "$@"; }
transient_probe() {
  wait_calls=$(<"$WORK_DIR/wait-calls")
  wait_calls=$((wait_calls + 1))
  printf '%s\n' "$wait_calls" > "$WORK_DIR/wait-calls"
  if (( wait_calls < 3 )); then
    printf 'UU_GUEST_UNKNOWN|systemd|starting\n'
    return 44
  fi
  printf 'UU_GUEST_READY|systemd|boot-ready\n'
}
wait_output=$(PROXMOX_GUEST_WAIT_READY transient_probe lxc 900)
[[ "$(<"$WORK_DIR/wait-calls")" -eq 3 ]]
grep -Fqx 'UU_GUEST_READY|systemd|boot-ready' <<< "$wait_output"
printf '0\n' > "$WORK_DIR/unsafe-calls"
unsafe_probe() { printf '%s\n' "$(($(<"$WORK_DIR/unsafe-calls") + 1))" > "$WORK_DIR/unsafe-calls"; printf 'UU_GUEST_UNSAFE|systemd|stopping\n'; return 41; }
if PROXMOX_GUEST_WAIT_READY unsafe_probe vm 983 >/dev/null; then
  echo 'unsafe stopping state was accepted by startup wait' >&2; exit 1
else
  [[ "$?" -eq 41 ]]
fi
[[ "$(<"$WORK_DIR/unsafe-calls")" -eq 1 ]]
reset_state

# Containers share the host kernel boot_id. For an LXC probe, use PID 1's
# container-scoped process starttime so a container reboot is observable even
# when the Proxmox host remains up.
container_probe=${probe//\/proc\/1\/stat/$WORK_DIR\/proc1.stat}
printf '1 (container init) S 0 1 1 0 -1 4194560 10 0 0 0 0 0 0 0 20 0 1 0 12345\n' > "$WORK_DIR/proc1.stat"
export UU_GUEST_LIFECYCLE_CONTAINER=true
PROBE_OUTPUT=$(sh -c "$container_probe")
grep -q '^UU_GUEST_READY|systemd|12345$' <<< "$PROBE_OUTPUT"
printf '1 (container init) S 0 1 1 0 -1 4194560 10 0 0 0 0 0 0 0 20 0 1 0 67890\n' > "$WORK_DIR/proc1.stat"
PROBE_OUTPUT=$(sh -c "$container_probe")
grep -q '^UU_GUEST_READY|systemd|67890$' <<< "$PROBE_OUTPUT"
unset UU_GUEST_LIFECYCLE_CONTAINER

# systemd's degraded state is usable unless a shutdown/reboot transaction is
# actually pending.
reset_state
printf 'degraded\n' > "$FIXTURE_SYSTEMD_STATE/running"
run_probe 0
grep -q '^UU_GUEST_READY|systemd|' <<< "$PROBE_OUTPUT"

reset_state
printf 'stopping\n' > "$FIXTURE_SYSTEMD_STATE/running"
run_probe 41
grep -Fq 'UU_GUEST_UNSAFE|systemd|stopping' <<< "$PROBE_OUTPUT"

reset_state
: > "$FIXTURE_SYSTEMD_STATE/active-halt.target"
run_probe 41
grep -Fq 'UU_GUEST_UNSAFE|systemd|halt.target-active' <<< "$PROBE_OUTPUT"

reset_state
printf '1 halt.target start waiting\n' > "$FIXTURE_SYSTEMD_STATE/jobs"
run_probe 41
grep -Fq 'UU_GUEST_UNSAFE|systemd|lifecycle-job-pending' <<< "$PROBE_OUTPUT"

reset_state
printf '1\n' > "$FIXTURE_SYSTEMD_STATE/jobs-rc"
run_probe 44
grep -Fq 'UU_GUEST_UNKNOWN|systemd|list-jobs-failed' <<< "$PROBE_OUTPUT"

# Exercise the non-systemd Linux and FreeBSD branches without requiring those
# operating systems. The guest probe remains the production-generated script;
# only the OS identity and read-only process/boot observations are mocked.
cat > "$WORK_DIR/bin/uname" <<'MOCK'
#!/bin/sh
printf '%s\n' "${FIXTURE_UNAME:-Linux}"
MOCK
cat > "$WORK_DIR/bin/ps" <<'MOCK'
#!/bin/sh
if [ "${FIXTURE_PS_FAIL:-false}" = true ]; then exit 2; fi
printf '%s\n' "${FIXTURE_PROCESSES:-init}"
MOCK
cat > "$WORK_DIR/bin/sysctl" <<'MOCK'
#!/bin/sh
[ "${1:-}" = -n ] && [ "${2:-}" = kern.boottime ] || exit 2
printf '%s\n' 'seconds: 12345'
MOCK
chmod 750 "$WORK_DIR/bin/uname" "$WORK_DIR/bin/ps" "$WORK_DIR/bin/sysctl"
probe_no_systemd=$(PROXMOX_GUEST_LIFECYCLE_PROBE_SCRIPT)
probe_no_systemd=${probe_no_systemd//\/run\/systemd\/system/$WORK_DIR\/missing-systemd-marker}
# The fixture runner is unprivileged and cannot signal PID 1; guest production
# runs as root. Keep the remaining generated probe logic intact.
probe_no_systemd=${probe_no_systemd//kill -0 1 2\>\/dev\/null \|\| exit 41/true}
export FIXTURE_UNAME=Linux FIXTURE_PROCESSES=init FIXTURE_PS_FAIL=false
run_probe_no_systemd() {
  local expected=$1 rc=0 output
  output=$(sh -c "$probe_no_systemd" 2>&1) || rc=$?
  [[ "$rc" == "$expected" ]] || {
    printf 'non-systemd probe rc=%s expected=%s output=%s\n' "$rc" "$expected" "$output" >&2
    return 1
  }
  PROBE_OUTPUT="$output"
}
run_probe_no_systemd 0
grep -Eq '^UU_GUEST_READY\|linux-non-systemd\|[^[:space:]]+$' <<< "$PROBE_OUTPUT"

export FIXTURE_PROCESSES=shutdown
run_probe_no_systemd 41
grep -Fq 'UU_GUEST_UNSAFE|linux-non-systemd|shutdown-process' <<< "$PROBE_OUTPUT"

export FIXTURE_PROCESSES=init FIXTURE_PS_FAIL=true
run_probe_no_systemd 44
grep -Fq 'UU_GUEST_UNKNOWN|linux-non-systemd|process-state-unavailable' <<< "$PROBE_OUTPUT"

export FIXTURE_UNAME=FreeBSD FIXTURE_PS_FAIL=false FIXTURE_PROCESSES=init
run_probe_no_systemd 0
grep -Eq '^UU_GUEST_READY\|freebsd\|[^[:space:]]+$' <<< "$PROBE_OUTPUT"

export FIXTURE_PROCESSES=shutdown
run_probe_no_systemd 41
grep -Fq 'UU_GUEST_UNSAFE|freebsd|shutdown-process' <<< "$PROBE_OUTPUT"

export FIXTURE_PROCESSES=init FIXTURE_PS_FAIL=true
run_probe_no_systemd 44
grep -Fq 'UU_GUEST_UNKNOWN|freebsd|process-state-unavailable' <<< "$PROBE_OUTPUT"

printf 'guest lifecycle operational probe tests: PASS\n'
