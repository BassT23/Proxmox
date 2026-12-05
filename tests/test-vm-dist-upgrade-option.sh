#!/usr/bin/env bash
# VM_DIST_UPGRADE: Debian/Ubuntu VMs use apt-get upgrade by default and
# dist-upgrade only when the setting is exactly true, on the SSH and the QEMU
# Guest Agent path alike, with and without phased updates.
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

awk '
  index($0, "VM_APT_UPGRADE_VERB() {") == 1 { found=1 }
  found { print }
  found && $0 == "}" { exit }
' "$ROOT_DIR/update.sh" > "$WORK_DIR/verb.sh"
[[ -s "$WORK_DIR/verb.sh" ]] || fail "VM_APT_UPGRADE_VERB not found in update.sh"
# shellcheck disable=SC1091
source "$WORK_DIR/verb.sh"

unset VM_DIST_UPGRADE
[[ $(VM_APT_UPGRADE_VERB) == upgrade ]] || fail "unset must keep upgrade"
for value in false "" TRUE True yes 1 " true"; do
  VM_DIST_UPGRADE=$value
  [[ $(VM_APT_UPGRADE_VERB) == upgrade ]] || fail "'$value' must keep upgrade"
done
# shellcheck disable=SC2034  # read by the sourced helper
VM_DIST_UPGRADE=true
[[ $(VM_APT_UPGRADE_VERB) == dist-upgrade ]] || fail "true must select dist-upgrade"

# All four Debian/Ubuntu VM command lines (SSH and QGA, with and without phased
# updates) take the verb from the helper; no plain upgrade is left in them.
[[ $(grep -Fc 'apt-get ${DPKG_OPTIONS_STRING} ${vm_apt_upgrade} -y' "$ROOT_DIR/update.sh") == 1 ]] ||
  fail "SSH command without phased updates"
[[ $(grep -Fc 'Always-Include-Phased-Updates=true ${vm_apt_upgrade} -y' "$ROOT_DIR/update.sh") == 1 ]] ||
  fail "SSH command with phased updates"
[[ $(grep -Fc 'apt-get $DPKG_OPTIONS_STRING $vm_apt_upgrade -y' "$ROOT_DIR/update.sh") == 1 ]] ||
  fail "QGA command without phased updates"
[[ $(grep -Fc 'Always-Include-Phased-Updates=true $vm_apt_upgrade -y' "$ROOT_DIR/update.sh") == 1 ]] ||
  fail "QGA command with phased updates"
[[ $(grep -c 'vm_apt_upgrade=$(VM_APT_UPGRADE_VERB)' "$ROOT_DIR/update.sh") == 2 ]] ||
  fail "both paths must call the helper"
if grep -E 'DPKG_OPTIONS_STRING\}? (-o APT::Get::Always-Include-Phased-Updates=true )?upgrade -y' \
  "$ROOT_DIR/update.sh" >/dev/null; then
  fail "a VM command still hard-codes upgrade"
fi

# The setting is read from the config file, shipped off and shown in the Web UI.
grep -Fq "VM_DIST_UPGRADE=\$(awk -F'\"' '/^VM_DIST_UPGRADE=/ {print \$2}' \"\$CONFIG_FILE\")" "$ROOT_DIR/update.sh" ||
  fail "update.sh does not read the key"
for file in update.conf update.conf.dist; do
  grep -Fxq 'VM_DIST_UPGRADE="false"' "$ROOT_DIR/$file" || fail "$file default"
done
grep -Fq '"VM_DIST_UPGRADE"' "$ROOT_DIR/web-ui/server.py" || fail "Web UI key list"

echo 'VM_DIST_UPGRADE option test: PASS'
