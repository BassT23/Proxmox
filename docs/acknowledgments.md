# Acknowledgments

## API-1

X1pheR — original token-authenticated read-only status summary implementation,
machine-token ownership hardening, and authentication-isolation regression
tests in [PR #362](https://github.com/BassT23/Proxmox/pull/362).

The implementation was reviewed and adapted for the versioned API v1 contract,
hashed multi-token management, scoped status/job/version endpoints, and the
current develop WebUI architecture.

## HTML email formatting

Negalein — original HTML email formatting contribution to preserve notification
line breaks in Microsoft Outlook, adapted for the current status-model mail
paths and extended with whitespace preservation, UTF-8 handling, HTML escaping,
and mail-header validation. Source: [Ultimate Updater ioBroker forum thread](https://forum.iobroker.net/topic/62489/proxmox-updater-host-lxc-vm-auch-iobroker-pihole-etc).

## Scheduled-check lifecycle safety

X1pheR — original scheduled-check lifecycle-safety implementation and
regression coverage in [PR #368](https://github.com/BassT23/Proxmox/pull/368),
preserved in the develop history and extended here with explicit per-schedule
read-only/normal modes, legacy-unit migration, and remote-context propagation.

## 5.2 beta contributions

BadFlo — contributions incorporated for optional Web UI service management
and the opt-in Debian/Ubuntu VM `dist-upgrade` setting in [PR #415](https://github.com/BassT23/Proxmox/pull/415)
and [PR #417](https://github.com/BassT23/Proxmox/pull/417). These changes
retain the existing CLI and update safety boundaries.

## 5.2 Beta 6 reliability reports

bwernli — detailed reports and reproducible diagnostics for remote guest
task-guard reconciliation and related result-handling cases in [issue #427](https://github.com/BassT23/Proxmox/issues/427).
