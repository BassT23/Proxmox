#!/bin/bash

# Optional Ultimate Updater-owned target selection.
# The legacy Proxmox tag filter remains authoritative unless the explicit
# config switch enables this file's rules.

TARGET_SELECTION_FILE="${UU_TARGET_SELECTION_FILE:-${UU_LOCAL_FILES:-/etc/ultimate-updater}/target-selection.json}"

TARGET_SELECTION_ENABLED() {
  [[ "${USE_INTERNAL_TARGET_SELECTION:-false}" == true ]] || return 1
  [[ ! -e "$TARGET_SELECTION_FILE" ]] && return 0
  [[ -r "$TARGET_SELECTION_FILE" ]] || return 1
  python3 - "$TARGET_SELECTION_FILE" "${UU_FILTER_SCOPE:-update}" <<'PY'
import json
import sys

path, scope = sys.argv[1:]
try:
    with open(path, encoding="utf-8") as source:
        data = json.load(source)
except (OSError, ValueError, TypeError):
    raise SystemExit(1)
raise SystemExit(0 if isinstance(data, dict) and data.get("schema_version") == 1 and scope in {"check", "update"} else 1)
PY
}

# Create the persistent empty state once, without replacing a file that may
# have been created concurrently or already contain user selections.
TARGET_SELECTION_INITIALIZE() {
  local directory temporary
  [[ -e "$TARGET_SELECTION_FILE" || -L "$TARGET_SELECTION_FILE" ]] && return 0
  directory="${TARGET_SELECTION_FILE%/*}"
  [[ "$directory" != "$TARGET_SELECTION_FILE" ]] || directory=.
  mkdir -p -- "$directory" || return 1
  temporary=$(mktemp "$directory/.target-selection.XXXXXX") || return 1
  if ! printf '%s\n' '{"schema_version":1,"check":{},"update":{}}' > "$temporary"; then
    rm -f -- "$temporary"
    return 1
  fi
  chmod 600 "$temporary" || { rm -f -- "$temporary"; return 1; }
  if [[ "$(id -u)" -eq 0 ]]; then
    chown root:root "$temporary" || { rm -f -- "$temporary"; return 1; }
  fi
  # A hard-link create is atomic and refuses to replace an existing path.
  if ln -- "$temporary" "$TARGET_SELECTION_FILE" 2>/dev/null; then
    rm -f -- "$temporary"
    return 0
  fi
  rm -f -- "$temporary"
  [[ -e "$TARGET_SELECTION_FILE" || -L "$TARGET_SELECTION_FILE" ]]
}

TARGET_SELECTION_STATE() {
  local scope="$1" candidate_ids="${2:-}"
  TARGET_SELECTION_ENABLED || return 1
  python3 - "$TARGET_SELECTION_FILE" "$scope" "$candidate_ids" <<'PY'
import json
import sys

path, scope, raw_ids = sys.argv[1:]
try:
    with open(path, encoding="utf-8") as source:
        data = json.load(source)
except FileNotFoundError:
    data = {"schema_version": 1}
except (OSError, ValueError, TypeError):
    raise SystemExit(1)
rules = data.get(scope, {}) if isinstance(data, dict) else {}
if not isinstance(rules, dict):
    rules = {}
ids = [item for item in raw_ids.split() if item]
valid = {item for item in ids if isinstance(item, str) and item}

def canonical(value):
    if value.startswith("guest:") and value[6:].isdigit():
        return value[6:]
    return value

normalized = {}
for key, value in rules.items():
    if not isinstance(key, str) or not isinstance(value, str) or value not in {"only", "exclude"}:
        raise SystemExit(1)
    identity = canonical(key)
    if identity in normalized and normalized[identity] != value:
        raise SystemExit(1)
    normalized[identity] = value
configured_only = {key for key, value in normalized.items() if value == "only"}
canonical_valid = {canonical(item) for item in valid}
only = configured_only & canonical_valid
exclude = {key for key, value in normalized.items()
           if value == "exclude" and key in canonical_valid}
selected = (only if configured_only else canonical_valid) - exclude
print(" ".join(item for item in ids if canonical(item) in selected))
PY
}

TARGET_SELECTION_ALLOWS() {
  local scope="$1" target_id="$2" selected
  local candidate_ids="${3:-$target_id}"
  [[ "${USE_INTERNAL_TARGET_SELECTION:-false}" == true ]] || return 0
  selected=$(TARGET_SELECTION_STATE "$scope" "$candidate_ids") || return 1
  [[ " $selected " == *" $target_id "* ]]
}

TARGET_SELECTION_HOST_REQUIRED() {
  local scope="$1" host_id="$2" guest_rules
  TARGET_SELECTION_ENABLED || return 1
  TARGET_SELECTION_ALLOWS "$scope" "$host_id" "$host_id" && return 0
  guest_rules=$(python3 - "$TARGET_SELECTION_FILE" "$scope" <<'PY'
import json
import sys

try:
    with open(sys.argv[1], encoding="utf-8") as source:
        data = json.load(source)
except (OSError, ValueError, TypeError):
    raise SystemExit(1)
rules = data.get(sys.argv[2], {}) if isinstance(data, dict) else {}
if not isinstance(rules, dict):
    raise SystemExit(1)
print("yes" if any(key.isdigit() or key.startswith("guest:") for key in rules) else "no")
PY
  ) || return 1
  [[ "$guest_rules" == yes ]]
}

# Return the selected guest IDs owned by one canonical cluster node. The
# inventory is supplied by the controller's existing read-only
# /cluster/resources resolver; an unreadable or ambiguous inventory is an
# error, never an empty selection. Output follows TARGET_SELECTION_STATE's
# global "only" and per-target "exclude" semantics.
TARGET_SELECTION_SELECTED_GUESTS_FOR_NODE() {
  local scope="$1" node="$2" resources_json="$3"
  local include_lxc="${4:-true}" include_vm="${5:-true}" selected
  TARGET_SELECTION_ENABLED || return 2
  [[ "$node" =~ ^[A-Za-z0-9_.-]+$ ]] || return 2
  [[ "$include_lxc" == true || "$include_vm" == true ]] || { printf '\n'; return 0; }
  selected=$(python3 -c '
import json
import re
import sys

selection_path, scope, wanted_node, include_lxc, include_vm = sys.argv[1:]
try:
    with open(selection_path, encoding="utf-8") as source:
        selection = json.load(source)
except FileNotFoundError:
    selection = {"schema_version": 1}
except (OSError, UnicodeError, ValueError, TypeError):
    raise SystemExit(2)
if not isinstance(selection, dict) or selection.get("schema_version") != 1:
    raise SystemExit(2)
rules = selection.get(scope, {})
if (not isinstance(rules, dict) or
        any(not isinstance(value, str) or value not in {"only", "exclude"}
            for value in rules.values())):
    raise SystemExit(2)

def canonical(value):
    if value.startswith("guest:") and value[6:].isdigit():
        return value[6:]
    return value

normalized = {}
for key, value in rules.items():
    if not isinstance(key, str):
        raise SystemExit(2)
    identity = canonical(key)
    if identity in normalized and normalized[identity] != value:
        raise SystemExit(2)
    normalized[identity] = value
try:
    resources = json.load(sys.stdin)
except (OSError, UnicodeError, ValueError, TypeError):
    raise SystemExit(2)
if not isinstance(resources, list):
    raise SystemExit(2)

include = {"lxc": include_lxc == "true", "qemu": include_vm == "true"}
node_ids = []
owners = {}
guest_types = {}
for item in resources:
    if not isinstance(item, dict):
        continue
    kind = item.get("type")
    if kind not in include or not include[kind]:
        continue
    raw_id = item.get("vmid", item.get("id"))
    if isinstance(raw_id, str) and "/" in raw_id:
        raw_id = raw_id.rsplit("/", 1)[-1]
    guest_id = str(raw_id or "")
    owner = item.get("node")
    if not re.fullmatch(r"[0-9]+", guest_id) or not isinstance(owner, str) or not owner:
        raise SystemExit(2)
    if guest_id in owners:
        raise SystemExit(2)
    owners[guest_id] = owner
    guest_types[guest_id] = "lxc" if kind == "lxc" else "vm"
    if owner == wanted_node:
        node_ids.append(guest_id)

configured_only = {key for key, value in normalized.items() if value == "only"}
only = configured_only & set(node_ids)
excluded = {key for key, value in normalized.items() if value == "exclude" and key in node_ids}
selected = (only if configured_only else set(node_ids)) - excluded
print(" ".join(f"{guest_id}:{guest_types[guest_id]}" for guest_id in node_ids if guest_id in selected))
' "$TARGET_SELECTION_FILE" "$scope" "$node" "$include_lxc" "$include_vm" <<< "$resources_json") || return 2
  printf '%s\n' "$selected"
}

TARGET_SELECTION_SELECTED_GUEST_IDS_FOR_NODE() {
  local scope="$1" node="$2" resources_json="$3" include_lxc="${4:-true}" include_vm="${5:-true}"
  local guests guest id
  guests=$(TARGET_SELECTION_SELECTED_GUESTS_FOR_NODE "$scope" "$node" "$resources_json" \
    "$include_lxc" "$include_vm") || return $?
  for guest in $guests; do
    id="${guest%%:*}"
    [[ "$id" =~ ^[0-9]+$ ]] || return 2
    printf '%s ' "$id"
  done
  printf '\n'
}

TARGET_SELECTION_GUEST_ONLY_REQUIRES_HOST() {
  local scope="$1"
  TARGET_SELECTION_ENABLED || return 1
  python3 - "$TARGET_SELECTION_FILE" "$scope" <<'PY'
import json
import sys

try:
    with open(sys.argv[1], encoding="utf-8") as source:
        data = json.load(source)
except (OSError, ValueError, TypeError):
    raise SystemExit(1)
rules = data.get(sys.argv[2], {}) if isinstance(data, dict) else {}
if not isinstance(rules, dict):
    raise SystemExit(1)
raise SystemExit(0 if any(value == "only" and (key.isdigit() or key.startswith("guest:"))
                          for key, value in rules.items()) else 1)
PY
}

TARGET_SELECTION_HAS_GUEST_ONLY() {
  local scope="$1"
  TARGET_SELECTION_ENABLED || return 1
  python3 - "$TARGET_SELECTION_FILE" "$scope" <<'PY'
import json
import sys

try:
    with open(sys.argv[1], encoding="utf-8") as source:
        data = json.load(source)
except (OSError, ValueError, TypeError):
    raise SystemExit(1)
rules = data.get(sys.argv[2], {}) if isinstance(data, dict) else {}
if not isinstance(rules, dict):
    raise SystemExit(1)
raise SystemExit(0 if any(value == "only" and (key.isdigit() or key.startswith("guest:"))
                          for key, value in rules.items()) else 1)
PY
}

TARGET_SELECTION_HAS_HOST_ONLY() {
  local scope="$1"
  TARGET_SELECTION_ENABLED || return 1
  python3 - "$TARGET_SELECTION_FILE" "$scope" <<'PY'
import json
import sys

try:
    with open(sys.argv[1], encoding="utf-8") as source:
        data = json.load(source)
except (OSError, ValueError, TypeError):
    raise SystemExit(1)
rules = data.get(sys.argv[2], {}) if isinstance(data, dict) else {}
if not isinstance(rules, dict):
    raise SystemExit(1)
raise SystemExit(0 if any(value == "only" and key.startswith("host:")
                          for key, value in rules.items()) else 1)
PY
}

TARGET_SELECTION_WRITE() {
  local content="$1" directory temporary
  directory="${TARGET_SELECTION_FILE%/*}"
  [[ "$directory" != "$TARGET_SELECTION_FILE" ]] || directory=.
  mkdir -p -- "$directory" || return 1
  temporary=$(mktemp "$directory/.target-selection.XXXXXX") || return 1
  if ! printf '%s\n' "$content" > "$temporary"; then
    rm -f -- "$temporary"
    return 1
  fi
  chmod 600 "$temporary" || { rm -f -- "$temporary"; return 1; }
  if [[ "$(id -u)" -eq 0 ]]; then chown root:root "$temporary" || { rm -f -- "$temporary"; return 1; }; fi
  mv -f -- "$temporary" "$TARGET_SELECTION_FILE"
}
