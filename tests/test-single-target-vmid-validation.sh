#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT

# Extract only the production argument dispatcher.  The harness deliberately
# provides no Proxmox inventory, so accepted numeric arguments exercise the
# existing single-target fallback without contacting pvesh or a real node.
awk '/^ARGUMENTS \(\)/{capture=1} /^# Usage$/{if(capture) exit} capture{print}' \
  "$ROOT_DIR/update.sh" > "$WORK_DIR/arguments.sh"

cat > "$WORK_DIR/harness.sh" <<'HARNESS'
#!/usr/bin/env bash
set -euo pipefail

COMMAND=false
SINGLE_UPDATE=false
HEADLESS=false
EXIT_ON_ERROR=true
REMOTE_TARGET_DISPATCHED=false
ONLY=''
MODE=''
HEADER_INFO() { :; }
CONTAINER_UPDATE_START() { :; }
VM_UPDATE_START() { :; }
USAGE() { :; }
source "$1"

for target in 100 1234 12345 123456 123456789; do
  COMMAND=false
  SINGLE_UPDATE=false
  ONLY=''
  ARGUMENTS "$target"
  [[ "$COMMAND" == true && "$SINGLE_UPDATE" == true && "$ONLY" == "$target" ]]
done

for target in 12 1234567890 abc123; do
  if bash -c '
    set -euo pipefail
    COMMAND=false; SINGLE_UPDATE=false; HEADLESS=false; EXIT_ON_ERROR=true
    REMOTE_TARGET_DISPATCHED=false; ONLY=""; MODE=""
    HEADER_INFO() { :; }; CONTAINER_UPDATE_START() { :; }; VM_UPDATE_START() { :; }
    USAGE() { :; }
    source "$1"
    ARGUMENTS "$2"
  ' _ "$1" "$target"; then
    printf 'invalid VMID was accepted: %s\n' "$target" >&2
    exit 1
  fi
done

echo 'single-target VMID validation tests: PASS'
HARNESS
chmod 750 "$WORK_DIR/harness.sh"
bash "$WORK_DIR/harness.sh" "$WORK_DIR/arguments.sh"
