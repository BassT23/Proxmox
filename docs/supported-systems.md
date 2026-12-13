# Supported systems

[← Back to README](../README.md)

Support depends on both the operating system and the selected transport.
Checks and updates must be validated for the target before enabling a
mutating path.

| System/updater | Security split | Notes |
| --- | --- | --- |
| Debian/Ubuntu APT | Supported where detected | Normal and security counts are separate. Kali is handled as Debian-based. |
| Fedora DNF | Total-only unless a separate split is reported | Use the current DNF path and review results. |
| CentOS/RHEL YUM/DNF | Total-only unless a separate split is reported | RPM-like systems are not guessed from unknown metadata. |
| Arch Pacman | Total-only | Counts come from the Pacman path. |
| Alpine APK | Total-only | Counts come from the APK path. |
| FreeBSD/pfSense `pkg` | Total-only | Read-only `pkg version -U -l '<'` check. |
| Windows | Total-only; Windows Server 2025 check path validated | Uses a working key-based VM SSH/OpenSSH transport first and the existing QGA/`guest-exec` path as fallback; see the [Windows guide](windows.md). Updates are opt-in. A complete central product-path mutating acceptance remains pending; follow the servicing and recovery-point requirements. |

## Package-manager behavior

APT checks refresh package metadata before calculating structured counts.
Refresh or count failures remain errors with unknown package counts; they do
not fall back to historical values or report a fabricated zero. Debian and
Ubuntu paths can split security from normal updates when repository metadata
supports that classification. `VM_DIST_UPGRADE` is an opt-in for Debian/Ubuntu
VM updates only; it selects `apt-get dist-upgrade` instead of `apt-get
upgrade` over SSH and QGA and may remove packages. It is not a distribution
release upgrade. Host and LXC update strategies are separate from that VM
setting.

APK, DNF/YUM, and `pkg` checks use their own refresh/count lifecycle and report
total-only values where a security split is not reliable. Pacman uses its
existing sync database and the normal full upgrade strategy; the updater does
not perform a standalone `pacman -Sy`, which can leave the displayed count
dependent on the current local sync database. Do not treat different
package-manager counts as directly comparable across hosts.

Docker Compose is an optional extra update, not part of the OS package count.
The updater validates Compose v2 first and prefers it when working, with a
validated v1 legacy fallback only if v2 is unavailable. See
[Configuration](configuration.md) for project discovery, failure, and cleanup
behavior.

## FreeBSD and pfSense

pfSense/FreeBSD can be checked over SSH or, when the QEMU Guest Agent and
guest execution work, through QGA. The check uses the read-only package query
`pkg version -U -l '<'` and reports a total update count. There is no reliable
normal/security split for this updater, so the UI and notifications show
`Updates: X`.

`FREEBSD_UPDATES` controls the writing update path only. A disabled setting
does not disable a read-only check; it blocks the actual FreeBSD/pfSense
update operation.

## VM requirements

QGA VMs need both `qm agent <VMID> ping` and the required `guest-exec`
operations. SSH VMs need reachable key-based access. A reachable agent alone
does not guarantee that package commands can be executed.

## External systems

External Linux support is SSH-based and currently covers APT and DNF-style
helper paths according to the external-system configuration. See
[External systems](external-systems.md) for backup and privilege limits.

LXC distribution upgrades use the existing update path where the guest and
package manager support them. Review the target and keep a recovery path
before requesting a distribution upgrade.

Related: [SSH and VM access](ssh.md), [Checks and updates](checks-and-updates.md).
