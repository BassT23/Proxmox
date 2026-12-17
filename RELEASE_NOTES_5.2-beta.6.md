# Ultimate Updater 5.2 Beta 6 — Draft Release Notes

Status: **Unpublished draft for release review.** Beta 6 has not been promoted,
tagged, or released. Beta 5 remains the latest published 5.2 pre-release; the
stable line remains 5.1.3 on `master`.

## Overview

This draft summarizes the 14 commits on `develop` at the start of this review,
after the published `v5.2-beta.5` tag and through
`bf0ad17bc2ee01197ba394b8af949aff36c332d0`. Two later release-preparation
commits contain documentation only and add no product-code changes; they are
not included in this 14-commit content summary. The current range from the
Beta 5 tag is 16 commits including those two documentation-only commits. The
reviewed changes focus on
preserving valid partial results, recovering remote job references safely,
clarifying VM lifecycle and connectivity failures, and making package cleanup
behavior more predictable. They do not change the 5.2 product version or Beta
number.

## Improvements

- Global updates retain verified successful target results when another target
  fails. External-target no-op, skip, unsupported, and failure outcomes are
  distinguished using current run identity and validated result evidence.
- Remote cluster task guards and job references can be reconciled only with
  matching target/node identity, operation provenance, task completion, and
  guest-state evidence. A positively confirmed missing workspace can be
  retired without treating its absent result as success; a scoped fresh check
  may recover package status where the existing safety gates permit it.
- VM lifecycle checks and updates share transport selection and error
  classification. Configured SSH/QGA alternatives are considered only after a
  confirmed transport failure, not to bypass an unsafe or unverified guest
  state or a blocking task guard.
- Connectivity diagnostics distinguish evidence such as a missing probe,
  bounded timeout, SSH/QGA transport failure, and guest-exec failure where the
  execution path can establish that cause. A failed ping is not reported as
  proof that DNS or general Internet access is unavailable. Safe structured
  explanations are exposed through existing status/API and Web UI surfaces;
  raw transport output and credentials are not sent to the browser. The
  existing authenticated action boundaries remain in place.
- Terminal failed updater systemd units are cleared individually only after
  matching persisted result and exit/signal evidence, complete required logs,
  and required journal output are verified. Remote references, job history,
  and retained logs remain separate from unit presence.
- APT upgrades and cleanup phases retain distinct outcomes. A completed
  upgrade still receives a safe post-update status refresh if autoremove or
  autoclean fails, while the target remains failed. APT uses a bounded
  60-second native dpkg-lock wait where supported; index refresh commands have
  a separate 120-second bound. Lock failures are diagnosed without deleting
  locks, terminating foreign processes, or retrying package mutations.

## Bug Fixes

- Fixed remote task-guard context propagation and reconciliation cases found
  while addressing [issue #427](https://github.com/BassT23/Proxmox/issues/427),
  including selected-guest references and verified historical guest guards.
- Fixed POSIX-shell quoting for VM lifecycle probes over SSH, including
  embedded quotes, backslashes, newlines, and percent characters.
- Prevented stale terminal remote references from being reopened by later
  mutations, and prevented historical or unverifiable results from replacing
  newer target results.
- Preserved External status records through Proxmox-only checks and retained
  specific, safe diagnostics for rejected External mutations.

## Configuration Changes

- `DOCKER_CLEANUP` remains enabled by default (`true`), preserving the existing
  default cleanup behavior after successful Compose project updates. Cleanup
  is global to the target, not limited to updated projects: `docker system
  prune -a` may remove stopped containers, unused networks and images, and
  build cache.
- `DOCKER_CLEANUP_VOLUMES` is disabled by default (`false`). When enabled, it
  adds Docker's `--volumes` option to the configured cleanup command; Docker's
  documented behavior may remove unused anonymous volumes, not named volumes.
  See the [Docker system prune reference](https://docs.docker.com/reference/cli/docker/system/prune/).
- Existing installations receive these defaults only for missing settings.
  Explicitly configured values are preserved. Cleanup remains global to the
  Docker target and is gated by the existing `DOCKER_COMPOSE` and
  `DOCKER_CLEANUP` settings.

## Upgrade Notes

- The 5.2 product version and Beta number are unchanged by this source range.
- The configuration merge adds the two Docker cleanup defaults only when
  their keys are absent; explicit values are not overwritten.
- Review the global scope of Docker cleanup before relying on its default.
  Disabling `DOCKER_CLEANUP` leaves Compose updates available but prevents
  pruning. Volume cleanup requires `DOCKER_COMPOSE=true`,
  `DOCKER_CLEANUP=true`, and `DOCKER_CLEANUP_VOLUMES=true`.
- The previously documented `BACKUP_LXC_MP` retirement and explicit
  `BACKUP=true` authorization remain unchanged from Beta 5. These changes do
  not authorize or enable backups.

## Known Limitations

- This review performed no live or installed-cluster operations. Previously
  reported targeted test-cluster acceptances are historical evidence and were
  not repeated for this draft. They do not establish complete acceptance of
  every cluster topology, guest type, transport, or operation mode.
- Broader installed-cluster validation remains outstanding for full and
  selective cluster runs, the supported snapshot/backup combinations,
  `fstrim`, Web UI reboots for both LXC and VM, concurrent independent jobs,
  and task-abort recovery across the end-to-end workflow.
- The Windows guide still records that complete central product-path
  installation acceptance is pending. Windows behavior remains subject to its
  documented transport and servicing requirements.
- Pacman checks use the existing sync database and do not run a standalone
  `pacman -Sy`; available counts can therefore reflect that cache's age.
- External targets do not receive Proxmox `vzdump` backups and still require
  their separately configured verified-backup condition.
- Proxmox may exclude bind/device mount data from snapshots or backups; the
  updater does not make an additional copy of excluded data.

## Testing and Validation

- `bash scripts/verify.sh`: passed on the reviewed develop commit (51 Python
  tests and 117 shell fixtures).
- ShellCheck 0.11.0 with CI severity `warning`: passed.
- Bash syntax, Python syntax (58 tracked Python files), `git diff --check`,
  and repository bytecode-artifact checks: passed.
- GitHub Actions push workflows for the reviewed commit reported success for
  **Linting Shell Scripts** and **Merge Conflict Labeler**. No separate
  combined commit-status entries were reported by the status endpoint.
- Automated fixtures do not replace live acceptance. No production, test
  cluster, package-manager, guest, or Proxmox operation was run for this
  release review.

## Feedback

Please report reproducible issues through
[GitHub Issues](https://github.com/BassT23/Proxmox/issues). Include the
installed version/build identity, target type, relevant redacted logs, and
whether the evidence comes from an automated fixture or an installed system.
Thanks to **bwernli** for the detailed reports and reproducible diagnostics in
[issue #427](https://github.com/BassT23/Proxmox/issues/427).
