#!/bin/bash

#################
# Update-Extras #
#################

# shellcheck disable=SC2034,SC2086

VERSION="3.1"

# Variables
LOCAL_FILES="${LOCAL_FILES:-/etc/ultimate-updater}"
CONFIG_FILE="${UU_UPDATE_CONFIG_FILE:-$LOCAL_FILES/update.conf}"
PIHOLE=$(awk -F'"' '/^PIHOLE=/ {print $2}' "$CONFIG_FILE" 2>/dev/null)
IOBROKER=$(awk -F'"' '/^IOBROKER=/ {print $2}' "$CONFIG_FILE" 2>/dev/null)
PTERODACTYL=$(awk -F'"' '/^PTERODACTYL=/ {print $2}' "$CONFIG_FILE" 2>/dev/null)
OCTOPRINT=$(awk -F'"' '/^OCTOPRINT=/ {print $2}' "$CONFIG_FILE" 2>/dev/null)
DOCKER_COMPOSE=$(awk -F'"' '/^DOCKER_COMPOSE=/ {print $2}' "$CONFIG_FILE" 2>/dev/null)
DOCKER_CLEANUP=$(awk -F'"' '/^DOCKER_CLEANUP=/ {print $2}' "$CONFIG_FILE" 2>/dev/null)
DOCKER_CLEANUP_VOLUMES=$(awk -F'"' '/^DOCKER_CLEANUP_VOLUMES=/ {print $2}' "$CONFIG_FILE" 2>/dev/null)
COMPOSE_PATH=$(awk -F'"' '/^COMPOSE_PATH=/ {print $2}' "$CONFIG_FILE" 2>/dev/null)
INCLUDE_HELPER_SCRIPTS=$(awk -F'"' '/^INCLUDE_HELPER_SCRIPTS=/ {print $2}' "$CONFIG_FILE" 2>/dev/null)
IN_HEADLESS_MODE=$(awk -F'"' '/^IN_HEADLESS_MODE=/ {print $2}' "$CONFIG_FILE" 2>/dev/null)
EXIT_ON_ERROR=$(awk -F'"' '/^EXIT_ON_ERROR=/ {print $2}' "$CONFIG_FILE" 2>/dev/null)
DEBUG=$(awk -F'"' '/^DEBUG=/ {print $2}' "$CONFIG_FILE" 2>/dev/null)
COMPOSE_PATH="${COMPOSE_PATH:-/home}"
DOCKER_CLEANUP="${DOCKER_CLEANUP:-true}"
DOCKER_CLEANUP_VOLUMES="${DOCKER_CLEANUP_VOLUMES:-false}"
EXIT_ON_ERROR="${EXIT_ON_ERROR:-false}"
DEBUG="${DEBUG:-false}"
COMMUNITY_UPDATE_COMMAND="${UU_COMMUNITY_UPDATE_COMMAND:-update}"

if [[ "${UU_API_ACTION:-}" == update ]]; then
  echo "API_UNSAFE_SCRIPT_PATH: extra/community/helper updates are not enabled for API actions" >&2
  exit 42
fi

if [[ "$IN_HEADLESS_MODE" == true ]]; then
  export DEBIAN_FRONTEND=noninteractive
fi

# PiHole
if [[ -f "/usr/local/bin/pihole" && $PIHOLE == true ]]; then
  echo -e "\n*** Updating PiHole ***\n"
  /usr/local/bin/pihole -up
fi

# ioBroker
if [[ -d "/opt/iobroker" && $IOBROKER == true ]]; then
  echo -e "\n*** Updating ioBroker ***\n"
  echo "*** Stop ioBroker ***" &&  sudo -u iobroker bash -c "iob stop" && echo
  echo "*** Update/Upgrade ioBroker ***" && sudo -u iobroker bash -c "iob update" && sudo -u iobroker bash -c "iob upgrade -y" && sudo -u iobroker bash -c "iob upgrade self -y" && echo
  echo "*** Start ioBroker ***" && sudo -u iobroker bash -c "iob start" && echo
  if [[ -d "/opt/iobroker/iobroker-data/radar2.admin" ]]; then
    setcap cap_net_admin,cap_net_raw,cap_net_bind_service=+eip "$(eval readlink -f '$(which arp-scan)')"
    setcap cap_net_admin,cap_net_raw,cap_net_bind_service=+eip "$(eval readlink -f '$(which node)')"
    setcap cap_net_admin,cap_net_raw,cap_net_bind_service=+eip "$(eval readlink -f '$(which arp)')"
    setcap cap_net_admin,cap_net_raw,cap_net_bind_service=+eip "$(eval readlink -f '$(which hcitool)')"
    setcap cap_net_admin,cap_net_raw,cap_net_bind_service=+eip "$(eval readlink -f '$(which hciconfig)')"
    setcap cap_net_admin,cap_net_raw,cap_net_bind_service=+eip "$(eval readlink -f '$(which l2ping)')"
  fi
fi

# Pterodactyl
if [[ -d "/var/www/pterodactyl" && $PTERODACTYL == true ]]; then
  echo -e "\n*** Updating Pterodactyl ***\n"
  cd /var/www/pterodactyl || exit
  php artisan down
  curl -L https://github.com/pterodactyl/panel/releases/latest/download/panel.tar.gz | tar -xzv
  chmod -R 755 storage/* bootstrap/cache
  composer install --no-dev --optimize-autoloader
  php artisan view:clear
  php artisan config:clear
  php artisan migrate --seed --force
  os=$(hostnamectl | grep System)
  if [[ $os =~ CentOS ]]; then
    # If using NGINX on CentOS:
    if id -u "nginx" >/dev/null 2>&1; then
      chown -R nginx:nginx /var/www/pterodactyl/*
    # If using Apache on CentOS
    elif id -u "apache" >/dev/null 2>&1; then
      chown -R apache:apache /var/www/pterodactyl/*
    fi
  else
    # If using NGINX or Apache (not on CentOS):
    chown -R www-data:www-data /var/www/pterodactyl/*
  fi
  php artisan queue:restart
  php artisan up
  #Upgrading Wings
  systemctl stop wings
  curl -L -o /usr/local/bin/wings "https://github.com/pterodactyl/wings/releases/latest/download/wings_linux_$([[ "$(uname -m)" == "x86_64" ]] && echo "amd64" || echo "arm64")"
  chmod u+x /usr/local/bin/wings
  systemctl restart wings
fi

# Octoprint
if [[ -d "/root/OctoPrint" && $OCTOPRINT == true ]]; then
  echo -e "\n*** Updating Octoprint ***\n"
  # find octoprint
  OPRINT=$(find /home -name "oprint")
  "$OPRINT"/bin/pip install -U --ignore-installed octoprint
  sudo service octoprint restart
fi

DOCKER_COMPOSE_DEBUG() {
  [[ "$DEBUG" == true ]] && printf 'Docker Compose debug: %s\n' "$*" >&2
  return 0
}

DOCKER_COMPOSE_DETECT() {
  local docker_candidate version_output candidate candidate_rc
  local -a v1_candidates=()
  local -A v1_seen=()
  DOCKER_COMPOSE_V1_BIN=""
  DOCKER_COMPOSE_V2_BIN=""
  DOCKER_COMPOSE_V1_RC=127
  DOCKER_COMPOSE_V2_RC=127

  docker_candidate=$(command -v docker 2>/dev/null || true)
  if [[ -n "$docker_candidate" && -x "$docker_candidate" ]]; then
    if version_output=$("$docker_candidate" compose version 2>&1); then
      if grep -Eiq 'docker compose version[[:space:]]+v?[0-9]+\.' <<< "$version_output"; then
        DOCKER_COMPOSE_V2_BIN="$docker_candidate"
      else
        DOCKER_COMPOSE_V2_RC=1
        DOCKER_COMPOSE_DEBUG "docker compose version returned unrecognized output: ${version_output:-<empty>}"
      fi
    else
      DOCKER_COMPOSE_V2_RC=$?
      DOCKER_COMPOSE_DEBUG "docker compose version failed (exit code $DOCKER_COMPOSE_V2_RC): ${version_output:-<no output>}"
    fi
  fi

  candidate=$(command -v docker-compose 2>/dev/null || true)
  if [[ -n "$candidate" ]]; then
    v1_candidates+=("$candidate")
  elif [[ -e /usr/local/bin/docker-compose ]]; then
    v1_candidates+=(/usr/local/bin/docker-compose)
  fi
  for candidate in "${v1_candidates[@]}"; do
    [[ -n "$candidate" && -z "${v1_seen[$candidate]+x}" ]] || continue
    v1_seen[$candidate]=1
    if [[ ! -x "$candidate" ]]; then
      [[ -e "$candidate" ]] && DOCKER_COMPOSE_V1_RC=126
      DOCKER_COMPOSE_DEBUG "ignoring non-executable Compose v1 candidate: $candidate"
      continue
    fi
    if version_output=$("$candidate" version 2>&1); then
      if grep -Eiq 'docker-compose version[[:space:]]+1\.' <<< "$version_output"; then
        DOCKER_COMPOSE_V1_BIN="$candidate"
        break
      fi
      DOCKER_COMPOSE_V1_RC=1
      DOCKER_COMPOSE_DEBUG "Compose v1 candidate returned an unsupported version response: $candidate: ${version_output:-<empty>}"
    else
      candidate_rc=$?
      DOCKER_COMPOSE_V1_RC=$candidate_rc
      DOCKER_COMPOSE_DEBUG "Compose v1 version check failed (exit code $candidate_rc): $candidate: ${version_output:-<no output>}"
    fi
  done

  [[ -n "$DOCKER_COMPOSE_V2_BIN" || -n "$DOCKER_COMPOSE_V1_BIN" ]]
}

DOCKER_COMPOSE_DISCOVER_PROJECTS() {
  local search_root="$COMPOSE_PATH" listing_dir find_rc compose_file project_dir
  local -A seen_projects=()
  DOCKER_COMPOSE_PROJECTS=()
  if [[ ! -d "$search_root" ]]; then
    printf '⚠ Docker Compose project path is not a directory: %s\n' "$search_root" >&2
    return 2
  fi
  listing_dir=$(mktemp -d "${TMPDIR:-/tmp}/uu-compose-list.XXXXXX") || {
    printf '⚠ Could not allocate temporary space to discover Docker Compose projects.\n' >&2
    return 1
  }
  if find "$search_root" -type f \( -name docker-compose.yml -o -name docker-compose.yaml \
      -o -name compose.yml -o -name compose.yaml \) -print0 \
      > "$listing_dir/projects" 2> "$listing_dir/find.stderr"; then
    find_rc=0
  else
    find_rc=$?
  fi
  if [[ "$find_rc" -ne 0 ]]; then
    printf '⚠ Could not completely scan Docker Compose project path %s (find exit code %s). No projects were updated.\n' \
      "$search_root" "$find_rc" >&2
    if [[ "$DEBUG" == true && -s "$listing_dir/find.stderr" ]]; then
      cat "$listing_dir/find.stderr" >&2
    fi
    rm -f -- "$listing_dir/projects" "$listing_dir/find.stderr"
    rmdir -- "$listing_dir" 2>/dev/null || true
    return "$find_rc"
  fi
  while IFS= read -r -d '' compose_file; do
    project_dir=${compose_file%/*}
    [[ -n "$project_dir" ]] || project_dir=/
    if [[ -z "${seen_projects[$project_dir]+x}" ]]; then
      seen_projects[$project_dir]=1
      DOCKER_COMPOSE_PROJECTS+=("$project_dir")
    fi
  done < "$listing_dir/projects"
  rm -f -- "$listing_dir/projects" "$listing_dir/find.stderr"
  rmdir -- "$listing_dir" 2>/dev/null || true
  return 0
}

DOCKER_COMPOSE_RUN_PROJECT() {
  local mode="$1" project_dir="$2" command_rc=0 failed_step=""
  if pushd "$project_dir" >/dev/null; then
    if [[ "$mode" == v2 ]]; then
      failed_step=pull
      if "$DOCKER_COMPOSE_V2_BIN" compose pull; then
        failed_step=up
        "$DOCKER_COMPOSE_V2_BIN" compose up -d || command_rc=$?
      else
        command_rc=$?
      fi
    else
      failed_step=pull
      if "$DOCKER_COMPOSE_V1_BIN" pull; then
        failed_step=build-up
        if "$DOCKER_COMPOSE_V1_BIN" up --force-recreate --build -d; then
          failed_step=restart
          "$DOCKER_COMPOSE_V1_BIN" restart || command_rc=$?
        else
          command_rc=$?
        fi
      else
        command_rc=$?
      fi
    fi
    if ! popd >/dev/null && [[ "$command_rc" -eq 0 ]]; then
      failed_step=return-from-project
      command_rc=1
    fi
  else
    command_rc=$?
    failed_step=change-directory
  fi
  if [[ "$command_rc" -eq 0 ]]; then
    printf '✅ Project updated successfully.\n'
    return 0
  fi
  printf '⚠ Docker Compose update failed for %s during %s (exit code %s)\n' \
    "$project_dir" "$failed_step" "$command_rc" >&2
  return "$command_rc"
}

DOCKER_COMPOSE_CLEAN() {
  local command_rc
  local -a command_args=(system prune -a -f)
  if [[ "$DOCKER_CLEANUP_VOLUMES" == true ]]; then
    command_args=(system prune -a --volumes -f)
  fi
  echo -e "\n*** Cleaning ***"
  if [[ "$DOCKER_CLEANUP" != true ]]; then
    echo 'ℹ Docker cleanup is disabled.'
    return 0
  fi
  if docker "${command_args[@]}"; then
    return 0
  else
    command_rc=$?
    printf '⚠ Docker cleaning failed for `docker %s` (exit code %s).\n' \
      "${command_args[*]}" "$command_rc" >&2
    return "$command_rc"
  fi
}

DOCKER_COMPOSE_EXIT=0
if [[ "$DOCKER_COMPOSE" == true ]]; then
  if DOCKER_COMPOSE_DISCOVER_PROJECTS; then
    if [[ ${#DOCKER_COMPOSE_PROJECTS[@]} -eq 0 ]]; then
      echo "ℹ No Docker Compose projects found under $COMPOSE_PATH."
    elif DOCKER_COMPOSE_DETECT; then
      local_compose_mode=v2
      [[ -n "$DOCKER_COMPOSE_V2_BIN" ]] || local_compose_mode=v1
      if [[ "$local_compose_mode" == v2 ]]; then
        echo -e "\n*** Updating Docker Compose ***\n"
      else
        echo -e "\n*** Updating Docker Compose (legacy v1) ***\n"
      fi
      compose_failed=false
      for project_dir in "${DOCKER_COMPOSE_PROJECTS[@]}"; do
        printf 'Updating %s...\n' "$project_dir"
        if DOCKER_COMPOSE_RUN_PROJECT "$local_compose_mode" "$project_dir"; then
          :
        else
          project_rc=$?
          compose_failed=true
          [[ "$DOCKER_COMPOSE_EXIT" -ne 0 ]] || DOCKER_COMPOSE_EXIT=$project_rc
          [[ "$EXIT_ON_ERROR" == false ]] || break
        fi
      done
      if [[ "$compose_failed" == true ]]; then
        echo '⚠ Docker Compose updates completed with errors; Docker cleaning skipped to preserve rollback resources.' >&2
      elif [[ "$DOCKER_CLEANUP" != true ]]; then
        echo 'All Docker Compose projects have been updated.'
        echo 'ℹ Docker cleanup is disabled.'
      elif DOCKER_COMPOSE_CLEAN; then
        echo 'All Docker Compose projects have been updated.'
      else
        DOCKER_COMPOSE_EXIT=$?
      fi
    else
      DOCKER_COMPOSE_EXIT=127
      [[ "$DOCKER_COMPOSE_V2_RC" -ne 127 ]] && DOCKER_COMPOSE_EXIT=$DOCKER_COMPOSE_V2_RC
      [[ "$DOCKER_COMPOSE_V1_RC" -ne 127 && "$DOCKER_COMPOSE_EXIT" -eq 127 ]] && DOCKER_COMPOSE_EXIT=$DOCKER_COMPOSE_V1_RC
      printf '⚠ Docker Compose is enabled, but no working Compose v2 or v1 installation was found (version checks: v2=%s, v1=%s); no project commands were run.\n' \
        "$DOCKER_COMPOSE_V2_RC" "$DOCKER_COMPOSE_V1_RC" >&2
    fi
  else
    DOCKER_COMPOSE_EXIT=$?
  fi
fi
if [[ "$DOCKER_COMPOSE_EXIT" -ne 0 && "$EXIT_ON_ERROR" == true ]]; then
  exit "$DOCKER_COMPOSE_EXIT"
fi

# Community / Helper Scripts
COMMUNITY_UPDATE_PATH=$(command -v "$COMMUNITY_UPDATE_COMMAND" 2>/dev/null || true)
COMMUNITY_UPDATE_EXIT=0
if [[ -n "$COMMUNITY_UPDATE_PATH" ]] && grep -q "community-scripts" "$COMMUNITY_UPDATE_PATH" 2>/dev/null && [[ $INCLUDE_HELPER_SCRIPTS == true ]]; then
  echo -e "\n*** Updating Community-Scripts ***"
  COMMUNITY_UPDATE_LOG=$(mktemp)
  # Community helpers are automated update tools.  Detach them from the
  # controlling terminal as well as stdin: nested terminal ioctls such as
  # `stty sane` and reads from `/dev/tty` must not stop a background process
  # group with SIGTTOU/SIGTTIN.  stdout/stderr remain attached to tee for live
  # output, and --wait preserves the helper's exact exit status.
  setsid --wait env PHS_SILENT=1 "$COMMUNITY_UPDATE_COMMAND" </dev/null 2>&1 | tee "$COMMUNITY_UPDATE_LOG"
  COMMUNITY_UPDATE_EXIT=${PIPESTATUS[0]}
  if [[ $COMMUNITY_UPDATE_EXIT == 0 ]]; then
    echo -e "✅ Update process completed\n"
  else
    echo -e "⚠️ Community-Scripts update failed with exit code $COMMUNITY_UPDATE_EXIT"
  fi
  rm -f "$COMMUNITY_UPDATE_LOG"
fi
if [[ "$DOCKER_COMPOSE_EXIT" -ne 0 ]]; then
  exit "$DOCKER_COMPOSE_EXIT"
fi
exit "$COMMUNITY_UPDATE_EXIT"
