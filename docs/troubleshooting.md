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

## Connectivity check failed

The host and guest checks use the configured `EXE_FOR_INTERNET_CHECK` and
`URL_FOR_INTERNET_CHECK` values. A missing probe executable is reported
separately from a probe that ran and returned a non-zero status. A timeout is
reported as an unknown probe result. A failed ping or other configured probe
does not, by itself, prove that DNS or general Internet access is unavailable;
the result may also reflect ICMP filtering, routing, or the probe's own
limitations.

For SSH-based checks, `SSH_TRANSPORT` means the SSH operation did not complete
successfully; it does not identify whether the cause was name resolution,
authentication, host policy, or another transport problem. For QGA checks,
`QGA_TRANSPORT` indicates an agent transport/status failure, while
`QGA_GUEST_EXEC_FAILED` means the agent could not execute the probe. A
successful `qm agent <VMID> ping` alone does not prove that guest execution
works. External targets use their configured SSH/package-check path and do not
run a separate ping probe.

Inspect the target's structured status error, job log, and (when enabled)
debug diagnostics. The Web UI deliberately presents a bounded explanation and
does not expose raw SSH output, command text, or credentials. After correcting
the underlying issue, run a new check; a successful later observation can
replace the current connectivity error without changing historical job
results. Do not change DNS, firewall, or network settings automatically to
clear a failed check.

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
After a terminal result and required logs have been persisted and verified, a
failed transient updater unit may be cleared individually. The stored job
status and retained output do not depend on that unit remaining loaded; an
absent unit is not evidence that the job succeeded or that its result is
missing. Do not run a global `systemctl reset-failed` to clean up updater jobs.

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

## APT lock or cleanup failed

APT package operations use a bounded native dpkg-lock wait where supported;
metadata refresh also has its own command timeout because the dpkg-lock option
does not cover every APT index lock. Read the reported phase, exit code, and
original package-manager output to distinguish a refresh, package-count,
upgrade, autoremove, or autoclean failure. A successful package upgrade is
followed by a safe status refresh even if later cleanup fails, but that refresh
does not turn the failed target into a successful update. Never delete APT
lock files or terminate another package-manager process to clear a lock.

## Need more diagnostics

Set `DEBUG="true"` temporarily, reproduce the issue, and collect only the
relevant log lines. DEBUG exposes technical transport and lifecycle details;
normal output keeps those details filtered. Remove secrets, private paths,
and credentials before sharing a report.

Related: [Configuration](configuration.md), [Notifications](notifications.md),
[Upgrading](upgrading.md).
