<div align="center">

# Ultimate Updater 5.2

Status: Beta 5 remains the latest published 5.2 pre-release. Beta 6 is being
prepared on `develop` and has not been published. The 5.2 line is not a stable
release.

<img src="https://github.com/user-attachments/assets/df181f9c-683b-4e9b-9234-80c158c7da98"
       style="max-width: 100%; height: auto; display: block; margin: 0 auto;" />

[![GitHub release](https://img.shields.io/github/release/BassT23/Proxmox.svg)](https://github.com/BassT23/Proxmox/releases/)
[![GitHub stars](https://img.shields.io/github/stars/BassT23/Proxmox.svg)](https://github.com/BassT23/Proxmox/stargazers)
[![downloads](https://img.shields.io/github/downloads/BassT23/Proxmox/total.svg)](https://github.com/BassT23/Proxmox/releases)
[![Discord](https://img.shields.io/discord/1149671790864506882)](https://discord.gg/nVpUg6BKn8)

Proxmox® is a registered trademark of Proxmox Server Solutions GmbH.

Ultimate Updater is an independent project and is not an official program
from Proxmox Server Solutions GmbH.

</div>

> This software is distributed in the hope that it will be useful, but
> **WITHOUT ANY WARRANTY**. See the [GNU General Public License](LICENSE) for
> more details. You are responsible for validating the configuration and
> maintaining suitable backups before using it on important systems.

<div align="center">

**IN CASE OF EMERGENCY, I HOPE YOU HAVE BACKUPS FROM YOUR MACHINES!**

**YOU HAVE BEEN WARNED!**

</div>

Central, safety-conscious updates and checks for Proxmox hosts, LXC
containers, VMs, and selected external systems.

**Ultimate Updater helps you update everything from one place — without giving up control.**

Automation is supported, but control stays with you.

## Roadmap

### 5.1.3

Stable release focused on stability, correctness, and hardening across the
existing 5.1 Web UI generation.

### 5.2

5.2 Beta 5 is published for validation. Beta 6 preparation is in progress on
`develop`; its [draft release notes](RELEASE_NOTES_5.2-beta.6.md) are not a
published release or a stable-release recommendation. The 5.2 line extends
the 5.1 stability work with broader system support, safer remote execution,
and continued Web UI evolution. Beta 5's known installed-cluster acceptance
limits remain documented in the [Beta 5 release notes](RELEASE_NOTES_5.2.md).

- Optional Web UI service management, Modern and Classic themes, scoped target
  selection, and a permissioned integration API.
- Windows Update Agent checks and opt-in updates through the documented SSH
  and QEMU Guest Agent paths; full central product-path acceptance remains
  subject to the limitations in the [Windows guide](docs/windows.md).
- External APT/DNF checks and updates, package-manager improvements, and
  provider-neutral notifications.
- Target-bound package baselines, remote status handback, Proxmox task
  synchronization, guest lifecycle verification, and explicit backup
  authorization.

## What it does

Ultimate Updater is installed once on a Proxmox cluster and gives you one
place to check and update hosts, LXC containers, VMs, and configured external
systems. It supports interactive and headless operation, persistent jobs,
status reporting, notifications, snapshots/backups, filters, and a central
Web UI.

Key features include:

- A central cluster-aware CLI and Web UI.
- An optional Web UI service; CLI, scheduler, and job execution do not require
  the Web UI service to be enabled.
- Read-only checks separated from mutating updates.
- APT, DNF/YUM, Pacman, APK, Windows, and FreeBSD/pfSense paths according to
  the current support matrix.
- VM access through QEMU Guest Agent or SSH, with lifecycle restoration.
- Persistent server-side jobs that continue after a browser or SSH session
  disconnects.
- Interactive Web terminal support for supported update jobs and read-only
  live output for Checks and other non-interactive jobs.
- Scheduler support for weekdays and selected month days, plus job-scoped
  notification controls.
- Optional Web UI-managed target selection with independent Check/Update
  tri-state rules; legacy Proxmox tag selection remains the default.
- Separate normal/security counts where classification is supported; other
  systems show a total count.
- Snapshot and backup safety controls, filters, notifications, and logs.

## Getting started

Start with these three guides:

1. [Install Ultimate Updater](docs/installation.md)
2. Review [configuration and safety settings](docs/configuration.md).
3. Learn the difference between [checks and updates](docs/checks-and-updates.md).

For Windows VMs, read the [Windows preparation and troubleshooting guide](docs/windows.md)
before enabling an update path.

Then use the [Web UI](docs/web-ui.md) to review the inventory and run a check
before deliberately starting an update.

## Web UI

The authenticated Web UI is served by `ultimate-updater-web.service` on port
8765, preferably over HTTPS. `WEB_UI_ENABLED=false` opts out of installer
service management without disabling the CLI or update engine. The UI provides
the dashboard, target details, checks, updates, settings, Internal SSH
management, persistent jobs/logs, and version/build information. See
[Web UI](docs/web-ui.md).

External read-only integrations can use the separately disabled-by-default
[integration API v1](docs/api-v1.md).

![Ultimate Updater Web UI dashboard](docs/images/web-ui/dashboard.png)

> Web UI dashboard from a dedicated test environment. More views are shown in
> the [Web UI guide](docs/web-ui.md).

## Supported systems

Proxmox hosts and Linux LXC/VM guests are the primary supported paths. APT
systems provide a normal/security split. `pkg` (FreeBSD/pfSense), Pacman, APK,
DNF/YUM, and Windows use total-only update presentation where a reliable
security split is not available. Windows updates are opt-in and remain subject
to the transport and acceptance limitations in the [Windows guide](docs/windows.md).

External Linux systems can be configured over SSH. Read the complete matrix
and limitations in [Supported systems](docs/supported-systems.md) and
[External systems](docs/external-systems.md).

## Safety essentials

- Check and Update are separate operations. A check is read-only as far as
  technically possible and never reboots a VM.
- A check may temporarily start or resume a stopped/paused guest when enabled,
  then restores its original lifecycle state, including after errors.
- `REBOOT_IF_NEEDED` applies to the update path only.
- Snapshots and backups are independent. Only `BACKUP=true` authorizes a
  backup; `BACKUP=false` is an absolute prohibition. The retired
  `BACKUP_LXC_MP` setting cannot authorize one. Optional-protection failures
  never override guest lifecycle safety.
- A reboot-required indicator is based on the last valid check. Run another
  check after reboot to refresh that status.
- Jobs run server-side and retain their status/log after the client disconnects.
- Do not expose the action-enabled Web UI to an untrusted network.

## Documentation

- [Installation](docs/installation.md)
- [Configuration](docs/configuration.md)
- [Checks and updates](docs/checks-and-updates.md)
- [Cluster operation](docs/cluster.md)
- [Web UI](docs/web-ui.md)
- [Integration API v1](docs/api-v1.md)
- [SSH and VM access](docs/ssh.md)
- [External systems](docs/external-systems.md)
- [Backup and snapshots](docs/backup-and-snapshots.md)
- [Notifications](docs/notifications.md)
- [Supported systems](docs/supported-systems.md)
- [Troubleshooting](docs/troubleshooting.md)
- [Upgrading](docs/upgrading.md)
- [Advanced operation](docs/advanced.md)
- [Acknowledgments](docs/acknowledgments.md)

Additional project documents: [Testing](TESTING.md), [5.2 Beta 6 draft release notes](RELEASE_NOTES_5.2-beta.6.md), [published 5.2 Beta 5 release notes](RELEASE_NOTES_5.2.md), [5.2 upgrade notes](UPGRADE_NOTES_5.2.md), [5.1 release notes](RELEASE_NOTES_5.1.md), [5.1 upgrade notes](UPGRADE_NOTES_5.1.md), [security policy](SECURITY.md), and [code of conduct](CODE_OF_CONDUCT.md).

## Q&A

[Discussion](https://github.com/BassT23/Proxmox/discussions/60)

## Support

Report reproducible bugs through [GitHub Issues](https://github.com/BassT23/Proxmox/issues) or join the [Discord](https://discord.gg/nVpUg6BKn8). Keep secrets, private keys, and production credentials out of reports.

[![Support Ultimate Updater on Ko-fi](https://user-images.githubusercontent.com/30832786/227482640-e7800e89-32a6-44fc-ad3b-43eef5cdc4d4.png)](https://ko-fi.com/basst)

## Contributors

<table>
  <tbody>
    <tr>
      <td align="center" valign="top" width="14.28%"><a href="https://github.com/BassT23"><img src="https://avatars.githubusercontent.com/u/30832786?v=4?s=100" width="100px;" alt="BassT23"/><br /><sub><b>BassT23</b></sub></a><br /><a href="https://github.com/BassT23/Proxmox/commits?author=BassT23" title="Code">💻</a> <a href="#maintenance-BassT23" title="Maintenance">🚧</a></td>
      <td align="center" valign="top" width="14.28%"><a href="https://github.com/Gauvino"><img src="https://avatars.githubusercontent.com/u/68083474?v=4?s=100" width="100px;" alt="Gauvino"/><br /><sub><b>Gauvino</b></sub></a><br /><a href="https://github.com/BassT23/Proxmox/commits?author=Gauvino" title="Code">💻</a> <a href="#translation-Gauvino" title="Documentation">📖</a></td>
      <td align="center" valign="top" width="14.28%"><a href="https://github.com/elbim"><img src="https://avatars.githubusercontent.com/u/28606318?v=4?s=100" width="100px;" alt="elbim"/><br /><sub><b>elbim</b></sub></a><br /><a href="https://github.com/BassT23/Proxmox/commits?author=elbim" title="Code">💻</a> <a href="#translation-elbim" title="Documentation">📖</a></td>
    </tr>
  </tbody>
</table>

Ultimate Updater is free software under the GNU General Public License. See
the [LICENSE](LICENSE) and [SECURITY.md](SECURITY.md) for project policies.

<div align="center">

**AI-assisted development:** OpenAI ChatGPT & Codex are used for code review,
debugging, test planning, documentation, and release preparation. Changes are
reviewed and validated before inclusion in a release.

</div>
