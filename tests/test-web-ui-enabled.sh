#!/bin/bash
# WEB_UI_ENABLED=false keeps the installer from enabling or starting the Web UI service.
set -euo pipefail

ROOT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf "$WORK_DIR"' EXIT
CONFIG="$WORK_DIR/web-ui.conf"
PORT="$ROOT_DIR/web-ui-port.sh"

enabled() { WEB_UI_CONFIG_FILE="$CONFIG" "$PORT" enabled 2>/dev/null; }

# No file and no key: the service stays part of a normal install.
rm -f "$CONFIG"
[[ "$(enabled)" == true ]]
printf 'WEB_UI_PORT=8876\n' > "$CONFIG"
[[ "$(enabled)" == true ]]

# The key is a known setting, so the port helper keeps accepting the file.
printf 'WEB_UI_PORT=8876\nWEB_UI_ENABLED=false\n' > "$CONFIG"
[[ "$(WEB_UI_CONFIG_FILE="$CONFIG" "$PORT" get)" == 8876 ]]
WEB_UI_CONFIG_FILE="$CONFIG" "$PORT" ensure >/dev/null
[[ "$(enabled)" == false ]]
printf 'WEB_UI_PORT=8876\nWEB_UI_ENABLED="false"\n' > "$CONFIG"
[[ "$(enabled)" == false ]]
printf 'WEB_UI_PORT=8876\nWEB_UI_ENABLED=true\n' > "$CONFIG"
[[ "$(enabled)" == true ]]

printf "WEB_UI_PORT=8876\nWEB_UI_ENABLED='false'\n" > "$CONFIG"
[[ "$(enabled)" == false ]]

# A typo, a duplicate or an unmatched or mismatched quote is refused instead of guessed.
for bad in 'WEB_UI_ENABLED=no' 'WEB_UI_ENABLED=' 'WEB_UI_ENABLED=false
WEB_UI_ENABLED=true' 'WEB_UI_ENABLED="false' 'WEB_UI_ENABLED=false"' "WEB_UI_ENABLED='false" \
  "WEB_UI_ENABLED=false'" "WEB_UI_ENABLED='false\"" "WEB_UI_ENABLED=\"false'" 'WEB_UI_ENABLED="' "WEB_UI_ENABLED='" \
  'WEB_UI_ENABLED=""' "WEB_UI_ENABLED='true\"" 'WEB_UI_ENABLED="tr"ue'; do
  printf 'WEB_UI_PORT=8876\n%s\n' "$bad" > "$CONFIG"
  if enabled >/dev/null; then echo "accepted: <$bad>" >&2; exit 1; fi
done

# SETUP_WEB_SERVICE from install.sh, with systemctl stubbed.
STUB_LOG="$WORK_DIR/systemctl.log"
: > "$STUB_LOG"
systemctl() { printf '%s\n' "$*" >> "$STUB_LOG"; }
eval "$(awk '/^SETUP_WEB_SERVICE \(\) \{$/{p=1} p{print} p&&/^}$/{exit}' "$ROOT_DIR/install.sh")"
export WEB_UI_PORT_SCRIPT="$PORT"
export WEB_SERVICE_NAME=ultimate-updater-web.service
WEB_SERVICE_PATH="$WORK_DIR/$WEB_SERVICE_NAME"
LOCAL_FILES="$WORK_DIR/local"
mkdir -p "$LOCAL_FILES/web-ui"
: > "$WEB_SERVICE_PATH"; : > "$LOCAL_FILES/web-ui/server.py"
export WEB_UI_CONFIG_FILE="$CONFIG"

for action in start restart; do
  : > "$STUB_LOG"
  printf 'WEB_UI_PORT=18876\nWEB_UI_ENABLED=false\n' > "$CONFIG"
  SETUP_WEB_SERVICE "$action" >/dev/null
  [[ ! -s "$STUB_LOG" ]] || { echo "systemctl called with WEB_UI_ENABLED=false ($action):" >&2; cat "$STUB_LOG" >&2; exit 1; }

  : > "$STUB_LOG"
  printf 'WEB_UI_PORT=18876\n' > "$CONFIG"
  SETUP_WEB_SERVICE "$action" >/dev/null
  grep -Fxq "enable $WEB_SERVICE_NAME" "$STUB_LOG"
  grep -Fxq "$action $WEB_SERVICE_NAME" "$STUB_LOG"
done

# START_INITIAL_INVENTORY: with the Web UI off it must not leave a start_failed
# marker, which would block the first inventory once the Web UI is enabled.
eval "$(awk '/^START_INITIAL_INVENTORY \(\) \{$/{p=1} p{print} p&&/^}$/{exit}' "$ROOT_DIR/install.sh")"
export INITIAL_INVENTORY_STATE_FILE="$WORK_DIR/state/initial-inventory.state"
export INITIAL_INVENTORY_LOCK_FILE="$WORK_DIR/state/initial-inventory.lock"
systemctl() { return 1; }

printf 'WEB_UI_PORT=18876\nWEB_UI_ENABLED=false\n' > "$CONFIG"
START_INITIAL_INVENTORY >/dev/null 2>&1
[[ ! -e "$INITIAL_INVENTORY_STATE_FILE" ]] || { echo 'marker written with WEB_UI_ENABLED=false' >&2; exit 1; }

printf 'WEB_UI_PORT=18876\nWEB_UI_ENABLED="false\n' > "$CONFIG"
START_INITIAL_INVENTORY >/dev/null 2>&1
[[ ! -e "$INITIAL_INVENTORY_STATE_FILE" ]] || { echo 'marker written with an invalid WEB_UI_ENABLED' >&2; exit 1; }

# Control: Web UI on and the service not active keeps the existing failure marker.
printf 'WEB_UI_PORT=18876\n' > "$CONFIG"
START_INITIAL_INVENTORY >/dev/null 2>&1
grep -Fxq 'state=start_failed' "$INITIAL_INVENTORY_STATE_FILE"
rm -f "$INITIAL_INVENTORY_STATE_FILE"

printf 'WEB_UI_PORT=18876\nWEB_UI_ENABLED=maybe\n' > "$CONFIG"
if SETUP_WEB_SERVICE start >/dev/null 2>&1; then echo 'invalid WEB_UI_ENABLED did not fail the setup' >&2; exit 1; fi

echo 'Web UI enabled switch tests: PASS'
