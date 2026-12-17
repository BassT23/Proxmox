#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT

extract_function() {
  local source_file="$1" function_name="$2"
  awk -v name="$function_name" '
    index($0, name "() {") == 1 { found=1 }
    found { print }
    found && $0 == "}" { exit }
  ' "$source_file"
}

extract_function "$ROOT_DIR/target-runtime.sh" UU_SHELL_QUOTE_POSIX > "$WORK_DIR/functions.sh"
extract_function "$ROOT_DIR/target-runtime.sh" UU_CONNECTIVITY_PROBE_COMMAND >> "$WORK_DIR/functions.sh"
extract_function "$ROOT_DIR/target-runtime.sh" UU_CONNECTIVITY_CLASSIFY_FAILURE >> "$WORK_DIR/functions.sh"
extract_function "$ROOT_DIR/target-runtime.sh" UU_RETRY_READONLY_PROBE >> "$WORK_DIR/functions.sh"
for function_name in \
  UPDATE_GUEST_INTERNET_COMMAND \
  UPDATE_GUEST_INTERNET_PCT \
  UPDATE_GUEST_INTERNET_SSH \
  UPDATE_GUEST_INTERNET_QGA \
  UPDATE_GUEST_INTERNET_RETRY; do
  extract_function "$ROOT_DIR/update.sh" "$function_name" >> "$WORK_DIR/functions.sh"
done

cat > "$WORK_DIR/harness.sh" <<'HARNESS'
#!/usr/bin/env bash
set -euo pipefail

source "$1/functions.sh"

CHECK_URL_EXE=ping
CHECK_URL=example.invalid
TRANSPORT_MODE=transient
SLEEP_CALLS=0
COUNT_FILE="$1/probe-count"
PACKAGE_MUTATION_CALLS=0

sleep() {
  [[ "${1:-}" == 1 ]] || return 1
  SLEEP_CALLS=$((SLEEP_CALLS + 1))
}

probe_transport() {
  local count
  count=$(cat "$COUNT_FILE")
  count=$((count + 1))
  printf '%s\n' "$count" > "$COUNT_FILE"
  if [[ "$TRANSPORT_MODE" == fail ]]; then
    return 1
  fi
  if [[ "$count" -eq 1 ]]; then
    return 1
  fi
  return 0
}

RUN_PCT_COMMAND() { probe_transport; }
RUN_SSH_COMMAND() { probe_transport; }
RUN_QEMU_COMMAND() { probe_transport; }

run_case() {
  local label="$1" helper="$2" mode="$3" count
  printf '0\n' > "$COUNT_FILE"
  SLEEP_CALLS=0
  TRANSPORT_MODE=transient
  case "$mode" in
    pct) UPDATE_GUEST_INTERNET_RETRY "$helper" 910 >/dev/null 2>&1;;
    ssh) UPDATE_GUEST_INTERNET_RETRY "$helper" 192.0.2.10 22 root >/dev/null 2>&1;;
    qga) UPDATE_GUEST_INTERNET_RETRY "$helper" 910 >/dev/null 2>&1;;
    *) echo "unknown transport: $mode" >&2; return 1;;
  esac
  count=$(cat "$COUNT_FILE")
  [[ "$count" == 2 && "$SLEEP_CALLS" == 1 ]] || {
    echo "$label transient retry count mismatch: count=$count sleep=$SLEEP_CALLS" >&2
    return 1
  }

  printf '0\n' > "$COUNT_FILE"
  SLEEP_CALLS=0
  TRANSPORT_MODE=fail
  if case "$mode" in
       pct) UPDATE_GUEST_INTERNET_RETRY "$helper" 910 >/dev/null 2>&1;;
       ssh) UPDATE_GUEST_INTERNET_RETRY "$helper" 192.0.2.10 22 root >/dev/null 2>&1;;
       qga) UPDATE_GUEST_INTERNET_RETRY "$helper" 910 >/dev/null 2>&1;;
     esac; then
    echo "$label persistent failure unexpectedly succeeded" >&2
    return 1
  fi
  count=$(cat "$COUNT_FILE")
  [[ "$count" == 2 && "$SLEEP_CALLS" == 1 ]] || {
    echo "$label persistent retry count mismatch: count=$count sleep=$SLEEP_CALLS" >&2
    return 1
  }
  printf '%s retry: PASS\n' "$label"
}

run_case lxc UPDATE_GUEST_INTERNET_PCT pct
run_case ssh-vm UPDATE_GUEST_INTERNET_SSH ssh
run_case qga-vm UPDATE_GUEST_INTERNET_QGA qga

printf '0\n' > "$COUNT_FILE"
SLEEP_CALLS=0
CHECK_URL=''
if UPDATE_GUEST_INTERNET_RETRY UPDATE_GUEST_INTERNET_PCT 910 >/dev/null 2>&1; then
  echo 'invalid URL unexpectedly succeeded' >&2
  exit 1
fi
[[ "$(cat "$COUNT_FILE")" == 0 && "$SLEEP_CALLS" == 0 ]]
[[ "$PACKAGE_MUTATION_CALLS" == 0 ]]

echo 'update guest internet retry regression: PASS'
HARNESS
chmod 750 "$WORK_DIR/harness.sh"

bash "$WORK_DIR/harness.sh" "$WORK_DIR"

grep -Fq 'UPDATE_GUEST_INTERNET_RETRY UPDATE_GUEST_INTERNET_PCT "$CONTAINER"' "$ROOT_DIR/update.sh"
grep -Fq 'UPDATE_GUEST_INTERNET_RETRY UPDATE_GUEST_INTERNET_SSH "$IP" "$SSH_VM_PORT" "$USER"' "$ROOT_DIR/update.sh"
grep -Fq 'UPDATE_GUEST_INTERNET_RETRY UPDATE_GUEST_INTERNET_QGA "$VM"' "$ROOT_DIR/update.sh"
grep -Fq 'UU_RETRY_READONLY_PROBE "$probe" "$@"' "$ROOT_DIR/check-updates.sh"

echo 'update guest internet retry call-site regression: PASS'
