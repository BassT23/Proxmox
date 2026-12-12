# Backup and snapshots

[← Back to README](../README.md)

Snapshots and backups are optional, independent protections. `SNAPSHOT=false`
skips snapshot creation. Only `BACKUP=true` authorizes a `vzdump` backup;
`BACKUP=false` is an absolute prohibition. Unsupported snapshots are
informational and never enable a backup. Additional mount points and legacy
`BACKUP_LXC_MP=true` values do not change this authorization.

When a snapshot is unsupported, the update continues without treating that
fact as an error or warning. If a snapshot operation actually fails, the
failure is recorded and an explicitly configured backup is still considered.
Without such a backup, **Continue after errors** decides whether the update
may proceed. A configured backup failure is also reported: with Continue after
errors enabled, the update may continue only if the guest is subsequently
verified operational; a successful package update is then recorded with
warnings. With it disabled, the update is aborted. Regardless of this setting,
an uncertain, stopping, suspended, or unexpectedly stopped guest is never
allowed to proceed into package mutation.

Relevant settings include:

- `SNAPSHOT` and `KEEP_SNAPSHOTS`
- `BACKUP`, `BACKUP_MODE`, and `BACKUP_STORAGE`

The obsolete `BACKUP_LXC_MP` option has been retired. Existing values are
ignored immediately and are removed from `update.conf` during the normal
configuration merge; the pre-migration configuration copy is retained by the
updater as a `.bak.<timestamp>` file. No backup setting is automatically
enabled during migration.

When omitted, `BACKUP_MODE` defaults to `snapshot`; explicitly saved modes are
preserved. Supported modes are `snapshot`, `suspend`, and `stop`. The selected
mode can affect service availability: `snapshot` minimizes downtime but may
briefly interrupt a guest; `suspend` can temporarily suspend it; `stop` shuts
down a running guest during backup. Proxmox behavior varies with guest type
and storage. This is not a zero-downtime guarantee. Additional bind/device
mounts may be excluded by Proxmox and are not separately copied by the updater.

`BACKUP_STORAGE` is a Proxmox Storage ID, not a filesystem path, PBS
datastore name, or mount point. Discover active backup-capable IDs with:

```bash
pvesm status -content backup
```

For example, use `BACKUP_STORAGE="pbs"` when `pbs` is the Proxmox storage ID.
Leave it empty to keep automatic selection. An unknown or inactive ID is
rejected rather than silently falling back.

Review storage capacity and restore procedures before enabling backups. The
updater reports snapshot and backup errors and never claims that protection
was created when it was not. Snapshot/backup continuation applies only to
these optional protection features; package-integrity and concurrency safety
checks remain fail-closed.

External systems are not given Proxmox snapshots or vzdump backups; their
separate backup-verification gate is described in [External systems](external-systems.md).

Related: [Configuration](configuration.md), [Checks and updates](checks-and-updates.md).
