# Ultimate Updater 5.2 — Beta 5

Status: Pre-release published on 2026-12-13. Beta 5 is for validation and is
not a stable release. The current stable line remains 5.1.3 on `master`.

## Beta 5 highlights

- Package checks and remote status handback use target-bound identity,
  operation provenance, freshness, and fail-closed reconciliation.
- Proxmox task completion is synchronized and unresolved tasks are retained
  for identity-bound recovery. Guest readiness and explicit reboot outcomes
  are verified without globally serializing independent targets.
- Backup execution requires `BACKUP=true`; `BACKUP=false` prohibits every
  backup. The retired `BACKUP_LXC_MP` setting cannot authorize one.
  Unsupported snapshots are informational, while unsafe guest lifecycle
  states still block package mutation.
- Docker Compose capability detection and error handling, package-manager
  diagnostics, cluster target selection, partial status summaries, and
  update-result presentation are improved.
- Windows VM OS detection is shared between check and update paths. VMID
  validation and the streamed single-target remote handoff are improved.

## 5.2 features retained from earlier betas

- `WEB_UI_ENABLED=false` allows headless installations to keep the CLI and
  update engine without installer-managed Web UI service activation. The
  default remains enabled.
- `VM_DIST_UPGRADE=false` is an opt-in for Debian/Ubuntu VM package upgrades
  over SSH or QEMU Guest Agent. It is not an operating-system release upgrade.
- The Web UI includes Modern and Classic themes, independent Check/Update
  selection, persistent jobs, and a scoped integration API.
- The versioned API exposes read-only and scoped action endpoints under
  `/api/v1`; each endpoint requires a bearer token with the relevant
  permission. It does not expose a general shell or arbitrary systemd
  commands.
- External APT/DNF paths, Apprise notifications, scheduled-check heartbeat,
  Windows Update Agent handling, and scoped update results remain subject to
  their individual requirements in the documentation.

## Package, check, and update behavior

APT checks refresh package metadata before producing structured counts and
fail closed when refresh or counting fails. Updates establish a fresh,
target-bound baseline before mutation. APK, DNF/YUM, and FreeBSD `pkg` paths
use their documented package-manager queries; Pacman continues to use its
existing sync database to avoid partial upgrades, so result freshness depends
on that cache. Security splits are shown only where the package backend can
reliably classify them.

Verified zero-update results are presented as **Up to date**. Intentional
skips, unsupported targets, failures, and completed-with-warnings remain
distinct. The update exit-code contract is unchanged. A reboot-required value
comes from the last successful observation; run another check after reboot to
refresh it.

## Safety and security boundaries

- Snapshot and backup are independent. Only `BACKUP=true` authorizes
  `vzdump`; the legacy `BACKUP_LXC_MP` setting is ignored and removed during
  configuration migration without enabling backups.
- Optional snapshot/backup errors follow the configured error policy only
  when the guest is verified operational. Lifecycle uncertainty, active or
  unresolved Proxmox tasks, identity mismatches, and incomplete package
  provenance continue to block unsafe mutation.
- Cluster node names are canonical target identity. SSH addresses and
  overrides are transport details and cannot change the selected node.
- Temporary remote host workers do not check for or install Ultimate Updater
  on the destination node; source self-updates remain a controller-side path.
- The action-enabled Web UI and machine API require authentication. API
  tokens are scoped; API actions use the normal update, lifecycle, identity,
  reservation, and backup gates.

## Known limitations and remaining acceptance

- Beta 5 is not a stable-release baseline. Installed-cluster validation is
  still required for full and selective cluster updates, remote package
  mutation, snapshot creation/deletion, explicitly authorized backup modes,
  `fstrim`, Web UI guest reboots for LXC and VM, parallel jobs, and safe task
  abort/reconciliation.
- Windows has documented transport and servicing requirements. A complete
  successful central product-path installation remains pending the stable QGA
  acceptance described in the [Windows guide](docs/windows.md).
- Pacman counts use the existing sync database; the check does not perform an
  isolated `pacman -Sy` refresh.
- External targets do not receive Proxmox `vzdump` backups. Their separate
  verified-backup gate must be satisfied; automatic provider-specific backup
  orchestration is not included.
- Snapshot/backup support depends on Proxmox guest and storage capabilities.
  Bind/device mount data excluded by Proxmox is not separately copied.
