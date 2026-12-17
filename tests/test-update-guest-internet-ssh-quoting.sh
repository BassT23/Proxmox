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
extract_function "$ROOT_DIR/target-runtime.sh" RUN_SSH_COMMAND >> "$WORK_DIR/functions.sh"
for function_name in UPDATE_GUEST_INTERNET_COMMAND UPDATE_GUEST_INTERNET_SSH; do
  extract_function "$ROOT_DIR/update.sh" "$function_name" >> "$WORK_DIR/functions.sh"
done

mkdir "$WORK_DIR/bin"

# ssh joins its remaining arguments with single spaces and hands the result to
# the remote login shell, which splits it again.  Emulate exactly that.
cat > "$WORK_DIR/bin/ssh" <<'SSH'
#!/usr/bin/env bash
while [[ $# -gt 0 ]]; do
  case "$1" in
    -q) shift;;
    -o|-p|-i) shift 2;;
    *@*) shift; break;;
    *) shift;;
  esac
done
exec sh -c "$*"
SSH

# A ping that, like the real one, fails without a destination.
cat > "$WORK_DIR/bin/ping" <<'PING'
#!/usr/bin/env bash
dest=''
for arg in "$@"; do
  case "$arg" in -*) ;; *) dest=$arg;; esac
done
[[ -n "$dest" ]] || exit 2
printf '%s\n' "$dest" >> "$PING_LOG"
PING
chmod 755 "$WORK_DIR/bin/ssh" "$WORK_DIR/bin/ping"

cat > "$WORK_DIR/harness.sh" <<'HARNESS'
#!/usr/bin/env bash
set -euo pipefail
source "$1/functions.sh"
export PATH="$1/bin:$PATH"
export PING_LOG="$1/ping.log"
: > "$PING_LOG"

CHECK_URL_EXE=ping
CHECK_URL=example.invalid

UPDATE_GUEST_INTERNET_SSH 192.0.2.10 22 root || {
  echo 'ssh VM internet probe failed although the destination is reachable' >&2
  exit 1
}
[[ "$(cat "$PING_LOG")" == example.invalid ]] || {
  echo "probe did not reach ping with the destination: $(cat "$PING_LOG")" >&2
  exit 1
}

echo 'ssh VM internet probe quoting: PASS'
HARNESS
chmod 750 "$WORK_DIR/harness.sh"

bash "$WORK_DIR/harness.sh" "$WORK_DIR"
