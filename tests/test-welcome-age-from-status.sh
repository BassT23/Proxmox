#!/usr/bin/env bash
# shellcheck disable=SC2317
# The "Last Update Check" line of the welcome screen is aligned with the list
# under it: the age is the oldest package check among the targets in
# status.json. When the checks behind the list are far apart the oldest system
# is named and the most recent age is added. The mtime of check-output
# (rewritten by every run, including partial ones, and unrelated to the checks
# behind the list) is only the fallback when status.json has no usable
# timestamp.
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT

sed -n '/^TIME_CALCULTION () {/,/^}/p' "$ROOT_DIR/welcome-screen.sh" > "$WORK_DIR/age.sh"
test -s "$WORK_DIR/age.sh"

LOCAL_FILES="$WORK_DIR/local"
export LOCAL_FILES
mkdir -p "$LOCAL_FILES"

# write_status <check_status>:<minutes ago or none>...  (ids 100, 101, ...)
write_status() {
  python3 - "$LOCAL_FILES/status.json" "$@" <<'PY'
import json
import sys
from datetime import datetime, timedelta, timezone

path, *specs = sys.argv[1:]
now = datetime.now(timezone.utc)
targets = []
for index, spec in enumerate(specs):
    status, minutes = spec.split(":")
    target = {"id": str(100 + index), "type": "lxc", "check_status": status}
    if minutes != "none":
        moment = now - timedelta(minutes=int(minutes))
        target["package_checked_at"] = moment.isoformat(timespec="microseconds").replace("+00:00", "Z")
    targets.append(target)
json.dump({"schema_version": 1, "targets": targets}, open(path, "w", encoding="utf-8"))
PY
}

# Run the real function in a clean shell and print the line text.
age() {
  bash -c 'source "$1"; TIME_CALCULTION && printf "%s\n" "$AGE_TEXT"' _ "$WORK_DIR/age.sh"
}

expect() {
  local got
  got=$(age)
  if [[ "$got" != "$1" ]]; then
    printf 'expected: %s\n     got: %s\n' "$1" "$got" >&2
    exit 1
  fi
}

# 1. The oldest usable target is the age and is named, the most recent age is
#    added; not_checked and error targets are ignored even with an ancient
#    timestamp, and so is a target without a timestamp. A freshly written
#    check-output does not matter.
touch "$LOCAL_FILES/check-output"
write_status ok:10 updates_available:180 not_checked:99999 error:99999 ok:none
expect '3 hour(s) ago (101), most recent 10 minute(s) ago'

# 2. A single old check shows as old when check-output was just rewritten.
write_status ok:3000
expect '2 day(s) ago'

# 3. Checks that are close together stay one quiet line.
write_status ok:12 ok:10
expect '12 minute(s) ago'

# 4. Several systems at the oldest age: the first is named with a count.
write_status ok:3000 ok:3000 ok:3000 ok:10
expect '2 day(s) ago (100 +2), most recent 10 minute(s) ago'

# 5. Labels follow the list: node name for a host, id and name for a guest.
python3 - "$LOCAL_FILES/status.json" <<'PY'
import json
import sys
from datetime import datetime, timedelta, timezone

now = datetime.now(timezone.utc)
def stamp(minutes):
    return (now - timedelta(minutes=minutes)).isoformat().replace("+00:00", "Z")
json.dump({"targets": [
    {"id": "host:pve", "type": "host", "node": "pve", "check_status": "updates_available",
     "package_checked_at": stamp(4320)},
    {"id": "105", "type": "lxc", "name": "paperless-ngx", "check_status": "ok",
     "package_checked_at": stamp(15)},
]}, open(sys.argv[1], "w", encoding="utf-8"))
PY
expect '3 day(s) ago (pve), most recent 15 minute(s) ago'
python3 - "$LOCAL_FILES/status.json" <<'PY'
import json
import sys
from datetime import datetime, timedelta, timezone

now = datetime.now(timezone.utc)
def stamp(minutes):
    return (now - timedelta(minutes=minutes)).isoformat().replace("+00:00", "Z")
json.dump({"targets": [
    {"id": "host:pve", "type": "host", "node": "pve", "check_status": "ok", "package_checked_at": stamp(15)},
    {"id": "105", "type": "lxc", "name": "paperless-ngx", "check_status": "ok",
     "package_checked_at": stamp(300)},
]}, open(sys.argv[1], "w", encoding="utf-8"))
PY
expect '5 hour(s) ago (105 paperless-ngx), most recent 15 minute(s) ago'

# 6. Invalid status.json: fall back to the mtime of check-output.
printf '%s\n' '{not json' > "$LOCAL_FILES/status.json"
touch -d '2 days ago' "$LOCAL_FILES/check-output"
expect '2 day(s) ago'

# 7. status.json without any usable timestamp: same fallback.
write_status ok:none not_checked:5
touch -d '5 hours ago' "$LOCAL_FILES/check-output"
expect '5 hour(s) ago'

# 8. Nothing to read at all: the function reports it and the line is skipped.
rm -f "$LOCAL_FILES/status.json" "$LOCAL_FILES/check-output"
if age >/dev/null 2>&1; then
  echo "expected a failure without status.json and check-output" >&2
  exit 1
fi

# 9. status.json alone is enough, and a timestamp in the future counts as 0.
python3 - "$LOCAL_FILES/status.json" <<'PY'
import json
import sys
from datetime import datetime, timedelta, timezone

future = (datetime.now(timezone.utc) + timedelta(hours=2)).isoformat().replace("+00:00", "Z")
json.dump({"targets": [{"id": "1", "check_status": "ok", "package_checked_at": future}]},
          open(sys.argv[1], "w", encoding="utf-8"))
PY
expect '0 minute(s) ago'

# The call site prints the text and no longer requires check-output.
if awk '/check-output" \]\]; then$/ {gate=1; next} gate && /^  TIME_CALCULTION$/ {bad=1} {gate=0} END {exit !bad}' \
  "$ROOT_DIR/welcome-screen.sh"; then
  echo "welcome screen still gates the age on check-output" >&2
  exit 1
fi
grep -Fq 'if TIME_CALCULTION; then' "$ROOT_DIR/welcome-screen.sh"
# shellcheck disable=SC2016 # literal shell fragment is the assertion target.
grep -Fq 'Last Update Check: $AGE_TEXT' "$ROOT_DIR/welcome-screen.sh"

printf '%s\n' 'welcome age from status.json: PASS'
