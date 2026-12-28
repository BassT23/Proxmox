# Cluster operation

[← Back to README](../README.md)

Ultimate Updater is normally installed once on a Proxmox cluster. The central
installation coordinates the inventory, checks, updates, status, jobs, and
notifications. A standalone Proxmox node is also supported.

Remote Proxmox nodes are resolved from the canonical cluster/Corosync node
inventory. The canonical node name is the target identity; an SSH address,
hostname override, or transport alias is only a connection destination and
must not change that identity. IP enumeration order and `hostname -i` are not
identity sources. Missing, unknown, ambiguous, or conflicting mappings fail
closed rather than guessing a local or remote node.

Guests remain associated with their canonical owning node. A check or update
started on another node is dispatched to the owner when required. Depending
on the operation, the controller streams a temporary worker context to the
remote node; the remote worker does not need a second permanent administrative
installation. A temporary remote host worker does not run the Ultimate Updater
version-check or self-install path; source self-updates remain on the
controller. The controller remains the source of truth for job visibility,
while execution, logs, status records, and result handback remain bound to the
actual owner and target.

For dispatched remote work, the executing worker reads its staged build
metadata and the remote host's installed build metadata, then records both
alongside the separately identified controller commit. Update-worker builds
are retained in the terminal worker state and copied into the matching remote
reference after the existing operation and identity checks pass. Remote check
provenance is attached to the controller job record. Missing provenance in
older records remains unknown; it is never inferred from a current controller
or host version and is not, by itself, a reason to block an operation.

The Web UI presents cluster nodes and their LXC/VM guests in one overview.
Remote status is imported into the central status model only with matching
target identity, owner node, operation ID, generation, and package-check
provenance. A check does not overwrite `last_update`; package counts and
reboot state retain their distinct meanings. A reboot-required value is based
on the last valid check and needs a new check after reboot to refresh.

## Task and mutation recovery

Proxmox operations such as snapshots, backups, guest lifecycle changes, and
some file transfers may run as tasks. A command returning or a guest becoming
reachable is not by itself proof that such a task completed. The updater
tracks task identity and operation context, then confirms terminal task state
and a safe guest lifecycle before allowing dependent package mutation or
releasing a reservation.

Unresolved or incomplete task evidence stays fail-closed and may block another
mutation for the same target. Later checks and normal reconciliation can
release a guard only after the task, owner, operation, and guest state are
verifiably consistent. Do not manually delete task guards, mutation markers,
remote references, or status records to clear a conflict. Independent targets
remain eligible for concurrent work.

Before installation, make sure canonical cluster names resolve consistently
and that the controller has the required verified SSH host keys and
permissions. An SSH override changes transport only; it cannot reassign a
target to another node. Do not install another administrative updater instance
on every node.

Related: [Installation](installation.md), [SSH and VM access](ssh.md),
[Checks and updates](checks-and-updates.md).

# Guest ownership and migration

Within one Proxmox cluster, a guest's logical identity is its VMID together
with its guest type (`vm` or `lxc`). Its current Proxmox node is a mutable
owner, not part of the permanent logical identity. When the authoritative
cluster inventory reports a unique owner change, the current owner must also
confirm the typed guest configuration and have no active task or lifecycle
lock before the status model can reconcile it.

Owner reconciliation is serialized with status writes. It increments a
monotonic `owner_generation` and the package-data generation, invalidates old
package counts, and requires a fresh check. Guest update history and
guest-specific settings are retained. The owner generation fences delayed
package-status imports and remote `last_update` projections from an earlier
owner, including after a guest moves A → B → A. Legacy remote references that
do not contain an owner generation cannot project a guest update result; their
job history remains available and normal status reconciliation remains
separate.

An active or malformed package reservation, an unresolved or unverified
Proxmox task guard, pending remote handoff, ambiguous or unavailable cluster
inventory, changed guest type, owner configuration lock, or active owner task
blocks automatic reconciliation. A terminal task guard with a valid persisted
task result and guest-readiness proof is archived in task history before the
owner change. Checks re-resolve ownership for each guest immediately before
its preflight, so one guest blocked by unresolved state does not abort checks
for unrelated guests or External targets. The old node does not have to be
reachable when no unresolved operation remains. The updater does not infer
migration completion from the Web UI or from the absence of a worker process.

This logical identity model cannot distinguish deletion and recreation of the
same VMID with the same guest type in the same cluster. That limitation
already exists in Proxmox's VMID-based identity and is not solved by owner
reconciliation. The updater does not write an identifier into guest
configuration. External Proxmox changes can still race with an updater check
or mutation; current ownership is revalidated at status finalization and
before a package mutation, but no cross-system transaction can make an
independent Proxmox migration atomic with an updater operation.
