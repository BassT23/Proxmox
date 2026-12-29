#!/bin/bash
set -euo pipefail

ROOT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
CONFIG="$WORK_DIR/web-ui.conf"
LISTENER_PID=""
LISTENER_START_TICKS=""
PORT_FILE=""

listener_process_matches() {
  local pid="${LISTENER_PID:-}" stat_tail process_state command_fd
  local -a stat_fields=() command_args=()
  [[ "$pid" =~ ^[1-9][0-9]*$ && "$pid" != 1 && "$pid" != "$BASHPID" ]] || return 1
  [[ -r "/proc/$pid/stat" && -r "/proc/$pid/cmdline" && -n "$LISTENER_START_TICKS" ]] || return 1
  stat_tail=$(sed 's/^.*) //' "/proc/$pid/stat" 2>/dev/null) || return 1
  read -r -a stat_fields <<< "$stat_tail"
  process_state="${stat_fields[0]:-}"
  [[ "${stat_fields[1]:-}" == "$BASHPID" &&
    "${stat_fields[19]:-}" == "$LISTENER_START_TICKS" ]] || return 1
  [[ "$process_state" == Z ]] && return 0
  exec {command_fd}<"/proc/$pid/cmdline" 2>/dev/null || return 1
  mapfile -d '' -t command_args <&"$command_fd"
  exec {command_fd}<&-
  [[ "${command_args[0]##*/}" == python3 &&
    "${command_args[1]:-}" == - &&
    "${command_args[2]:-}" == "$PORT_FILE" ]]
}

capture_listener_identity() {
  local stat_tail
  local -a stat_fields=()
  [[ "${LISTENER_PID:-}" =~ ^[1-9][0-9]*$ && -r "/proc/$LISTENER_PID/stat" ]] || return 1
  stat_tail=$(sed 's/^.*) //' "/proc/$LISTENER_PID/stat" 2>/dev/null) || return 1
  read -r -a stat_fields <<< "$stat_tail"
  [[ "${stat_fields[1]:-}" == "$BASHPID" && "${stat_fields[19]:-}" =~ ^[0-9]+$ ]] || return 1
  LISTENER_START_TICKS="${stat_fields[19]}"
  listener_process_matches
}

reap_listener() {
  local wait_rc=0
  if wait "$LISTENER_PID" 2>/dev/null; then
    wait_rc=0
  else
    wait_rc=$?
  fi
  LISTENER_PID=""
  LISTENER_START_TICKS=""
  [[ "$wait_rc" -eq 0 || "$wait_rc" -eq 143 ]]
}

cleanup_listener() {
  local pid="${LISTENER_PID:-}" attempt
  [[ -n "$pid" ]] || return 0
  [[ "$pid" =~ ^[1-9][0-9]*$ && "$pid" != 1 && "$pid" != "$BASHPID" ]] || {
    printf 'Refusing invalid listener PID during cleanup.\n' >&2
    return 2
  }
  if ! kill -0 -- "$pid" 2>/dev/null; then
    reap_listener
    return $?
  fi
  if ! listener_process_matches; then
    if ! kill -0 -- "$pid" 2>/dev/null; then
      reap_listener
      return $?
    fi
    printf 'Refusing to signal PID %s: listener process identity/ownership mismatch.\n' "$pid" >&2
    return 1
  fi
  if ! kill -TERM -- "$pid" 2>/dev/null; then
    if kill -0 -- "$pid" 2>/dev/null && listener_process_matches; then
      printf 'Could not stop the owned listener process %s.\n' "$pid" >&2
      return 1
    fi
  fi
  for ((attempt = 0; attempt < 40; attempt++)); do
    if ! kill -0 -- "$pid" 2>/dev/null || ! listener_process_matches; then
      reap_listener
      return $?
    fi
    sleep 0.05
  done
  printf 'Owned listener process %s did not exit after SIGTERM; leaving it untouched.\n' "$pid" >&2
  return 1
}

remove_owned_temp_dir() {
  local path="${1:-}"
  [[ -n "$path" && "$path" != "$WORK_DIR" && "$path" == "$WORK_DIR/"* && -d "$path" ]] || return 2
  rm -rf -- "$path"
}

cleanup_on_exit() {
  local exit_status=$?
  trap - EXIT
  if ! cleanup_listener; then
    printf 'Listener cleanup failed safely; no unrelated process was signalled.\n' >&2
    exit_status=1
  fi
  if [[ -n "${WORK_DIR:-}" && -d "$WORK_DIR" && "$WORK_DIR" != / ]]; then
    if ! rm -rf -- "$WORK_DIR"; then
      printf 'Could not remove the test-owned temporary directory.\n' >&2
      exit_status=1
    fi
  fi
  exit "$exit_status"
}

start_fixture_listener() {
  PORT_FILE="$1"
  python3 - "$PORT_FILE" <<'PY' &
import socket
import sys
import time

listener = socket.socket()
listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
listener.bind(("127.0.0.1", 0))
listener.listen()
with open(sys.argv[1], "w", encoding="ascii") as port_file:
    port_file.write(str(listener.getsockname()[1]))
    port_file.flush()
time.sleep(30)
PY
  LISTENER_PID=$!
  LISTENER_START_TICKS=""
  for _ in {1..50}; do
    if [[ -s "$PORT_FILE" ]] && capture_listener_identity; then
      return 0
    fi
    if ! kill -0 -- "$LISTENER_PID" 2>/dev/null; then
      printf 'Fixture listener exited before becoming ready.\n' >&2
      return 1
    fi
    sleep 0.1
  done
  printf 'Fixture listener did not become ready.\n' >&2
  return 1
}

test_cleanup_negative_cases() {
  local sentinel_pid ended_pid early_failure_rc early_path_file early_work_dir
  local early_dir="$WORK_DIR/early-failure-resource"
  mkdir -p -- "$early_dir"
  LISTENER_PID=""
  cleanup_listener
  remove_owned_temp_dir "$early_dir"
  [[ ! -e "$early_dir" ]]

  early_path_file="$WORK_DIR/early-work-path"
  early_failure_rc=0
  bash "$ROOT_DIR/tests/test-web-ui-port.sh" --simulate-early-failure "$early_path_file" ||
    early_failure_rc=$?
  [[ "$early_failure_rc" -eq 23 && -s "$early_path_file" ]]
  early_work_dir=$(<"$early_path_file")
  [[ -n "$early_work_dir" && ! -e "$early_work_dir" ]]

  sleep 30 &
  sentinel_pid=$!
  LISTENER_PID=""
  cleanup_listener
  kill -0 -- "$sentinel_pid"
  LISTENER_PID=not-a-pid
  if cleanup_listener 2>"$WORK_DIR/invalid-pid.stderr"; then
    printf 'Invalid listener PID was accepted.\n' >&2
    return 1
  fi
  grep -Fq 'Refusing invalid listener PID' "$WORK_DIR/invalid-pid.stderr"
  kill -0 -- "$sentinel_pid"
  LISTENER_PID="$sentinel_pid"
  LISTENER_START_TICKS=0
  PORT_FILE="$WORK_DIR/not-our-listener-port"
  if cleanup_listener 2>"$WORK_DIR/foreign-pid.stderr"; then
    printf 'A non-listener child was accepted as the owned listener.\n' >&2
    return 1
  fi
  grep -Fq 'identity/ownership mismatch' "$WORK_DIR/foreign-pid.stderr"
  kill -0 -- "$sentinel_pid"
  LISTENER_PID=""
  LISTENER_START_TICKS=""
  if kill -TERM -- "$sentinel_pid" 2>/dev/null; then
    :
  fi
  if wait "$sentinel_pid" 2>/dev/null; then
    :
  else
    local sentinel_wait_rc=$?
    [[ "$sentinel_wait_rc" -eq 143 ]]
  fi

  start_fixture_listener "$WORK_DIR/already-ended-port"
  ended_pid="$LISTENER_PID"
  listener_process_matches
  kill -TERM -- "$ended_pid"
  cleanup_listener
  [[ -z "$LISTENER_PID" ]]

  start_fixture_listener "$WORK_DIR/normal-cleanup-port"
  ended_pid="$LISTENER_PID"
  cleanup_listener
  [[ -z "$LISTENER_PID" ]]
  if kill -0 -- "$ended_pid" 2>/dev/null; then
    printf 'Owned listener still exists after cleanup.\n' >&2
    return 1
  fi
}

trap cleanup_on_exit EXIT

if [[ "${1:-}" == --cleanup-self-test ]]; then
  test_cleanup_negative_cases
  printf 'Web UI listener cleanup negative tests: PASS\n'
  exit 0
fi
if [[ "${1:-}" == --simulate-early-failure ]]; then
  [[ $# -eq 2 ]] || exit 2
  printf '%s\n' "$WORK_DIR" > "$2"
  exit 23
fi

printf 'WEB_UI_PORT=8876\n' > "$CONFIG"
[[ "$(WEB_UI_CONFIG_FILE="$CONFIG" "$ROOT_DIR/web-ui-port.sh" get)" == 8876 ]]
WEB_UI_CONFIG_FILE="$CONFIG" "$ROOT_DIR/web-ui-port.sh" ensure >/dev/null
grep -Fxq 'WEB_UI_PORT=8876' "$CONFIG"

printf 'WEB_UI_PORT=8876\nWEB_UI_HTTPS=auto\nWEB_UI_CERT_FILE=/etc/pve/local/pve-ssl.pem\nWEB_UI_KEY_FILE=/etc/pve/local/pve-ssl.key\nWEB_UI_PAM_USER=admin\nWEB_UI_PUBLIC_ORIGIN=https://ui.example.test\nWEB_UI_TRUSTED_PROXY_CIDRS=127.0.0.1/32\n' > "$CONFIG"
[[ "$(WEB_UI_CONFIG_FILE="$CONFIG" "$ROOT_DIR/web-ui-port.sh" get)" == 8876 ]]
if [[ "$(id -u)" -eq 0 ]]; then
  WEB_UI_CONFIG_FILE="$CONFIG" "$ROOT_DIR/web-ui-port.sh" set 8877 >/dev/null
  grep -Fxq 'WEB_UI_HTTPS=auto' "$CONFIG"
  grep -Fxq 'WEB_UI_CERT_FILE=/etc/pve/local/pve-ssl.pem' "$CONFIG"
  grep -Fxq 'WEB_UI_KEY_FILE=/etc/pve/local/pve-ssl.key' "$CONFIG"
  grep -Fxq 'WEB_UI_PAM_USER=admin' "$CONFIG"
  grep -Fxq 'WEB_UI_PUBLIC_ORIGIN=https://ui.example.test' "$CONFIG"
  grep -Fxq 'WEB_UI_TRUSTED_PROXY_CIDRS=127.0.0.1/32' "$CONFIG"
fi

for invalid in 0 65536 abc -1 8765x ''; do
  if WEB_UI_CONFIG_FILE="$CONFIG" "$ROOT_DIR/web-ui-port.sh" set "$invalid" >/dev/null 2>&1; then
    echo "invalid port accepted: <$invalid>" >&2
    exit 1
  fi
done

test_cleanup_negative_cases
start_fixture_listener "$WORK_DIR/listener-port"
[[ -s "$PORT_FILE" ]]
LISTENER_PORT=$(<"$PORT_FILE")
printf 'WEB_UI_PORT=%s\n' "$LISTENER_PORT" > "$CONFIG"
if WEB_UI_CONFIG_FILE="$CONFIG" WEB_UI_PORT_OWN_PIDS='' "$ROOT_DIR/web-ui-port.sh" check >/dev/null 2>&1; then
  echo 'foreign listener was not detected' >&2
  exit 1
fi
kill -0 "$LISTENER_PID"
before=$(sha256sum "$CONFIG")
if WEB_UI_CONFIG_FILE="$CONFIG" WEB_UI_PORT_OWN_PIDS='' "$ROOT_DIR/web-ui-port.sh" set 18765 >/dev/null 2>&1; then
  echo 'port setter accepted a foreign listener' >&2
  exit 1
fi
[[ "$before" == "$(sha256sum "$CONFIG")" ]]
WEB_UI_CONFIG_FILE="$CONFIG" WEB_UI_PORT_OWN_PIDS="$LISTENER_PID" "$ROOT_DIR/web-ui-port.sh" check >/dev/null

if [[ "$(id -u)" -eq 0 ]]; then
  WEB_UI_CONFIG_FILE="$CONFIG" "$ROOT_DIR/web-ui-port.sh" set 8877 >/dev/null
  grep -Fxq 'WEB_UI_PORT=8877' "$CONFIG"
fi

grep -Fq 'mktemp' "$ROOT_DIR/web-ui-port.sh"
grep -Fq 'mv -f' "$ROOT_DIR/web-ui-port.sh"
echo 'Web UI port safety tests: PASS'
