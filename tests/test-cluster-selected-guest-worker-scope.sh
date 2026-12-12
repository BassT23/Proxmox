#!/usr/bin/env bash
# The streamed remote host worker is constrained to the exact guest identity
# set reserved by the controller, even if its local inventory is broader.
set -euo pipefail

ROOT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT

awk '/^UPDATE_SELECTED_GUEST_DISPATCH_VALIDATE\(\) \{/{copy=1} copy{print} copy && /^}/ {if (++functions == 2) exit}' \
  "$ROOT_DIR/update.sh" > "$WORK_DIR/functions.sh"
awk '/^API_UPDATE_TARGET_IDENTITY_GUARD\(\) \{/{copy=1} copy{print} copy && /^}/ {exit}' \
  "$ROOT_DIR/update.sh" >> "$WORK_DIR/functions.sh"
[[ -s "$WORK_DIR/functions.sh" ]]

cat > "$WORK_DIR/run.sh" <<'HARNESS'
#!/usr/bin/env bash
set -euo pipefail
source "$1"
UU_SELECTED_GUEST_DISPATCH=true
UU_REMOTE_NODE_HANDOFF=true
UU_INTERNAL_SKIP_HOST_TARGET=true
UU_SELECTED_GUEST_TARGETS='191,210'
UU_SELECTED_GUEST_KINDS='191:lxc,210:vm'
export UU_SELECTED_GUEST_DISPATCH UU_REMOTE_NODE_HANDOFF UU_INTERNAL_SKIP_HOST_TARGET
export UU_SELECTED_GUEST_TARGETS UU_SELECTED_GUEST_KINDS
export UU_API_ACTION=update UU_API_EXPECTED_TARGET_ID=host:Proxmox-Test-2
export UU_API_EXPECTED_TARGET_KIND=host UU_API_EXPECTED_TARGET_NODE=Proxmox-Test-2
export UU_API_EXPECTED_TARGET_LOCAL=remote
UPDATE_SELECTED_GUEST_DISPATCH_VALIDATE
UU_SELECTED_GUEST_DISPATCH_VALIDATED=true
export UU_SELECTED_GUEST_DISPATCH_VALIDATED
UPDATE_SELECTED_GUEST_DISPATCH_ALLOWS 191 lxc
UPDATE_SELECTED_GUEST_DISPATCH_ALLOWS 210 vm
! UPDATE_SELECTED_GUEST_DISPATCH_ALLOWS 191 vm
! UPDATE_SELECTED_GUEST_DISPATCH_ALLOWS 192 lxc
hostname() { [[ "${1:-}" != -s ]] || printf 'Proxmox-Test-2\n'; }
cluster_target_api_identity_matches() {
  [[ "$1" =~ ^(191|210)$ && "$3" == Proxmox-Test-2 && "$4" == remote ]]
}
# The initial host entry point is bound to the canonical remote host. Once the
# worker validates its selected guest scope, each guest check must replace
# that host identity with its exact selected ID/type while retaining owner.
API_UPDATE_TARGET_IDENTITY_GUARD host host
API_UPDATE_TARGET_IDENTITY_GUARD 191 lxc
API_UPDATE_TARGET_IDENTITY_GUARD 210 vm
UU_API_EXPECTED_TARGET_NODE=Proxmox-Test-3
if API_UPDATE_TARGET_IDENTITY_GUARD 191 lxc; then
  echo 'selected guest with a mismatched canonical owner was accepted' >&2
  exit 1
fi
UU_API_EXPECTED_TARGET_NODE=Proxmox-Test-2
if API_UPDATE_TARGET_IDENTITY_GUARD 191 vm; then
  echo 'selected guest with mismatched type was accepted' >&2
  exit 1
fi
if API_UPDATE_TARGET_IDENTITY_GUARD 192 lxc; then
  echo 'unselected guest was accepted' >&2
  exit 1
fi
# The same exact scope is used by a streamed child on the local controller;
# that path does not set UU_REMOTE_NODE_HANDOFF.
unset UU_REMOTE_NODE_HANDOFF
UPDATE_SELECTED_GUEST_DISPATCH_VALIDATE
HARNESS
chmod 0755 "$WORK_DIR/run.sh"
bash "$WORK_DIR/run.sh" "$WORK_DIR/functions.sh"

expect_invalid() {
  local ids="$1" kinds="$2"
  if UU_SELECTED_GUEST_TARGETS="$ids" UU_SELECTED_GUEST_KINDS="$kinds" \
    bash -c 'source "$1"; UU_SELECTED_GUEST_DISPATCH=true UU_REMOTE_NODE_HANDOFF=true UU_INTERNAL_SKIP_HOST_TARGET=true; UPDATE_SELECTED_GUEST_DISPATCH_VALIDATE' \
      _ "$WORK_DIR/functions.sh"; then
    printf 'invalid controller guest scope was accepted: %s / %s\n' "$ids" "$kinds" >&2
    return 1
  fi
}
expect_invalid '191,191' '191:lxc,191:lxc'
expect_invalid '191,210' '191:lxc,191:vm'
expect_invalid '191,210' '191:lxc'

# Guard both actual mutation loops and the controller-to-worker handoff against
# future regressions that would leave the exact selection advisory only.
grep -Fq "UPDATE_SELECTED_GUEST_DISPATCH_ALLOWS \"\$CONTAINER\" lxc" "$ROOT_DIR/update.sh"
grep -Fq "UPDATE_SELECTED_GUEST_DISPATCH_ALLOWS \"\$VM\" vm" "$ROOT_DIR/update.sh"
grep -Fq 'UU_SELECTED_GUEST_DISPATCH=true UU_SELECTED_GUEST_TARGETS=%q UU_SELECTED_GUEST_KINDS=%q' "$ROOT_DIR/update.sh"

echo 'cluster selected-guest worker scope tests: PASS'
