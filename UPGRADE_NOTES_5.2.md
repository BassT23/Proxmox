# Upgrade notes: 5.1.3 to 5.2

Status: 5.2 Beta 6 is a pre-release candidate for validation, not a stable
release. The stable line remains 5.1.3 on `master`.

## Choose the channel explicitly

Ultimate Updater is installed once on the central Proxmox installation. Use
the existing self-update path and select the channel deliberately:

```bash
# Stable master remains the default target for a bare update.
update master -up

# Use beta for the published pre-release. Use develop only for development.
update beta -up
update develop -up
```

The bare `update -up` continues to target `master`. The installed branch is
recorded in build metadata, while the explicit `beta` or `develop` selector
chooses the source to install. Do not infer a release or Beta number from the
branch name; verify the installed build identity with the normal status or
version view. The `develop` branch is a moving development channel, not a
release pin.

## What the upgrade preserves

The existing installer/self-update path merges the target defaults into the
current configuration without executing the configuration file. Existing
values, comments, unknown settings (except for the retired backup-authorization
key described below), External registrations, and the configured Web UI port
are preserved. Missing supported defaults are added safely.

The following state remains user-owned and is not replaced by the repository
payload:

- `update.conf` and its migrated defaults;
- `target-selection.json` and its Check/Update selection rules;
- `status.json`, job state, and runtime workspaces;
- internal `VMs/<VMID>` SSH profiles;
- External target configuration and helper state.

The installer also validates the target configuration migration helper before
replacing installed files. A source-release pin or an invalid staged source
blocks source replacement before mutation.

### Backup authorization migration

Only `BACKUP=true` authorizes a Proxmox backup. `BACKUP=false` is an absolute
prohibition; mount points, unsupported snapshots, and older settings cannot
override it. The obsolete `BACKUP_LXC_MP` setting is ignored and removed during
configuration merge. A timestamped pre-merge configuration copy is retained;
the migration does not change `BACKUP` or enable backups. Review the saved
configuration and explicitly set `BACKUP=true` only if backups are intended.

When `BACKUP_MODE` is missing, the default is `snapshot`. Existing explicit
`snapshot`, `suspend`, or `stop` values are preserved. These modes can affect
guest availability; review [Backup and snapshots](docs/backup-and-snapshots.md)
before enabling backup execution.

### Optional Web UI service

`WEB_UI_ENABLED` is stored in `/etc/ultimate-updater/web-ui.conf` and defaults
to `true`. Setting it to `false` makes the installer skip the Web UI port
check and service enable/start/restart steps. It does not stop a service that
is already running and does not disable the CLI, scheduler, checks, or updates.
If the service should be stopped, disable it deliberately as a separate
administrative action. Re-enabling the setting allows a later installer run
to manage the service again.

### Package update policy

`VM_DIST_UPGRADE=false` remains the default. When enabled, it selects
`apt-get dist-upgrade` for Debian/Ubuntu VMs over SSH or QEMU Guest Agent; it
can install dependencies and remove packages. It is not an operating-system
release upgrade. Host and LXC package paths already use their configured
upgrade strategy. Pacman does not use a standalone sync-database refresh; see
[Supported systems](docs/supported-systems.md) for the cache-freshness tradeoff.

## Restart and reboot behavior

An upgrade from the 5.1.3 line to 5.2 does not require a general Proxmox host
restart in the existing migration logic. When `WEB_UI_ENABLED=true` (the
default), the installer enables and starts or restarts the Web UI service as
part of the normal installation/update path. When it is `false`, the installer
leaves that service untouched.

Individual package or kernel updates may still report `REBOOT REQUIRED`; that
status belongs to the updated system and is not an automatic host reboot by
the updater. The older 5.0-to-5.1 migration restart requirement remains a
historical compatibility case and is not a 5.1.3-to-5.2 prerequisite.

## Before and after the upgrade

Before changing channels:

1. Keep a current, restorable backup of the Proxmox installation and relevant
   updater configuration.
2. Confirm that the intended branch is `master`, `beta`, or `develop` and that
   the source-release pin policy permits the requested source replacement.
3. For a pre-release channel, review the corresponding release notes and use
   a maintenance window appropriate for the installation.

After the command completes:

1. If `WEB_UI_ENABLED=true`, confirm that `ultimate-updater-web.service` is
   enabled and active and open the configured Web UI port (default `8765`).
   If it is `false`, use the CLI and do not expect the installer to manage the
   service.
2. Confirm the displayed or CLI-reported product version, branch, and build
   identity.
3. Confirm that `update.conf`, External settings, VM SSH profiles, and the
   existing Check/Update target-selection rules are present.
4. Review the status and run a check before scheduling updates. A fresh check
   is also required after reboot to refresh the reboot-required indicator.
5. Complete any required External helper or verified-backup setup before an
   External update.

If an upgrade is interrupted, use the previously verified release and normal
configuration backup/rollback procedure. Do not replace user-owned runtime
state with a repository fixture or manually bypass the updater's safety gates.

## Known limitations

- Beta 6 remains a validation pre-release; the installed-cluster acceptance
  items in the [Beta 6 release notes](RELEASE_NOTES_5.2-beta.6.md) remain open
  before any stable promotion.
- Windows checks and opt-in updates remain bounded by the documented QGA/SSH,
  servicing, and central product-path validation requirements.
- External updates remain blocked when the required recent verified backup is
  unavailable.
- The integration API is under development and may change before stable
  release.
