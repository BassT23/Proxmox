#!/usr/bin/env python3
"""The WebUI exposes terminal states returned by its cached runner query."""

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
        self.server = SimpleNamespace(job_runner=runner)
        self.calls = []

    def run_command(self, args, timeout=300, extra_env=None, encoding=None):
        self.calls.append((args, timeout))
        return SimpleNamespace(returncode=0, stdout=ROW + "\n", stderr="")


with tempfile.TemporaryDirectory(prefix="uu-web-job-list-") as temporary:
    runner = Path(temporary) / "job-runner.sh"
    runner.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
    runner.chmod(0o755)
    handler = Handler(runner)
    rows = server.StatusHandler.jobs(handler, reconcile=False)

assert handler.calls == [([str(runner), "list", "--cached"], 5)]
assert len(rows) == 1
assert rows[0]["unit"] == UNIT
assert rows[0]["state"] == "interrupted"
assert rows[0]["exit_code"] == 143
assert sum(row["state"] == "running" for row in rows) == 0

print("web job-list terminal-state tests: PASS")
