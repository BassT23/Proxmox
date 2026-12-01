#!/bin/bash

##################
# Welcome-Screen #
##################

# shellcheck disable=SC2034

VERSION="3.0"

# Variable / Function
LOCAL_FILES="${LOCAL_FILES:-/etc/ultimate-updater}"
CONFIG_FILE="$LOCAL_FILES/update.conf"
BRANCH=$(awk -F'"' '/^USED_BRANCH=/ {print $2}' "$CONFIG_FILE")
CHECK_OUTPUT=0
if [[ -f "$LOCAL_FILES/check-output" ]]; then
  CHECK_OUTPUT=$(stat -c%s "$LOCAL_FILES/check-output")
fi

# Colors
BL="\e[36m"
OR="\e[1;33m"
GN="\e[1;92m"
CL="\e[0m"

# shellcheck disable=SC1091
. "$LOCAL_FILES/tag-filter.sh"
# shellcheck disable=SC1091
. "$LOCAL_FILES/status-model.sh"

# Version Check. This path intentionally uses only the local cache so SSH/MOTD
# login never waits for GitHub or another external service.
VERSION_CHECK () {
  local local_version candidate remote_version
  local -a candidates

  local_version=$(awk -F'"' '/^VERSION=/ {print $2; exit}' "$LOCAL_FILES/update.sh")
  echo -e "${BL}  Repo: ${OR}https://github.com/BassT23/Proxmox${CL}"
  echo -e "  Branch: ${OR}${BRANCH}${CL}"
  echo
  if ! READ_VERSION_CACHE; then
    echo -e "${OR}  Version cache unavailable; showing local version only.${CL}"
    echo -e "              Version: $local_version"
    echo
    return 0
  fi
  if [[ "$CACHE_FRESH" != true ]]; then
    echo -e "${OR}  Cached version information is stale.${CL}"
  fi

  case "$BRANCH" in
    master) candidates=(master) ;;
    beta) candidates=(master beta) ;;
    develop) candidates=(master beta develop) ;;
    *)
      echo -e "${OR}  Unknown branch '$BRANCH'; showing local version only.${CL}"
      echo -e "              Version: $local_version"
      echo
      return 0
      ;;
  esac

  VERSION_NOT_SHOW=false
  for candidate in "${candidates[@]}"; do
    case "$candidate" in
      master) remote_version=$CACHE_MASTER_VERSION ;;
      beta) remote_version=$CACHE_BETA_VERSION ;;
      develop) remote_version=$CACHE_DEVELOP_VERSION ;;
    esac
    if version_is_less "$local_version" "$remote_version"; then
      echo -e "${OR}       *** A newer version is available ***${CL}\n\
        Installed: $local_version / $candidate: $remote_version\n\
        ${OR}You can update with <update -up>${CL}"
      echo
      VERSION_NOT_SHOW=true
      break
    fi
  done
  if [[ "$VERSION_NOT_SHOW" != true ]]; then
    echo -e "${GN}       The Ultimate Updater is UpToDate${CL}"
    echo -e "              Version: $local_version"
    echo
  fi
}

READ_WRITE_CONFIG () {
  WITH_HOST=$(awk -F'"' '/^CHECK_WITH_HOST=/ {print $2}' "$CONFIG_FILE")
  WITH_LXC=$(awk -F'"' '/^CHECK_WITH_LXC=/ {print $2}' "$CONFIG_FILE")
  WITH_VM=$(awk -F'"' '/^CHECK_WITH_VM=/ {print $2}' "$CONFIG_FILE")
  RUNNING=$(awk -F'"' '/^CHECK_RUNNING_CONTAINER=/ {print $2}' "$CONFIG_FILE")
  STOPPED=$(awk -F'"' '/^CHECK_STOPPED_CONTAINER=/ {print $2}' "$CONFIG_FILE")
  EXCLUDED=$(awk -F'"' '/^EXCLUDE_UPDATE_CHECK=/ {print $2}' "$CONFIG_FILE")
  ONLY=$(awk -F'"' '/^ONLY_UPDATE_CHECK=/ {print $2}' "$CONFIG_FILE")
  USE_INTERNAL_TARGET_SELECTION=$(awk -F'"' '/^USE_INTERNAL_TARGET_SELECTION=/ {print $2}' "$CONFIG_FILE")
  if [[ -f "$LOCAL_FILES/tag-filter.sh" ]]; then
    # shellcheck disable=SC1091
    . "$LOCAL_FILES/tag-filter.sh"
    if declare -f apply_only_exclude_tags >/dev/null 2>&1; then
      apply_only_exclude_tags ONLY EXCLUDED
    fi
  fi
  if [[ "$USE_INTERNAL_TARGET_SELECTION" == true ]]; then
    selection_file="${UU_TARGET_SELECTION_FILE:-$LOCAL_FILES/target-selection.json}"
    if [[ -r "$selection_file" ]] && python3 - "$selection_file" <<'PY' >/dev/null 2>&1
import json
import sys
with open(sys.argv[1], encoding="utf-8") as source:
    data = json.load(source)
rules = data.get("check", {}) if isinstance(data, dict) else None
raise SystemExit(0 if isinstance(rules, dict) and any(value in {"only", "exclude"} for value in rules.values()) else 1)
PY
    then
      echo -e "${OR}Target selection is active. Not all systems may be checked.${CL}\n"
    fi
  elif [[ $ONLY != "" ]]; then
    echo -e "${OR}Only is set. Not all machines are checked.${CL}\n"
  elif [[ $ONLY == "" && $EXCLUDED != "" ]]; then
    echo -e "${OR}Exclude is set. Not all machines are checked.${CL}\n"
  elif [[ $WITH_HOST != true || $WITH_LXC != true || $WITH_VM != true || $RUNNING != true || $STOPPED != true ]]; then
    echo -e "${OR}The variable is set in config file. Some machines will not be checked!${CL}\n"
  fi
}

TIME_CALCULTION () {
  # Sets AGE_TEXT for the "Last Update Check" line. The list below is rendered
  # from status.json, so the age comes from the same file: the oldest package
  # check among the targets that have package data. When the checks behind the
  # list are far apart, the oldest system is named and the most recent age is
  # added, so one old check is not read as the age of all of them. check-output
  # is only the fallback when status.json has no usable timestamp.
  AGE_TEXT=$(python3 - "$LOCAL_FILES/status.json" <<'PY' 2>/dev/null
import json
import re
import sys
import time
from datetime import datetime

def age(seconds):
    seconds = max(int(seconds), 0)
    if seconds >= 86400:
        return f"{seconds // 86400} day(s)"
    if seconds >= 3600:
        return f"{seconds // 3600} hour(s)"
    return f"{seconds // 60} minute(s)"

def label(target):
    identifier = re.sub(r"^(guest:|host:|external:)", "", str(target.get("id") or "unknown"))
    name = str(target.get("name") or "").strip()
    if str(target.get("type") or "").lower() == "host":
        return str(target.get("node") or name or identifier)
    return f"{identifier} {name}" if name and name != identifier else identifier

try:
    with open(sys.argv[1], encoding="utf-8") as source:
        targets = json.load(source).get("targets") or []
except (OSError, ValueError, AttributeError):
    raise SystemExit(1)
now = time.time()
checks = []
for target in targets:
    if not isinstance(target, dict) or target.get("check_status") not in ("ok", "updates_available"):
        continue
    try:
        stamp = datetime.fromisoformat(target["package_checked_at"].replace("Z", "+00:00")).timestamp()
    except (KeyError, AttributeError, TypeError, ValueError):
        continue
    checks.append((min(stamp, now), target))
if not checks:
    raise SystemExit(1)
checks.sort(key=lambda item: item[0])
oldest_age = now - checks[0][0]
newest_age = now - checks[-1][0]
text = f"{age(oldest_age)} ago"
if oldest_age >= 2 * newest_age + 600:
    same = sum(1 for stamp, _ in checks if age(now - stamp) == age(oldest_age))
    extra = f" +{same - 1}" if same > 1 else ""
    text += f" ({label(checks[0][1])}{extra}), most recent {age(newest_age)} ago"
print(text)
PY
) || AGE_TEXT=""
  if [[ -z "$AGE_TEXT" ]]; then
    [[ -f "$LOCAL_FILES/check-output" ]] || return 1
    MOD=$(date -r "$LOCAL_FILES/check-output" +%s)
    NOW=$(date +%s)
    [[ $MOD -le $NOW ]] || MOD=$NOW
    if [[ $(( (NOW - MOD) / 86400 )) -gt 0 ]]; then
      AGE_TEXT="$(( (NOW - MOD) / 86400 )) day(s) ago"
    elif [[ $(( (NOW - MOD) / 3600 )) -gt 0 ]]; then
      AGE_TEXT="$(( (NOW - MOD) / 3600 )) hour(s) ago"
    else
      AGE_TEXT="$(( (NOW - MOD) / 60 )) minute(s) ago"
    fi
  fi
}

# Welcome. Disk discovery is deliberately disabled: screenfetch/neofetch
# otherwise call df across every mounted filesystem, and a dead NFS/CIFS
# server can leave that syscall in uninterruptible kernel sleep. A login/MOTD
# path must not probe remote storage or rely on a network reachability guess.
if [[ -f /usr/bin/screenfetch ]]; then
  echo && timeout 10 screenfetch -d '-disk' -o 'shell_type="bash"' && echo
elif [[ -f /usr/bin/neofetch ]]; then
  echo
  timeout 10 neofetch --disable disk
else
  echo
fi
VERSION_CHECK
READ_WRITE_CONFIG
if TIME_CALCULTION; then
  echo -e "     Last Update Check: $AGE_TEXT\n"
  echo
fi
if [[ -f "$LOCAL_FILES/status.json" ]]; then
  WELCOME_UPDATES="$(UU_WELCOME_COLOR=always STATUS_MODEL_RENDER_WELCOME "$LOCAL_FILES/status.json")"
  if [[ -n "${WELCOME_UPDATES//[[:space:]]/}" ]]; then
    echo -e "${OR}Available Updates:${CL}"
    echo -e "S = Security / N = Normal"
    echo
    printf '%s\n' "$WELCOME_UPDATES"
  else
    echo -e "${OR}Available Updates:${CL} none"
  fi
  echo
fi

exit 0
