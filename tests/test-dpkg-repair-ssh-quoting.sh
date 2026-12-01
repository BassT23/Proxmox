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

extract_function "$ROOT_DIR/target-runtime.sh" RUN_SSH_COMMAND > "$WORK_DIR/functions.sh"
extract_function "$ROOT_DIR/update.sh" DPKG_REPAIR_RUN_SSH >> "$WORK_DIR/functions.sh"
mkdir "$WORK_DIR/bin"

# ssh flattens the remaining arguments before the remote login shell parses
# them. This is the transport boundary that broke the old bash -c form.
cat > "$WORK_DIR/bin/ssh" <<'SSH'
#!/usr/bin/env bash
set -euo pipefail
while [[ $# -gt 0 ]]; do
  case "$1" in
    -q) shift ;;
    -o|-p|-i) shift 2 ;;
    *@*) shift; break ;;
    *) shift ;;
  esac
done
exec sh -c "$*"
SSH

# This fake never touches the host package manager. It only succeeds when the
# intended dpkg arguments reach the remote shell.
cat > "$WORK_DIR/bin/dpkg" <<'DPKG'
#!/usr/bin/env bash
set -euo pipefail
case "$*" in
  '--audit'|'--configure -a --force-confdef --force-confold') exit 0 ;;
  *) printf 'unexpected dpkg arguments: %s\n' "$*" >&2; exit 97 ;;
esac
DPKG
chmod 755 "$WORK_DIR/bin/ssh" "$WORK_DIR/bin/dpkg"

cat > "$WORK_DIR/harness.sh" <<'HARNESS'
#!/usr/bin/env bash
set -euo pipefail
source "$1/functions.sh"
export PATH="$1/bin:$PATH"
timeout() { shift; "$@"; }
DPKG_REPAIR_TIMEOUT=5

DPKG_REPAIR_RUN_SSH audit 192.0.2.10 22 root
DPKG_REPAIR_RUN_SSH repair 192.0.2.10 22 root
printf '%s\n' 'SSH dpkg repair quoting: PASS'
HARNESS
chmod 750 "$WORK_DIR/harness.sh"

bash "$WORK_DIR/harness.sh" "$WORK_DIR"
