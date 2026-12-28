#!/bin/bash
set -euo pipefail

ROOT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT

sed -n '/^remote_target_check_collect_diagnostics() /,/^}/p' \
  "$ROOT_DIR/ultimate-updater" > "$WORK_DIR/diagnostics.sh"

cat > "$WORK_DIR/harness.sh" <<'HARNESS'
#!/bin/bash
set -euo pipefail
WORK_DIR=$1
REMOTE_NODE_ARGS=()
REMOTE_NODE_HOST=Proxmox-Test-2
REMOTE_NODE_PORT=22
REMOTE_NODE_USER=root
PROCESS_COUNT=1
CLEANED=false

timeout() { shift; "$@"; }
ssh() {
  local command="${!#}"
  case "$command" in
    *'grep -E'*'REMOTE_TARGET_CHECK_PHASE'*)
      printf '%s\n' \
        'REMOTE_TARGET_CHECK_PHASE target=983 phase=qga_osinfo_end rc=124' \
        'REMOTE_TARGET_CHECK_PHASE target=999 phase=must_be_filtered rc=0' \
        'REMOTE_TARGET_CHECK_PHASE target=983 phase=apt_count_end transport_rc=0 guest_rc=0 error=none' \
        'REMOTE_TARGET_CHECK_PHASE target=983 phase=qga_readiness_exec_end transport_rc=0 guest_rc=0 error=none'
      ;;
    *'shutil.rmtree'*) CLEANED=true ;;
    *'REMOTE_TARGET_CHECK_PROCESS_COUNT='*)
      if [[ "$PROCESS_COUNT" == 1 ]]; then
        printf '%s\n' \
          'REMOTE_TARGET_CHECK_PROCESS pid=234 ppid=1 state=S comm=bash wchan=futex_wait elapsed=301' \
          'REMOTE_TARGET_CHECK_PROCESS_COUNT=1'
      else
        printf 'REMOTE_TARGET_CHECK_PROCESS_COUNT=0\n'
      fi
      ;;
    *) return 2 ;;
  esac
}
source "$WORK_DIR/diagnostics.sh"
remote_target_check_collect_diagnostics \
  /tmp/ultimate-updater-check-target-123-456-789 983 Proxmox-Test-2 0123456789abcdef0123456789abcdef01234567 \
  2> "$WORK_DIR/active.log"
grep -Fq 'node=Proxmox-Test-2 controller_commit=0123456789abcdef0123456789abcdef01234567 REMOTE_TARGET_CHECK_PHASE target=983 phase=qga_osinfo_end rc=124' "$WORK_DIR/active.log"
grep -Fq 'REMOTE_TARGET_CHECK_PHASE target=983 phase=qga_readiness_exec_end transport_rc=0 guest_rc=0 error=none' "$WORK_DIR/active.log"
grep -Fq 'controller_commit=0123456789abcdef0123456789abcdef01234567 REMOTE_TARGET_CHECK_PROCESS pid=234 ppid=1 state=S comm=bash wchan=futex_wait elapsed=301' "$WORK_DIR/active.log"
! grep -Fq 'target=999' "$WORK_DIR/active.log"
grep -Fq 'workspace_cleanup=deferred_active_worker' "$WORK_DIR/active.log"
[[ "$CLEANED" == false ]]

PROCESS_COUNT=0
remote_target_check_collect_diagnostics \
  /tmp/ultimate-updater-check-target-123-456-790 983 Proxmox-Test-2 unknown \
  2> "$WORK_DIR/finished.log"
grep -Fq 'matching_processes=0' "$WORK_DIR/finished.log"
grep -Fq 'workspace_cleanup=complete' "$WORK_DIR/finished.log"
[[ "$CLEANED" == true ]]

if remote_target_check_collect_diagnostics /tmp/unrelated 983 Proxmox-Test-2 unknown 2>/dev/null; then
  echo 'unvalidated remote workspace was accepted' >&2
  exit 1
fi

echo 'remote target-check diagnostics remain separate and scoped: PASS'
HARNESS

chmod 750 "$WORK_DIR/harness.sh"
bash "$WORK_DIR/harness.sh" "$WORK_DIR"
