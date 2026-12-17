# Checks and updates

[← Back to README](../README.md)

## Check

A check discovers update state and is read-only as far as technically
possible. Package-index metadata may be refreshed where the package manager
requires it; package installation and reboot are not part of a check. It must
never reboot a VM. Depending on the selected check lifecycle mode and
configuration, a stopped or paused guest may be started or resumed
temporarily; the original state is restored only after the updater verifies
that it owns the lifecycle transition and can restore it safely.

Checks report reachability, operating system, updater, update counts,
reboot-required state, and errors. A failed target remains visible as a
target error; other targets continue according to the configured error
policy. A full check with partial failures is reported as completed with
warnings, not as a clean all-target success.

In the Web UI, a running Check uses **Live output**. The view is read-only and
does not provide an input channel. The complete output remains available in
the job log after the Check finishes.

## Update

An update is a mutating operation. It runs the selected package-manager or
guest update path, applies configured snapshot/backup protection, and reports
whether a reboot is needed. `REBOOT_IF_NEEDED` applies only here and defaults
to `false`; if explicitly enabled, the updater may reboot only a supported
running LXC/VM after a fresh successful result requires it. Originally stopped
guests retain their stopped state. API updates are always non-interactive and
never use this automatic reboot path; host and unsupported-target reboots are
reported as manual work. Review the target and job log before starting an
update.

API updates also fail closed before mutation if the selected target would run
custom, script-only, community, helper, or other optional script paths. This
does not change the Web UI, CLI, or scheduler update policy.

Checks and updates are executed as server-side jobs where the CLI/Web UI
dispatches a job. The job remains observable after the browser or SSH session
disconnects, and per-target locking prevents conflicting operations.

When `IN_HEADLESS_MODE=false` and the selected local host/LXC/SSH transport
supports interaction, an Update can be followed in **Live terminal**. Input
and resize are available, but a browser disconnect does not cancel the job.
With `IN_HEADLESS_MODE=true`, or with `-s`/`--silent`, the Update is
non-interactive and has no input channel. QEMU Guest Agent updates are always
non-interactive because `qm guest exec` does not provide guest stdin.

If a target or package manager fails, the error is retained through cleanup
and lifecycle restoration. Successful cleanup does not turn the Update into a
success: the job ends non-zero and is shown as failed, with the specific
cause retained in the terminal and full log. `Continue after errors` permits
later targets to run but does not hide a failure from the final result.

Snapshot and backup are optional protection, not prerequisites for every
update. Only `BACKUP=true` authorizes a Proxmox backup; `BACKUP=false` is an
absolute prohibition. Unsupported snapshots are informational. A real
snapshot or configured-backup error follows the configured continue policy
only if the guest is subsequently verified operational. An unsafe or
unverified guest lifecycle always blocks package mutation, regardless of
`Continue after errors`.

## Output semantics

APT-like paths can report separate security and normal counts. A total-only
updater reports `Updates: X`; it does not pretend that the total is normal
updates or display an unsupported security split. `Unknown` means a supported
classification could not be determined for that run. Invalidated, stale,
offline, unchecked, and incomplete package observations are not presented as
current counts or included as known values in partial overview totals.

| Outcome | Meaning |
| --- | --- |
| **Up to date** | The Web UI labels a completed single-target Update with the compatible no-op exit code 10 as **Up to date**. The exit code is unchanged; checks continue to report their validated counts. |
| **Skipped** | Policy, selection, lifecycle, or another neutral rule intentionally did not perform the requested work. |
| **Unsupported** | The target or operation has no supported capability; this is not a successful package mutation. |
| **Failed** | A required operation failed or a safety condition could not be verified. |
| **Completed with warnings** | Work completed with a reportable partial failure, such as a full check with target errors or an optional snapshot, backup, or extra-update error that the configured policy allowed the run to continue past. An unsafe or unverified guest lifecycle remains a failure, not a warning-only result. |

After a guest or node is rebooted, run a new check to refresh the
`reboot_required` observation. The reboot action does not invent a fresh
package observation or silently clear that status.

## CLI examples

```text
ultimate-updater check
ultimate-updater check 101
ultimate-updater update 101
ultimate-updater status
ultimate-updater status --json
```

The legacy `update <ID>` syntax remains supported. Use status and journal
logs to follow a server-side job.

Related: [Configuration](configuration.md), [Cluster operation](cluster.md),
[Troubleshooting](troubleshooting.md).
