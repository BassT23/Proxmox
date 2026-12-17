#!/bin/sh

# Privileged helper for non-root External Linux updates.
# This file is installed root-owned on the External target by the explicit
# bootstrap flow. It accepts only fixed actions and never evaluates input.

set -eu

HELPER_VERSION=1
CONFIG_PATH=/etc/ultimate-updater/external.conf
APT_COUNT_SCRIPT=${UU_APT_COUNT_SCRIPT:-/usr/local/lib/ultimate-updater/apt-count.py}
APT_COUNT_SHELL_SCRIPT=${UU_APT_COUNT_SHELL_SCRIPT:-/usr/local/lib/ultimate-updater/apt-count.sh}
APT_DPKG_LOCK_TIMEOUT=60
APT_INDEX_REFRESH_TIMEOUT=120

apt_run() {
  UU_APT_RUN_PHASE=$1
  shift
  if [ "${1:-}" = update ]; then
    if timeout "$APT_INDEX_REFRESH_TIMEOUT" /usr/bin/apt-get \
      -o "DPkg::Lock::Timeout=$APT_DPKG_LOCK_TIMEOUT" "$@"; then
      return 0
    else
      UU_APT_RUN_RC=$?
    fi
  elif /usr/bin/apt-get -o "DPkg::Lock::Timeout=$APT_DPKG_LOCK_TIMEOUT" "$@"; then
    return 0
  else
    UU_APT_RUN_RC=$?
  fi
  printf 'UU_APT_FAILURE phase=%s exit_code=%s\n' "$UU_APT_RUN_PHASE" "$UU_APT_RUN_RC" >&2
  return "$UU_APT_RUN_RC"
}

usage() {
  printf 'Usage: %s version | status | apt-refresh | config-read | config-write | update\n' "$0" >&2
}

validate_config() {
  [ -f "$1" ] && [ -r "$1" ] || return 44
  awk -F= '
    /^[[:space:]]*($|#)/ { next }
    {
      key=$1
      if (key !~ /^[A-Za-z_][A-Za-z0-9_]*$/ || seen[key]++) exit 1
      value=substr($0,index($0,"=")+1)
      if (length(value) > 513 || value ~ /[\r\n]/) exit 1
      if (key == "schema_version") { gsub(/^[[:space:]]+|[[:space:]]+$/, "", value); if (value != "1" && value != "\"1\"") exit 1 }
      else if (key != "ONLY_UPDATE_CHECK" && key != "EXCLUDE_UPDATE_CHECK" && key != "ONLY" && key != "EXCLUDE") exit 1
    }
    END { exit(seen["schema_version"] ? 0 : 1) }
  ' "$1"
}

config_read() {
  validate_config "$CONFIG_PATH" || { printf 'external-helper: local config missing or invalid\n' >&2; return 44; }
  cat "$CONFIG_PATH"
}

config_write() {
  directory="" temporary="" backup="" stamp="" old=""
  [ "$(id -u)" -eq 0 ] || { printf 'external-helper: config write requires root\n' >&2; return 70; }
  directory=${CONFIG_PATH%/*}
  install -d -o root -g root -m 0755 "$directory"
  temporary=$(mktemp "$CONFIG_PATH.tmp.XXXXXX") || return 1
  trap 'rm -f "$temporary"' INT TERM EXIT
  cat > "$temporary" || return 1
  validate_config "$temporary" || { printf 'external-helper: rejected local config\n' >&2; return 44; }
  if [ -f "$CONFIG_PATH" ]; then
    stamp=$(date -u '+%Y%m%d-%H%M%S')
    backup="$CONFIG_PATH.bak.$stamp"
    [ ! -e "$backup" ] || backup="$CONFIG_PATH.bak.$stamp.$$"
    cp -p "$CONFIG_PATH" "$backup" || return 1
  fi
  chown root:root "$temporary"
  chmod 0644 "$temporary"
  mv -f "$temporary" "$CONFIG_PATH"
  trap - INT TERM EXIT
  find "$directory" -maxdepth 1 -type f -name 'external.conf.bak.*' -printf '%T@ %p\n' |
    sort -nr | awk 'NR > 5 { sub(/^[^ ]+ /, ""); print }' |
    while IFS= read -r old; do
      [ -z "$old" ] || rm -f -- "$old"
    done
  printf 'External config updated\n'
}

detect_os() {
  [ -r /etc/os-release ] || {
    printf 'external-helper: /etc/os-release is unavailable\n' >&2
    return 20
  }
  # shellcheck disable=SC1091
  . /etc/os-release
  UU_OS_ID=$(printf '%s %s' "${ID:-}" "${ID_LIKE:-}" | tr '[:upper:]' '[:lower:]')
}

apt_status() {
  refresh_output=
  if refresh_output=$(DEBIAN_FRONTEND=noninteractive apt_run apt-index-refresh update -y 2>&1); then
    :
  else
    UU_APT_STATUS_RC=$?
    [ -z "$refresh_output" ] || printf '%s\n' "$refresh_output" >&2
    return "$UU_APT_STATUS_RC"
  fi
  if [ -r "$APT_COUNT_SHELL_SCRIPT" ]; then
    APT_COUNT_PYTHON_SCRIPT="$APT_COUNT_SCRIPT" sh "$APT_COUNT_SHELL_SCRIPT"
  elif [ -r "$APT_COUNT_SCRIPT" ]; then
    /usr/bin/python3 "$APT_COUNT_SCRIPT"
  else
    printf 'APT_COUNTS|unknown|unknown|unknown|false\n'
    return 2
  fi
}

apt_refresh() {
  [ "$(id -u)" -eq 0 ] || {
    printf 'external-helper: apt refresh requires root\n' >&2
    return 70
  }
  refresh_output=
  if refresh_output=$(DEBIAN_FRONTEND=noninteractive apt_run apt-index-refresh update -y 2>&1); then
    return 0
  else
    UU_APT_STATUS_RC=$?
    [ -z "$refresh_output" ] || printf '%s\n' "$refresh_output" >&2
    return "$UU_APT_STATUS_RC"
  fi
}

dnf_status() {
  set +e
  /usr/bin/dnf -q check-update
  status=$?
  set -e
  [ "$status" -eq 0 ] || [ "$status" -eq 100 ] || return "$status"
}

update_apt() {
  if [ "${UU_EFFECTIVE_HEADLESS:-false}" = true ]; then
    DEBIAN_FRONTEND=noninteractive apt_run apt-index-refresh update
    DEBIAN_FRONTEND=noninteractive apt_run apt-upgrade \
      -o Dpkg::Options::=--force-confdef \
      -o Dpkg::Options::=--force-confold \
      dist-upgrade -y
    DEBIAN_FRONTEND=noninteractive apt_run autoremove --purge autoremove -y
    DEBIAN_FRONTEND=noninteractive apt_run autoclean autoclean -y
  else
    apt_run apt-index-refresh update
    apt_run apt-upgrade \
      -o Dpkg::Options::=--force-confdef \
      -o Dpkg::Options::=--force-confold \
      dist-upgrade -y
    apt_run autoremove --purge autoremove -y
    apt_run autoclean autoclean -y
  fi
}

update_dnf() {
  /usr/bin/dnf -y upgrade
}

action="${1:-}"
case "$action" in
  version)
    [ "$#" -eq 1 ] || { usage; exit 64; }
    printf 'ultimate-updater-external %s\n' "$HELPER_VERSION"
    exit 0
    ;;
  status)
    [ "$#" -eq 1 ] || { usage; exit 64; }
    detect_os
    case "$UU_OS_ID" in
      *debian*|*ubuntu*|*raspbian*) apt_status ;;
      *rocky*|*rhel*|*almalinux*|*fedora*) dnf_status ;;
      *) printf 'external-helper: unsupported operating system\n' >&2; exit 21 ;;
    esac
    exit 0
    ;;
  apt-refresh)
    [ "$#" -eq 1 ] || { usage; exit 64; }
    detect_os
    case "$UU_OS_ID" in
      *debian*|*ubuntu*|*raspbian*) apt_refresh ;;
      *) printf 'external-helper: APT refresh requested for a non-APT operating system\n' >&2; exit 21 ;;
    esac
    exit $?
    ;;
  config-read)
    config_read
    exit $?
    ;;
  config-write)
    config_write
    exit $?
    ;;
  update)
    [ "$#" -eq 1 ] || { usage; exit 64; }
    [ "$(id -u)" -eq 0 ] || { printf 'external-helper: update requires root\n' >&2; exit 70; }
    detect_os
    case "$UU_OS_ID" in
      *debian*|*ubuntu*|*raspbian*) update_apt ;;
      *rocky*|*rhel*|*almalinux*|*fedora*) update_dnf ;;
      *) printf 'external-helper: unsupported operating system\n' >&2; exit 21 ;;
    esac
    ;;
  *)
    usage
    exit 64
    ;;
esac
