#!/usr/bin/env python3
"""Local job maintenance is bounded, single-flight and rate-limited."""

import importlib.util
from pathlib import Path
import tempfile
import threading
import time
from types import SimpleNamespace

ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("ultimate_updater_web_maintenance", ROOT / "web-ui" / "server.py")
web = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(web)


class Handler:
    def __init__(self, server):
        self.server = server

    schedule_local_job_maintenance = web.StatusHandler.schedule_local_job_maintenance


with tempfile.TemporaryDirectory(prefix="uu-job-maintenance-") as temporary:
    root = Path(temporary)
    jobs = root / "jobs"
    jobs.mkdir()
    output = root / "maintenance.log"
    runner = root / "job-runner.sh"
    runner.write_text(
        "#!/bin/sh\n"
        "printf '%s|%s\\n' \"$1\" \"$UU_SKIP_REMOTE_REF_CLEANUP\" >> \"$UU_FIXTURE_LOG\"\n"
        "sleep 0.15\n",
        encoding="utf-8",
    )
    runner.chmod(0o750)
    lock = threading.Lock()
    fake_server = SimpleNamespace(
        job_runner=runner,
        jobs_dir=jobs,
        local_job_maintenance_lock=lock,
        local_job_maintenance_last_started=0.0,
        local_job_maintenance_interval_seconds=60,
    )
    handler = Handler(fake_server)
    old_value = web.os.environ.get("UU_FIXTURE_LOG")
    web.os.environ["UU_FIXTURE_LOG"] = str(output)
    try:
        handler.schedule_local_job_maintenance()
        handler.schedule_local_job_maintenance()
        deadline = time.monotonic() + 3
        while time.monotonic() < deadline and lock.locked():
            time.sleep(0.01)
        assert output.read_text(encoding="utf-8").splitlines() == ["maintain-local-jobs|true"]

        # A completed run is still inside the throttle window; polling cannot
        # spawn another maintenance process on every HTTP request.
        handler.schedule_local_job_maintenance()
        time.sleep(0.05)
        assert output.read_text(encoding="utf-8").splitlines() == ["maintain-local-jobs|true"]
    finally:
        if old_value is None:
            web.os.environ.pop("UU_FIXTURE_LOG", None)
        else:
            web.os.environ["UU_FIXTURE_LOG"] = old_value

print("web job maintenance scheduling tests: PASS")
