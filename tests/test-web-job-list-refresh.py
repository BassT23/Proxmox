#!/usr/bin/env python3
"""The WebUI exposes terminal states and remote status-import progress."""

from pathlib import Path
from types import SimpleNamespace
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).parents[1] / "web-ui"))
import server  # noqa: E402


UNIT = "ultimate-updater-update-host-20261205-154055-034389016-3727462"
ROW = "\t".join((UNIT, "host", "interrupted", "2026-01-01T00:00:00Z",
                   "2026-12-06T00:00:00Z", "143", "update", "", "webui", "false", "false"))


class Handler:
    def __init__(self, runner):
        self.server = SimpleNamespace(job_runner=runner, jobs_dir=runner.parent / "jobs")
        self.calls = []

    def run_command(self, args, timeout=300, extra_env=None, encoding=None):
        self.calls.append((args, timeout))
        return SimpleNamespace(returncode=0, stdout=self.output, stderr="")

    def remote_status_refresh_state(self, unit):
        return server.StatusHandler.remote_status_refresh_state(self, unit)


with tempfile.TemporaryDirectory(prefix="uu-web-job-list-") as temporary:
    runner = Path(temporary) / "job-runner.sh"
    runner.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
    runner.chmod(0o755)
    handler = Handler(runner)
    handler.output = ROW + "\n"
    rows = server.StatusHandler.jobs(handler, reconcile=False)

    assert handler.calls == [([str(runner), "list", "--cached"], 5)]
    assert len(rows) == 1
    assert rows[0]["unit"] == UNIT
    assert rows[0]["state"] == "interrupted"
    assert rows[0]["exit_code"] == 143
    assert sum(row["state"] == "running" for row in rows) == 0

    # Cached job reads expose local reconciliation progress without an SSH
    # round-trip, including when a remote job is already terminal on first
    # observation by the browser.
    remote_unit = "ultimate-updater-update-host-node2-fixture"
    remote_reference = runner.parent / "jobs" / "remote" / f"{remote_unit}.ref"
    remote_reference.parent.mkdir(parents=True)
    remote_reference.write_text(
        f"unit={remote_unit}\nstatus_refresh=pending\n", encoding="utf-8"
    )
    handler.output = "\t".join((remote_unit, "host:node2", "completed",
                                  "2026-12-06T07:36:42Z", "2026-12-06T07:42:00Z",
                                  "0", "update", "node2", "", "false", "false")) + "\n"
    rows = server.StatusHandler.jobs(handler, reconcile=False)
    assert rows[0]["state"] == "completed"
    assert rows[0]["remote"] is True
    assert rows[0]["status_refresh"] == "pending"

    remote_reference.write_text(
        f"unit={remote_unit}\nstatus_refresh=done\n", encoding="utf-8"
    )
    rows = server.StatusHandler.jobs(handler, reconcile=False)
    assert rows[0]["status_refresh"] == "done"

    remote_reference.write_text(
        f"unit={remote_unit}\nstatus_refresh=retired\nstatus_refresh_reason=workspace_missing\n",
        encoding="utf-8",
    )
    rows = server.StatusHandler.jobs(handler, reconcile=False)
    assert rows[0]["status_refresh"] == "retired"

    remote_reference.unlink()
    remote_reference.symlink_to(runner.parent / "outside.ref")
    rows = server.StatusHandler.jobs(handler, reconcile=False)
    assert rows[0]["status_refresh"] is None

print("web job-list terminal-state tests: PASS")
