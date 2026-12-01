#!/usr/bin/env bash
# shellcheck disable=SC2317,SC1091,SC2034,SC2016
# The "Available Updates" block of the welcome screen: with nothing to list
# (no pending update, no reboot) it is one line, "Available Updates: none",
# without the S / N legend that explained nothing. With entries the header,
# legend and list are unchanged.
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT

export LOCAL_FILES="$WORK_DIR" STATUS_MODEL_FILE="$WORK_DIR/status.json" UU_WELCOME_COLOR=never
# shellcheck disable=SC1091
source "$ROOT_DIR/status-model.sh"
OR="" CL=""

# the real block, cut out of welcome-screen.sh
sed -n '/^if \[\[ -f "\$LOCAL_FILES\/status.json" \]\]; then$/,/^fi$/p' "$ROOT_DIR/welcome-screen.sh" > "$WORK_DIR/block.sh"
test -s "$WORK_DIR/block.sh"

# the block forces colour on; strip it
block() { source "$WORK_DIR/block.sh" | sed $'s/\x1b\\[[0-9;]*m//g'; }
fail() { printf '%s\n--- output ---\n%s\n' "$1" "$output" >&2; exit 1; }

# 1. Nothing pending: one line, no legend.
cat > "$WORK_DIR/status.json" <<'JSON'
{"schema_version": 1, "targets": [
  {"id":"host:alpha","type":"host","node":"alpha","check_status":"ok","reachable":true,"updates":{"available":0},"reboot_required":false},
  {"id":"guest:100","type":"lxc","name":"quiet","node":"alpha","check_status":"ok","reachable":true,"updates":{"available":0},"reboot_required":false}
]}
JSON
output=$(block)
first=$(sed -n 1p <<<"$output")
[[ "$first" == "Available Updates: none" ]] || fail "first line is not the none line"
if grep -Fq 'S = Security' <<<"$output"; then fail "legend printed with nothing to list"; fi

# 2. An update: header, legend, list.
cat > "$WORK_DIR/status.json" <<'JSON'
{"schema_version": 1, "targets": [
  {"id":"host:alpha","type":"host","node":"alpha","check_status":"updates_available","reachable":true,"updates":{"available":4},"reboot_required":false}
]}
JSON
output=$(block)
grep -Fxq 'Available Updates:' <<<"$output" || fail "missing header"
grep -Fxq 'S = Security / N = Normal' <<<"$output" || fail "missing legend"
grep -Fq 'alpha  Updates:4' <<<"$output" || fail "missing host line"
if grep -Fq 'none' <<<"$output"; then fail "none printed with entries"; fi

# 3. A reboot alone counts as an entry.
cat > "$WORK_DIR/status.json" <<'JSON'
{"schema_version": 1, "targets": [
  {"id":"host:alpha","type":"host","node":"alpha","check_status":"ok","reachable":true,"updates":{"available":0},"reboot_required":true}
]}
JSON
output=$(block)
grep -Fxq 'S = Security / N = Normal' <<<"$output" || fail "reboot only: missing legend"
grep -Fxq ' Reboot required' <<<"$output" || fail "reboot only: missing reboot line"

echo "welcome none-pending: ok"
