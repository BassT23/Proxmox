#!/bin/bash

# Merge a distribution config into an existing user config without executing
# either file. Existing assignments always win; only missing assignments from
# the distribution file are appended.

CONFIG_MERGE_LOCK_SUFFIX=".lock"

CONFIG_MERGE_ASSIGNMENT_KEYS () {
  awk '
    match($0, /^[[:space:]]*[A-Za-z_][A-Za-z0-9_]*[[:space:]]*=/) {
      line = substr($0, RSTART, RLENGTH)
      sub(/^[[:space:]]*/, "", line)
      sub(/[[:space:]]*=.*$/, "", line)
      if (!seen[line]++) print line
    }
  ' "$1"
}

CONFIG_MERGE_VALIDATE () {
  awk '
    BEGIN {
      dq = sprintf("%c", 34)
      sq = sprintf("%c", 39)
      double_value = "^" dq "([^" dq "\\\\]|\\\\.)*" dq "[[:space:]]*(#.*)?$"
      single_value = "^" sq "([^" sq "\\\\]|\\\\.)*" sq "[[:space:]]*(#.*)?$"
      bare_value = "^[^[:space:]#" dq sq "]+[[:space:]]*(#.*)?$"
    }
    match($0, /^[[:space:]]*[A-Za-z_][A-Za-z0-9_]*[[:space:]]*=/) {
      line = substr($0, RSTART)
      sub(/^[[:space:]]*[A-Za-z_][A-Za-z0-9_]*[[:space:]]*=[[:space:]]*/, "", line)
      if (line !~ double_value && line !~ single_value && line !~ bare_value) {
        print "invalid assignment: " $0 > "/dev/stderr"
        invalid = 1
      }
    }
    END { exit invalid }
  ' "$1"
}

CONFIG_MERGE_DUPLICATES () {
  awk '
    match($0, /^[[:space:]]*[A-Za-z_][A-Za-z0-9_]*[[:space:]]*=/) {
      line = substr($0, RSTART, RLENGTH)
      sub(/^[[:space:]]*/, "", line)
      sub(/[[:space:]]*=.*$/, "", line)
      if (++seen[line] > 1) duplicate = 1
    }
    END { exit duplicate }
  ' "$1"
}

CONFIG_MERGE_DEFAULT_BLOCK () {
  awk -v key="$1" '
    {
      if ($0 ~ "^[[:space:]]*" key "[[:space:]]*=") {
        for (i = 1; i <= comments; i++) print comment[i]
        print
        exit
      }
      if ($0 ~ /^[[:space:]]*#/ || $0 ~ /^[[:space:]]*$/) {
        comment[++comments] = $0
      } else {
        delete comment
        comments = 0
      }
    }
  ' "$2"
}

CONFIG_MERGE_SET_BRANCH () {
  local file="$1" branch="$2" temp

  [[ -n "$branch" ]] || return 0
  temp=$(mktemp "${file}.branch.XXXXXX") || return 1
  awk -v branch="$branch" '
    BEGIN { replaced = 0 }
    /^[[:space:]]*USED_BRANCH[[:space:]]*=/ {
      print "USED_BRANCH=\"" branch "\"    # could be \"master/beta/develop\""
      replaced = 1
      next
    }
    { print }
    END {
      if (!replaced) print "\nUSED_BRANCH=\"" branch "\"    # could be \"master/beta/develop\""
    }
  ' "$file" > "$temp" || { rm -f "$temp"; return 1; }
  mv -f "$temp" "$file"
}

CONFIG_MERGE_SET_SCHEMA_VERSION () {
  local file="$1" defaults="$2" default_line temp

  default_line=$(awk '/^[[:space:]]*VERSION[[:space:]]*=/{print; exit}' "$defaults")
  [[ -n "$default_line" ]] || return 0
  temp=$(mktemp "${file}.version.XXXXXX") || return 1
  awk -v default_line="$default_line" '
    BEGIN { replaced = 0 }
    /^[[:space:]]*VERSION[[:space:]]*=/ {
      print default_line
      replaced = 1
      next
    }
    { print }
    END {
      if (!replaced) print "\n" default_line
    }
  ' "$file" > "$temp" || { rm -f "$temp"; return 1; }
  mv -f "$temp" "$file"
}

CONFIG_MERGE_REMOVE_BACKUP_LXC_MP () {
  local file="$1" mode temp
  grep -Eq '^[[:space:]]*BACKUP_LXC_MP[[:space:]]*=' "$file" || return 0
  mode=$(stat -c '%a' "$file" 2>/dev/null || printf '640')
  temp=$(mktemp "${file}.backup-migration.XXXXXX") || return 1
  if ! awk '! /^[[:space:]]*BACKUP_LXC_MP[[:space:]]*=/' "$file" > "$temp" ||
    ! chmod "$mode" "$temp" || ! mv -f -- "$temp" "$file"; then
    rm -f -- "$temp"
    return 1
  fi
  return 0
}

MERGE_UPDATE_CONFIG () {
  local user_config="$1" default_config="$2" requested_branch="${3:-}"
  local lock_file temp backup key user_keys mode
  local lock_fd

  [[ -f "$default_config" ]] || {
    echo "Config merge source is missing: $default_config" >&2
    return 1
  }

  if [[ -e "$user_config" && ! -f "$user_config" ]]; then
    echo "Config merge target is not a regular file: $user_config" >&2
    return 1
  fi

  mkdir -p "$(dirname "$user_config")" || return 1
  lock_file="${user_config}${CONFIG_MERGE_LOCK_SUFFIX}"
  exec {lock_fd}>"$lock_file" || return 1
  if command -v flock >/dev/null 2>&1; then
    flock -x "$lock_fd" || { exec {lock_fd}>&-; return 1; }
  fi

  if [[ -f "$user_config" ]]; then
    CONFIG_MERGE_VALIDATE "$user_config" || {
      echo "Existing update.conf contains an invalid assignment; leaving it unchanged." >&2
      exec {lock_fd}>&-
      return 1
    }
    CONFIG_MERGE_DUPLICATES "$user_config" || {
      echo "Existing update.conf contains duplicate assignments; leaving it unchanged." >&2
      exec {lock_fd}>&-
      return 1
    }
    cp -p "$user_config" "$user_config.merge-source" || {
      exec {lock_fd}>&-
      return 1
    }
  else
    : > "$user_config.merge-source" || { exec {lock_fd}>&-; return 1; }
  fi

  user_keys=$(mktemp) || { rm -f "$user_config.merge-source"; exec {lock_fd}>&-; return 1; }
  if [[ -f "$user_config" ]]; then
    CONFIG_MERGE_ASSIGNMENT_KEYS "$user_config" > "$user_keys" || {
      rm -f "$user_keys" "$user_config.merge-source"
      exec {lock_fd}>&-
      return 1
    }
  fi

  if [[ -f "$user_config" ]]; then
    mode=$(stat -c '%a' "$user_config" 2>/dev/null || printf '640')
    temp=$(mktemp "${user_config}.tmp.XXXXXX") || {
      rm -f "$user_keys" "$user_config.merge-source"
      exec {lock_fd}>&-
      return 1
    }
    cp "$user_config" "$temp" || {
      rm -f "$temp" "$user_keys" "$user_config.merge-source"
      exec {lock_fd}>&-
      return 1
    }
  else
    mode=640
    temp=$(mktemp "${user_config}.tmp.XXXXXX") || {
      rm -f "$user_keys" "$user_config.merge-source"
      exec {lock_fd}>&-
      return 1
    }
  fi

  while IFS= read -r key; do
    [[ -n "$key" ]] || continue
    if ! grep -Fqx "$key" "$user_keys"; then
      if [[ ! -s "$temp" ]] || [[ "$(tail -c 1 "$temp" 2>/dev/null)" != $'\n' ]]; then
        printf '\n' >> "$temp"
      fi
      CONFIG_MERGE_DEFAULT_BLOCK "$key" "$default_config" >> "$temp" || {
        rm -f "$temp" "$user_keys" "$user_config.merge-source"
        exec {lock_fd}>&-
        return 1
      }
      printf '\n' >> "$temp"
    fi
  done < <(CONFIG_MERGE_ASSIGNMENT_KEYS "$default_config")

  if [[ -n "$requested_branch" ]]; then
    if ! grep -Fqx 'USED_BRANCH' "$user_keys" ||
       ! awk -v branch="$requested_branch" '
         /^[[:space:]]*USED_BRANCH[[:space:]]*=/ {
           line = $0
           sub(/^[^=]*=[[:space:]]*/, "", line)
           if (line ~ ("^" sprintf("%c", 34) branch sprintf("%c", 34))) found = 1
         }
         END { exit !found }
       ' "$user_config" 2>/dev/null; then
      CONFIG_MERGE_SET_BRANCH "$temp" "$requested_branch" || {
        rm -f "$temp" "$user_keys" "$user_config.merge-source"
        exec {lock_fd}>&-
        return 1
      }
    fi
  fi

  # BACKUP_LXC_MP used to trigger an implicit mount-point backup. It is now
  # ignored by the runtime and removed from the staged, atomic config update;
  # only BACKUP=true authorizes vzdump. The pre-merge backup below preserves
  # the previous file for administrators who need to inspect legacy values.
  CONFIG_MERGE_REMOVE_BACKUP_LXC_MP "$temp" || {
    rm -f "$temp" "$user_keys" "$user_config.merge-source"
    exec {lock_fd}>&-
    return 1
  }

  # VERSION is the configuration schema version, not a user preference.
  # Advance it to the validated target defaults after all missing assignments
  # have been merged, while preserving every other existing user value.
  CONFIG_MERGE_SET_SCHEMA_VERSION "$temp" "$default_config" || {
    rm -f "$temp" "$user_keys" "$user_config.merge-source"
    exec {lock_fd}>&-
    return 1
  }

  CONFIG_MERGE_VALIDATE "$temp" || {
    echo "Merged update.conf failed validation; leaving existing config unchanged." >&2
    rm -f "$temp" "$user_keys" "$user_config.merge-source"
    exec {lock_fd}>&-
    return 1
  }
  CONFIG_MERGE_DUPLICATES "$temp" || {
    echo "Merged update.conf contains duplicate assignments; leaving existing config unchanged." >&2
    rm -f "$temp" "$user_keys" "$user_config.merge-source"
    exec {lock_fd}>&-
    return 1
  }

  if [[ ! -f "$user_config" ]] || ! cmp -s "$temp" "$user_config"; then
    if [[ -f "$user_config" ]]; then
      backup="${user_config}.bak.$(date +%Y%m%d-%H%M%S)"
      cp -p "$user_config" "$backup" || {
        rm -f "$temp" "$user_keys" "$user_config.merge-source"
        exec {lock_fd}>&-
        return 1
      }
    fi
    chmod "$mode" "$temp" || {
      rm -f "$temp" "$user_keys" "$user_config.merge-source"
      exec {lock_fd}>&-
      return 1
    }
    mv -f "$temp" "$user_config" || {
      rm -f "$temp" "$user_keys" "$user_config.merge-source"
      exec {lock_fd}>&-
      return 1
    }
  else
    rm -f "$temp"
  fi

  rm -f "$user_keys" "$user_config.merge-source"
  exec {lock_fd}>&-
  return 0
}

# The historical distribution shipped REBOOT_IF_NEEDED=true although the
# runtime did not honor it.  Once the runtime gains an implementation, an
# upgrade must not turn that latent value into an unexpected reboot opt-in.
# Keep this migration separate from ordinary config merging so later upgrades
# never overwrite an administrator's deliberate true value.
MIGRATE_REBOOT_IF_NEEDED () (
  local user_config="$1" marker backup temp mode old_value stamp marker_temp
  [[ -f "$user_config" ]] || return 0
  [[ -L "$user_config" ]] && {
    echo "Cannot migrate REBOOT_IF_NEEDED through a symlink: $user_config" >&2
    return 1
  }
  marker="${user_config}.reboot-if-needed-migrated-v1"
  [[ -L "$marker" ]] && {
    echo "Cannot migrate REBOOT_IF_NEEDED through a marker symlink: $marker" >&2
    return 1
  }
  [[ -e "$marker" ]] && return 0
  local lock_file="${user_config}.reboot-if-needed.lock" lock_fd
  exec {lock_fd}>"$lock_file" || return 1
  if command -v flock >/dev/null 2>&1; then
    flock -x "$lock_fd" || return 1
  fi
  [[ -e "$marker" ]] && return 0
  old_value=$(awk -F'"' '/^[[:space:]]*REBOOT_IF_NEEDED=/ {print $2; exit}' "$user_config")
  mode=$(stat -c '%a' "$user_config" 2>/dev/null || printf '640')
  stamp=$(date -u '+%Y-%m-%dT%H:%M:%SZ') || return 1
  backup="${user_config}.reboot-if-needed.pre-v1"
  if [[ "$old_value" == true ]]; then
    [[ -e "$backup" ]] || cp -p "$user_config" "$backup" || return 1
    temp=$(mktemp "${user_config}.reboot-migration.XXXXXX") || return 1
    if ! awk '
      /^[[:space:]]*REBOOT_IF_NEEDED[[:space:]]*=/ {
        print "REBOOT_IF_NEEDED=\"false\"    # migrated from the legacy inactive default"
        replaced=1
        next
      }
      { print }
      END { if (!replaced) print "REBOOT_IF_NEEDED=\"false\"" }
    ' "$user_config" > "$temp"; then
      rm -f "$temp"
      return 1
    fi
    CONFIG_MERGE_VALIDATE "$temp" || { rm -f "$temp"; return 1; }
    CONFIG_MERGE_DUPLICATES "$temp" || { rm -f "$temp"; return 1; }
    chmod "$mode" "$temp" || { rm -f "$temp"; return 1; }
    mv -f "$temp" "$user_config" || { rm -f "$temp"; return 1; }
  fi
  marker_temp=$(mktemp "${marker}.XXXXXX") || return 1
  {
    printf 'migration=REBOOT_IF_NEEDED-v1\n'
    printf 'migrated_at=%s\n' "$stamp"
    printf 'previous_value=%s\n' "${old_value:-unset}"
    printf 'new_value=false\n'
  } > "$marker_temp" || { rm -f "$marker_temp"; return 1; }
  chmod 600 "$marker_temp" || { rm -f "$marker_temp"; return 1; }
  mv -f "$marker_temp" "$marker" || { rm -f "$marker_temp"; return 1; }
  return 0
)

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  if [[ "${1:-}" == migrate-reboot-if-needed && $# -eq 2 ]]; then
    MIGRATE_REBOOT_IF_NEEDED "$2"
    exit $?
  fi
  if [[ $# -lt 2 || $# -gt 3 ]]; then
    printf 'Usage: %s USER_CONFIG DEFAULT_CONFIG [BRANCH]\n' "$0" >&2
    exit 2
  fi
  MERGE_UPDATE_CONFIG "$@"
fi
