#!/usr/bin/env bash
# Source-only verification adapted from X1/X1pheR's Issue #375 / PR #376.
# This entrypoint is intentionally specific to Ultimate Updater's test layout.
set -euo pipefail

ROOT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
cd "$ROOT_DIR"

export PYTHONDONTWRITEBYTECODE=1
export UU_SOURCE_VERIFY=1

python3 - web-ui/server.py <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
compile(path.read_bytes(), str(path), "exec")
PY

for source in install.sh update.sh status-model.sh job-runner.sh check-updates.sh; do
  [[ -f "$source" ]] || { printf 'Required shell entrypoint missing: %s\n' "$source" >&2; exit 1; }
  bash -n "$source"
done

python3 scripts/validate-test-manifest.py

python_count=0
for test in tests/test-*.py; do
  [[ -f "$test" ]] || { printf 'Required Python test missing: %s\n' "$test" >&2; exit 1; }
  python3 "$test"
  python_count=$((python_count + 1))
done

# Explicit source-only shell allowlist. Live-cluster, deployment, and
# destructive integration fixtures are deliberately not selected here.
shell_tests=(
  tests/test-source-verify-entrypoint.sh
  tests/test-native-staged-source.sh
  tests/test-installer-archive-layout.sh
  tests/test-installer-bootstrap.sh
  tests/test-installer-header-exit.sh
  tests/test-installer-terminal-ux.sh
  tests/test-installer-scheduled-cron.sh
  tests/test-http-download-safety.sh
  tests/test-external-release-pin.sh
  tests/test-remote-handoff-self-update.sh
  tests/test-ui-remote-host-update-self-update.sh
  tests/test-branch-selection.sh
  tests/test-tag-filter-version-fetch.sh
  tests/test-target-selection.sh
  tests/test-config-merge.sh
  tests/test-initial-inventory-readonly.sh
  tests/test-initial-inventory-guest-preflight.sh
  tests/test-pct-preflight-shell.sh
  tests/test-connectivity-diagnostics.sh
  tests/test-connectivity-retry.sh
  tests/test-check-internet-scope.sh
  tests/test-internet-retry.sh
  tests/test-update-guest-internet-retry.sh
  tests/test-update-guest-internet-ssh-quoting.sh
  tests/test-dpkg-repair-ssh-quoting.sh
  tests/test-vm-dist-upgrade-option.sh
  tests/test-vm-baseline-after-apt-update.sh
  tests/test-product-version-identity.sh
  tests/test-mail-renderer.sh
  tests/test-notification-ansi-boundary.sh
  tests/test-html-mail.sh
  tests/test-apprise-notifications.sh
  tests/test-cli-color-mode.sh
  tests/test-scheduled-success-heartbeat.sh
  tests/test-check-only-finalization.sh
  tests/test-check-warning-status.sh
  tests/test-guest-lifecycle-probe.sh
  tests/test-vm-lifecycle-transport-classification.sh
  tests/test-lifecycle-error-classification.sh
  tests/test-vm-lifecycle-probe-quoting.sh
  tests/test-guest-startup-readiness.sh
  tests/test-check-reconcile-guest-task.sh
  tests/test-qga-osinfo-timeout.sh
  tests/test-remote-check-context.sh
  tests/test-worker-commit-provenance.sh
  tests/test-remote-check-stopped-guest-restore.sh
  tests/test-remote-guest-orphan-reconciliation.sh
  tests/test-remote-target-check-diagnostics.sh
  tests/test-paused-vm-check-lifecycle.sh
  tests/test-guest-check-after-mutation.sh
  tests/test-status-model-lifecycle-error-recovery.sh
  tests/test-post-update-refresh.sh
  tests/test-target-scoped-status-refresh.sh
  tests/test-remote-status-reconciliation.sh
  tests/test-remote-orphaned-refs.sh
  tests/test-remote-ref-durable-locks.sh
  tests/test-remote-status-aggregation.sh
  tests/test-remote-status-finish-process-boundary.sh
  tests/test-individual-remote-node-check-reconciliation.sh
  tests/test-remote-stopped-job.sh
  tests/test-remote-update-start-diagnostics.sh
  tests/test-job-conflict-reconcile.sh
  tests/test-job-runtime-isolation.sh
  tests/test-global-target-error-summary.sh
  tests/test-external-invalidation-diagnostics.sh
  tests/test-snapshot-backup-semantics.sh
  tests/test-proxmox-task-sync.sh
  tests/test-remote-global-task-guard-context.sh
  tests/test-webui-reboot-lifecycle.sh
  tests/test-proxmox-template-safety.sh
  tests/test-guest-owner-reconciliation.sh
  tests/test-post-migration-package-reconciliation.sh
  tests/test-proxmox-output-debug.sh
  tests/test-vm-shared-os-detection.sh
  tests/test-job-runner-log-filter.sh
  tests/test-windows-update-policy.sh
  tests/test-job-list-cache.sh
  tests/test-job-unit-cleanup.sh
  tests/test-global-remote-vm-ssh-staging.sh
  tests/test-apt-check-refresh.sh
  tests/test-apt-lock-timeouts.sh
  tests/test-external-helper.sh
  tests/test-external-apt-readonly.sh
  tests/test-output-ux.sh
  tests/test-node-identity-routing.sh
  tests/test-apt-count-structured.sh
  tests/test-apt-count-zero-install.sh
  tests/test-apt-count-phased-propagation.sh
  tests/test-package-manager-update-baseline.sh
  tests/test-package-manager-error-diagnostics.sh
  tests/test-docker-compose-update.sh
  tests/test-update-apt-baseline-refresh.sh
  tests/test-update-host-pending-baseline.sh
  tests/test-update-host-noop-adopts-operation.sh
  tests/test-cluster-host-reservation.sh
  tests/test-cluster-final-result.sh
  tests/test-cluster-node-handback-reconcile.sh
  tests/test-cluster-host-status-handback.sh
  tests/test-cluster-selected-guest-dispatch.sh
  tests/test-cluster-selected-guest-worker-scope.sh
  tests/test-cluster-empty-selection-job.sh
  tests/test-global-update-partial-results.sh
  tests/test-global-external-result-semantics.sh
  tests/test-external-status-retention.sh
  tests/test-package-mutation-quiescence.sh
  tests/test-cli-post-update-capture-default.sh
  tests/test-welcome-age-from-status.sh
  tests/test-welcome-reboot-required.sh
  tests/test-welcome-none-pending.sh
  tests/test-web-ui-enabled.sh
  tests/test-web-ui-port.sh
  tests/test-lxc-lifecycle.sh
  tests/test-global-update-result-preservation.sh
  tests/test-update-invalidation-fail-closed.sh
  tests/test-status-import-error-invalidation.sh
  tests/test-legacy-status-invalidation.sh
  tests/test-update-log-cleanup.sh
  tests/test-remote-positive-mutation.sh
  tests/test-remote-target-identity-handoff.sh
  tests/test-remote-vm-result-identity.sh
  tests/test-single-target-vmid-validation.sh
  tests/test-single-target-remote-handoff.sh
  tests/test-remote-ref-retention.sh
  tests/test-update-noop-capability.sh
  tests/test-node-update-scope.sh
  tests/test-cluster-update-node-selection.sh
  tests/test-update-summary-pending-before.sh
  tests/test-status-writer-concurrency.sh
)

shell_count=0
for test in "${shell_tests[@]}"; do
  [[ -f "$test" ]] || { printf 'Required source-only fixture missing: %s\n' "$test" >&2; exit 1; }
  bash "$test"
  shell_count=$((shell_count + 1))
done

printf 'Ultimate Updater source-only verification PASS: %s Python tests and %s shell fixtures.\n' \
  "$python_count" "$shell_count"
