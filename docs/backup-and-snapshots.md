# Backup and snapshots

[← Back to README](../README.md)

Snapshots and backups are optional protection features and are independent.
`SNAPSHOT=false` skips snapshot creation. A snapshot that the guest or storage
does not support is informational and does not by itself fail or warn about a
guest update. It does not automatically enable a backup. A backup is attempted
only when `BACKUP=true` or, after a requested snapshot cannot be created, the
explicit `BACKUP_LXC_MP=true` fallback applies to an LXC with configured
mount points. Disabling both snapshot and backup does not start that fallback.

If snapshot creation is supported but actually fails, the updater records the
failure and tries a configured backup fallback. If no replacement protection
is available, the existing **Continue after errors** setting decides whether
the guest update continues. A configured backup failure is also reported:
with Continue after errors enabled, the update continues and a successful
package update is recorded as completed with warnings; with it disabled, the
guest update is aborted. Backup failures do not silently enable another
protection method. No backup is started when backups and applicable explicit
fallbacks are disabled.

Relevant settings include:

- `SNAPSHOT` and `KEEP_SNAPSHOTS`
- `BACKUP` and `BACKUP_MODE`
- `BACKUP_LXC_MP`
- `BACKUP_STORAGE`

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
