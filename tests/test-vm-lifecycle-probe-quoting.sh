#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT
mkdir -p "$WORK_DIR/bin" "$WORK_DIR/local/VMs" \
  "$WORK_DIR/systemd-root/run/systemd/system"

extract_function() {
  local source_file="$1" function_name="$2"
  awk -v name="$function_name" '
    index($0, name "() {") == 1 { found=1 }
    found { print }
    found && $0 == "}" { exit }
  ' "$source_file"
}

# Load the exact shared runtime and production entrypoints without executing
# their command-line dispatchers.
# shellcheck source=/dev/null
source "$ROOT_DIR/target-runtime.sh"
extract_function "$ROOT_DIR/check-updates.sh" CHECK_GUEST_LIFECYCLE_SSH_PROBE > "$WORK_DIR/entrypoints.sh"
extract_function "$ROOT_DIR/update.sh" GUEST_LIFECYCLE_VM_SSH_COMMAND >> "$WORK_DIR/entrypoints.sh"
extract_function "$ROOT_DIR/job-runner.sh" reboot_shell_quote >> "$WORK_DIR/entrypoints.sh"
extract_function "$ROOT_DIR/job-runner.sh" reboot_probe_vm_ssh >> "$WORK_DIR/entrypoints.sh"
# shellcheck source=/dev/null
source "$WORK_DIR/entrypoints.sh"

cat > "$WORK_DIR/bin/ssh" <<'SSH'
#!/bin/sh
while [ "$#" -gt 0 ]; do
  case "$1" in
    *@*) shift; break ;;
    *) shift ;;
  esac
done
[ "$#" -eq 1 ] || exit 91
printf 'dispatch\n' >> "$SSH_COUNT_LOG"
printf '%s\n' "$1" >> "$SSH_COMMAND_LOG"
exec /bin/sh -c "$1"
SSH

cat > "$WORK_DIR/bin/systemctl" <<'SYSTEMCTL'
#!/bin/sh
case "${1:-}" in
  is-system-running) printf 'running\n'; exit 0 ;;
  is-active) printf 'inactive\n'; exit 3 ;;
  list-jobs) exit 0 ;;
esac
exit 2
SYSTEMCTL
chmod 755 "$WORK_DIR/bin/ssh" "$WORK_DIR/bin/systemctl"
export PATH="$WORK_DIR/bin:$PATH"
export SSH_COMMAND_LOG="$WORK_DIR/ssh.log"
export SSH_COUNT_LOG="$WORK_DIR/ssh-count.log"
export LOCAL_FILES="$WORK_DIR/local"
export UU_REBOOT_PROBE_TIMEOUT=10
: > "$SSH_COMMAND_LOG"
: > "$SSH_COUNT_LOG"
cat > "$LOCAL_FILES/VMs/900" <<'PROFILE'
IP="192.0.2.90"
USER="root"
SSH_VM_PORT="22"
PROFILE

probe=$(PROXMOX_GUEST_LIFECYCLE_PROBE_SCRIPT)
probe=${probe//\/run\/systemd\/system/$WORK_DIR\/systemd-root\/run\/systemd\/system}
/bin/sh -n <<< "$probe"
quoted=$(UU_SHELL_QUOTE_POSIX "$probe")

# Execute the real production probe locally through the nested POSIX-shell
# shape used by the remote commands. It includes the original awk expression.
local_output=$(/bin/sh -c "sh -c $quoted")
grep -Eq '^UU_GUEST_READY\|systemd\|[^[:space:]]+$' <<< "$local_output"

# Exercise all three affected VM-over-SSH entrypoints through a mock SSH
# transport that evaluates the command using dash, as a remote login shell.
check_output=$(CHECK_GUEST_LIFECYCLE_SSH_PROBE 900 "$probe")
grep -Eq '^UU_GUEST_READY\|systemd\|[^[:space:]]+$' <<< "$check_output"

update_output=$(GUEST_LIFECYCLE_VM_SSH_COMMAND 900 "$probe")
grep -Eq '^UU_GUEST_READY\|systemd\|[^[:space:]]+$' <<< "$update_output"

reboot_probe_vm_ssh 900 "$probe" false
grep -Eq '^UU_GUEST_READY\|systemd\|[^[:space:]]+$' <<< "$REBOOT_GUEST_PROBE_OUTPUT"
[[ "$(wc -l < "$SSH_COUNT_LOG")" -eq 3 ]]

# Quotes, backslashes, newlines, AWK syntax and percent sequences must survive
# unchanged. A shell-looking payload is printed literally, never executed.
sentinel="$WORK_DIR/should-not-exist"
payload=$(cat <<'PAYLOAD'
printf '%s\n' 'PAYLOAD|single '\''quote'\''|backslash \|percent %s 100%|literal ; : > "__SENTINEL__"'
PAYLOAD
)
payload=${payload//__SENTINEL__/$sentinel}
quoted_payload=$(UU_SHELL_QUOTE_POSIX "$payload")
payload_output=$(/bin/sh -c "sh -c $quoted_payload")
grep -Fqx "PAYLOAD|single 'quote'|backslash \\|percent %s 100%|literal ; : > \"$sentinel\"" <<< "$payload_output"
[[ ! -e "$sentinel" ]]

# All three paths fail closed without the shared quoting runtime and do not
# dispatch a command. This is relevant to legacy partial installations.
ssh_count=$(wc -l < "$SSH_COUNT_LOG")
unset -f UU_SHELL_QUOTE_POSIX
rc=0
CHECK_GUEST_LIFECYCLE_SSH_PROBE 900 "$probe" >/dev/null 2>&1 || rc=$?
[[ "$rc" -eq 78 ]]
rc=0
GUEST_LIFECYCLE_VM_SSH_COMMAND 900 "$probe" >/dev/null 2>&1 || rc=$?
[[ "$rc" -eq 78 ]]
rc=0
reboot_probe_vm_ssh 900 "$probe" false >/dev/null 2>&1 || rc=$?
[[ "$rc" -eq 78 ]]
[[ "$(wc -l < "$SSH_COUNT_LOG")" -eq "$ssh_count" ]]

echo 'VM lifecycle POSIX shell quoting tests: PASS'
