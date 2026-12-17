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
