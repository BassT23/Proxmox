# Troubleshooting

[← Back to README](../README.md)

## Web UI is not reachable

Check the service and port:

```bash
systemctl status ultimate-updater-web
journalctl -u ultimate-updater-web
```

The default port is `8765`. Confirm the configured port and firewall path.
With automatic HTTPS, a missing Proxmox certificate may cause the documented
HTTP transition fallback; explicitly required HTTPS reports an unusable
certificate as an error.

If `WEB_UI_ENABLED=false`, the installer intentionally does not manage the
service and does not check the UI port. This does not disable CLI or scheduled
jobs. Changing the setting back to `true` lets a later installer run manage
the service; it does not automatically restart a currently running service
just because the setting was edited.

## SSH connection failed

Verify name resolution, host fingerprints, key permissions, user, port, and
the resolved Internal SSH source. A disabled override is intentionally not
used. For External systems, run the explicit setup procedure and confirm the
remote helper/sudo rule.

## QGA is not ready

From the Proxmox host, check:

```bash
qm agent <VMID> ping
qm guest exec <VMID> -- true
```

Both are needed for QGA-based package operations. If the guest is stopped or
paused, review the lifecycle settings and wait for the configured readiness
delay.

## Unsupported OS or package failure

Read the target error and job log first. Do not force a Linux package path on
FreeBSD/pfSense or an unknown RPM system. APT package checks refresh metadata
before structured counts. External non-root APT checks require the exact
preconfigured restricted helper permission; refresh or count errors remain
errors with unknown counts. The updater does not use stale counts as a
successful zero-update result. Pacman checks use the existing sync database
and do not run a standalone `pacman -Sy`.

## Counts still look stale after an update or reboot

Use the target's latest check result and package freshness, not only the last
update log. A check does not change `last_update`; package counts and reboot
state come from validated check observations. Run a fresh check after a
reboot to refresh `reboot_required`. Invalidated, stale, offline, unchecked,
or incomplete observations must not be interpreted as current numeric counts.
Do not edit `status.json` or substitute a value from another node.

## Backup storage rejected

`BACKUP_STORAGE` must be an active Proxmox Storage ID with backup content,
such as `pbs`. It is not a path or PBS datastore name. Check with
`pvesm status -content backup` and either correct the ID or leave the setting
empty for automatic selection.

If `BACKUP=false`, no backup is authorized, even when a snapshot is unsupported
or a mount point is present. `BACKUP_LXC_MP` is obsolete and cannot authorize
backup execution. To request a backup, deliberately enable `BACKUP=true` and
verify the storage and selected `BACKUP_MODE`. Do not remove a task guard or
mutation reservation manually after a failed backup or lifecycle transition.

## Job appears stuck or interrupted

Jobs are server-side. Inspect `ultimate-updater status`, the retained job log,
and `journalctl` for the relevant unit. A browser/SSH disconnect does not
cancel a started job; a host shutdown/reboot is reported as interrupted.

For a running job, open **Live terminal** for an interactive Update or
**Live output** for a Check/non-interactive job. Reopen or reconnect the view
if the browser was closed. After a failure, **Job failed** means the job
returned a non-zero result. The root cause is normally earlier in the live
output or in the complete retained log. Typical classes are an APT/repository
error, a connectivity failure, or a transport/QGA failure; they are not all
network errors.

If the UI reports **Stream unavailable**, check the job state first, reopen the
terminal, and inspect the complete job log. If the problem is reproducible,
inspect the Web UI service journal with `journalctl -u
ultimate-updater-web.service`.

An unresolved Proxmox task or guest lifecycle may intentionally block another
mutation for that target. Inspect the specific job log, task/UPID diagnostics,
owner node, operation ID, and guest state. A worker exit or elapsed timeout is
not proof that the Proxmox task stopped. Allow the normal reconciliation path
to resolve a task only after terminal task status and safe guest readiness are
confirmed. Do not delete task guards, remote references, or mutation markers
to clear a conflict; if status remains unverified, collect the diagnostics and
request operator review.

## Docker Compose update failed

The updater validates the installed Compose command before project operations
and prefers working v2. A failed v2 deployment is not retried through v1
because a partial deployment may already have changed services. Read the
failed project and step in the job log; enable `DEBUG=true` temporarily for
version-detection details. Docker cleaning is skipped when a project update
fails. Review `DOCKER_COMPOSE`, `COMPOSE_PATH`, and `DOCKER_CLEANUP` before
retrying. Cleanup is global to the Docker target; `DOCKER_CLEANUP_VOLUMES=true`
additionally allows pruning unused anonymous volumes when cleanup is enabled.
This option does not request named-volume cleanup.

## Need more diagnostics

Set `DEBUG="true"` temporarily, reproduce the issue, and collect only the
relevant log lines. DEBUG exposes technical transport and lifecycle details;
normal output keeps those details filtered. Remove secrets, private paths,
and credentials before sharing a report.

Related: [Configuration](configuration.md), [Notifications](notifications.md),
[Upgrading](upgrading.md).
