#!/usr/bin/env bash
# shellcheck disable=SC2317
# The welcome screen keeps telling that a system needs a reboot. Before the
# status.json renderer, a host with a pending reboot was listed even with no
# updates ("Host : name" plus "Reboot required"). The renderer listed only
# targets with updates and tagged only guest lines. A checked target with
# reboot_required is listed without updates, a host that needs a reboot is
# written as before ("Host : name", then " Reboot required" on its own line),
# and a target that was not checked successfully is still left out.
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT

export LOCAL_FILES="$WORK_DIR" STATUS_MODEL_FILE="$WORK_DIR/status.json" UU_WELCOME_COLOR=never
# shellcheck disable=SC1091
source "$ROOT_DIR/status-model.sh"

render() { STATUS_MODEL_RENDER_WELCOME "$WORK_DIR/status.json"; }

fail() {
  printf '%s\n--- output ---\n%s\n' "$1" "$output" >&2
  exit 1
}

has_line() { grep -Fxq -- "$1" <<<"$output" || fail "missing line: '$1'"; }
# the line right after a given line
next_is() { [[ "$(grep -Fx -A1 -- "$1" <<<"$output" | sed -n 2p)" == "$2" ]] || fail "'$2' does not follow '$1'"; }
lacks() { if grep -Fq -- "$1" <<<"$output"; then fail "unexpected text: '$1'"; fi; }

# 1. A host that only needs a reboot is listed with the tag and no count.
#    A reboot-only guest of another node is listed under its host.
cat > "$WORK_DIR/status.json" <<'JSON'
{"schema_version": 1, "targets": [
  {"id":"host:alpha","type":"host","node":"alpha","name":"alpha","check_status":"updates_available","reachable":true,"updates":{"available":0},"reboot_required":true},
  {"id":"host:beta","type":"host","node":"beta","name":"beta","check_status":"ok","reachable":true,"updates":{"available":0},"reboot_required":false},
  {"id":"guest:210","type":"lxc","name":"storage","node":"beta","check_status":"ok","reachable":true,"updates":{"available":0},"reboot_required":true},
  {"id":"host:gamma","type":"host","node":"gamma","check_status":"ok","reachable":true,"updates":{"available":0},"reboot_required":false},
  {"id":"guest:310","type":"lxc","name":"quiet","node":"gamma","check_status":"ok","reachable":true,"updates":{"available":0},"reboot_required":false}
]}
JSON
output=$(render)
has_line 'Host : alpha'
next_is 'Host : alpha' ' Reboot required'
has_line 'beta'
has_line '  210 storage Updates:0  Reboot'
lacks 'gamma'
lacks 'quiet'

# 2. A host with updates and a pending reboot: counts first, then the tag.
#    The split count form and the plain count form both get it.
cat > "$WORK_DIR/status.json" <<'JSON'
{"schema_version": 1, "targets": [
  {"id":"host:alpha","type":"host","node":"alpha","check_status":"updates_available","reachable":true,"normal_updates":2,"security_updates":1,"updates":{"available":3},"reboot_required":true},
  {"id":"host:beta","type":"host","node":"beta","check_status":"updates_available","reachable":true,"updates":{"available":4},"reboot_required":true}
]}
JSON
output=$(render)
has_line 'Host : alpha  S:1 N:2'
next_is 'Host : alpha  S:1 N:2' ' Reboot required'
has_line 'Host : beta  Updates:4'
next_is 'Host : beta  Updates:4' ' Reboot required'

# 3. Only a successful check counts: an error, an offline or an unreachable
#    target is never listed for its reboot flag alone.
cat > "$WORK_DIR/status.json" <<'JSON'
{"schema_version": 1, "targets": [
  {"id":"host:alpha","type":"host","node":"alpha","check_status":"error","reachable":true,"updates":{"available":null},"reboot_required":true},
  {"id":"guest:100","type":"vm","name":"off","node":"alpha","check_status":"offline","reachable":false,"updates":{"available":null},"reboot_required":true},
  {"id":"guest:101","type":"vm","name":"down","node":"alpha","check_status":"ok","reachable":false,"updates":{"available":0},"reboot_required":true}
]}
JSON
output=$(render)
lacks 'alpha'
lacks 'Reboot'

# 4. Only the literal true counts (null, missing and "true" strings do not).
cat > "$WORK_DIR/status.json" <<'JSON'
{"schema_version": 1, "targets": [
  {"id":"host:alpha","type":"host","node":"alpha","check_status":"ok","reachable":true,"updates":{"available":0},"reboot_required":null},
  {"id":"host:beta","type":"host","node":"beta","check_status":"ok","reachable":true,"updates":{"available":0}},
  {"id":"host:gamma","type":"host","node":"gamma","check_status":"ok","reachable":true,"updates":{"available":0},"reboot_required":"true"}
]}
JSON
output=$(render)
lacks 'alpha'
lacks 'beta'
lacks 'gamma'
lacks 'Reboot'

# 5. An external target that needs a reboot is listed without updates.
cat > "$WORK_DIR/status.json" <<'JSON'
{"schema_version": 1, "targets": [
  {"id":"external:ext-1","type":"external","name":"Backup service","node":"","check_status":"ok","reachable":true,"updates":{"available":0},"reboot_required":true},
  {"id":"external:ext-2","type":"external","name":"Quiet service","node":"","check_status":"ok","reachable":true,"updates":{"available":0},"reboot_required":false}
]}
JSON
output=$(render)
has_line 'External'
grep -Fq 'Backup service' <<<"$output" || fail "external reboot target not listed"
grep -F 'Backup service' <<<"$output" | grep -Fq 'Reboot' || fail "external reboot tag missing"
lacks 'Quiet service'

# 6. Nothing to report still prints no node block at all.
cat > "$WORK_DIR/status.json" <<'JSON'
{"schema_version": 1, "targets": [
  {"id":"host:alpha","type":"host","node":"alpha","check_status":"ok","reachable":true,"updates":{"available":0},"reboot_required":false}
]}
JSON
output=$(render)
lacks 'alpha'

echo "welcome reboot-required checks passed"
