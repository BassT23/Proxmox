#!/usr/bin/env bash
# shellcheck disable=SC2317
# The post-update status capture refreshes a guest after its mutation
# reservation is completed.  It used to run only when the job runner set
# UU_POST_UPDATE_STATUS_CAPTURE=true, so a plain CLI "update" left every guest
# invalidated until the next check.  It now runs by default and the variable is
# only an opt-out (=false).
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
export WORK_DIR
trap 'rm -rf -- "$WORK_DIR"' EXIT

sed -n '/^CAPTURE_POST_UPDATE_STATUS() {/,/^}/p' "$ROOT_DIR/update.sh" > "$WORK_DIR/capture.sh"
test -s "$WORK_DIR/capture.sh"

cat > "$WORK_DIR/check.sh" <<'EOF'
#!/usr/bin/env bash
printf '%s %s\n' "$1" "$2" >> "$WORK_DIR/check-calls"
exit 0
EOF
chmod 750 "$WORK_DIR/check.sh"

LOCAL_FILES="$WORK_DIR/local"
TEMP_STATE_DIR="$LOCAL_FILES/temp"
CHECK_SCRIPT="$WORK_DIR/check.sh"
mkdir -p "$TEMP_STATE_DIR"
: > "$LOCAL_FILES/status-model.sh"
export LOCAL_FILES TEMP_STATE_DIR CHECK_SCRIPT
unset UU_REMOTE_WORK_DIR

STATUS_MODEL_VALIDATE_TARGET_FILE() { return 0; }
# shellcheck disable=SC1091
source "$WORK_DIR/capture.sh"

# Unset, as in a CLI run: the capture runs.
unset UU_POST_UPDATE_STATUS_CAPTURE
: > "$WORK_DIR/check-calls"
CAPTURE_POST_UPDATE_STATUS 104 ccontainer
grep -Fxq 'ccontainer 104' "$WORK_DIR/check-calls"
grep -Fxq 0 "$TEMP_STATE_DIR/post-update-status.rc"

# Set by the job runner: still runs.
rm -f -- "$TEMP_STATE_DIR/post-update-status.rc"
: > "$WORK_DIR/check-calls"
UU_POST_UPDATE_STATUS_CAPTURE=true CAPTURE_POST_UPDATE_STATUS 815 cvm
grep -Fxq 'cvm 815' "$WORK_DIR/check-calls"

# Explicit opt-out: no check, no marker.
rm -f -- "$TEMP_STATE_DIR/post-update-status.rc"
: > "$WORK_DIR/check-calls"
UU_POST_UPDATE_STATUS_CAPTURE=false CAPTURE_POST_UPDATE_STATUS 104 ccontainer
test ! -s "$WORK_DIR/check-calls"
test ! -e "$TEMP_STATE_DIR/post-update-status.rc"

printf '%s\n' 'CLI post-update capture default: PASS'
