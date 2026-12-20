#!/usr/bin/env python3
"""Job-list HTTP failures remain distinct from a genuinely empty history."""

from concurrent.futures import ThreadPoolExecutor
from http import HTTPStatus
import http.client
import importlib.util
import json
from pathlib import Path
import subprocess
import tempfile
import threading
from types import SimpleNamespace
from unittest import TestCase

ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("ultimate_updater_web_jobs", ROOT / "web-ui" / "server.py")
web = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(web)


class Auth:
    configured = True

    @staticmethod
    def session(token):
        return {"user": "fixture", "csrf": "csrf"} if token == "job-list-session" else None


class Handler(web.StatusHandler):
    def run_command(self, args, timeout=300, extra_env=None, encoding=None):
        self.server.calls.append((list(args), timeout))
        outcome = self.server.outcome
        if isinstance(outcome, BaseException):
            raise outcome
        return outcome


def request(port):
    connection = http.client.HTTPConnection("127.0.0.1", port, timeout=3)
    connection.request("GET", "/api/jobs", headers={"Cookie": "UU_SESSION=job-list-session"})
    response = connection.getresponse()
    status = response.status
    payload = json.loads(response.read())
    connection.close()
    return status, payload


with tempfile.TemporaryDirectory(prefix="uu-job-api-availability-") as temporary:
    root = Path(temporary)
    runner = root / "job-runner.sh"
    runner.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
    runner.chmod(0o750)
    jobs_dir = root / "jobs"
    jobs_dir.mkdir()
    httpd = web.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    httpd.job_runner = runner
    httpd.jobs_dir = jobs_dir
    httpd.calls = []
    httpd.outcome = SimpleNamespace(returncode=0, stdout="", stderr="")
    httpd.auth = Auth()
    httpd.tls_enabled = False
    thread = threading.Thread(target=httpd.serve_forever, daemon=True)
    thread.start()
    try:
        status, payload = request(httpd.server_port)
        assert status == HTTPStatus.OK and payload == {"jobs": []}

        # A non-zero runner result is an unavailable API, not an empty list.
        httpd.outcome = SimpleNamespace(returncode=7, stdout="", stderr="secret fixture text")
        status, payload = request(httpd.server_port)
        assert status == HTTPStatus.SERVICE_UNAVAILABLE
        assert payload["error"]["code"] == "JOBS_UNAVAILABLE"
        assert "secret fixture text" not in json.dumps(payload)

        httpd.outcome = subprocess.TimeoutExpired("job-runner", 5)
        status, payload = request(httpd.server_port)
        assert status == HTTPStatus.SERVICE_UNAVAILABLE
        assert payload["error"]["code"] == "JOBS_UNAVAILABLE"

        unit = "ultimate-updater-update-986-fixture"
        httpd.outcome = SimpleNamespace(
            returncode=0,
            stdout=f"{unit}\t986\trunning\t2026-12-20T10:00:00Z\t\t\tupdate\t\twebui\tfalse\tfalse\n",
            stderr="",
        )
        status, payload = request(httpd.server_port)
        assert status == HTTPStatus.OK and payload["jobs"][0]["unit"] == unit

        # Concurrent polling requests are read-only and all return the cached
        # list; they do not depend on a shared cleanup operation.
        with ThreadPoolExecutor(max_workers=8) as pool:
            responses = list(pool.map(lambda _index: request(httpd.server_port), range(16)))
        assert all(code == HTTPStatus.OK and result["jobs"][0]["unit"] == unit
                   for code, result in responses)
        assert all(arguments[1] == 5 for arguments in httpd.calls)

        runner.chmod(0o640)
        status, payload = request(httpd.server_port)
        assert status == HTTPStatus.SERVICE_UNAVAILABLE
        assert payload["error"]["code"] == "JOBS_UNAVAILABLE"
    finally:
        httpd.shutdown()
        httpd.server_close()
        thread.join(timeout=3)

# Structured diagnostics distinguish runner absence, timeout and exit failure;
# log throttling avoids one warning per regular UI poll and never logs stderr.
with web._JOB_LIST_LOG_LOCK:
    web._JOB_LIST_LOG_TIMES.clear()

missing = SimpleNamespace(job_runner=Path("/no/such/job-runner"), jobs_dir=Path("/tmp"))
fake = SimpleNamespace(server=missing)
try:
    web.StatusHandler.jobs(fake, reconcile=False)
except RuntimeError:
    pass
else:
    raise AssertionError("missing runner was accepted")

class CommandHandler:
    def __init__(self, runner_path, outcome):
        self.server = SimpleNamespace(job_runner=runner_path, jobs_dir=jobs_dir)
        self.outcome = outcome

    def run_command(self, *_args, **_kwargs):
        if isinstance(self.outcome, BaseException):
            raise self.outcome
        return self.outcome


with tempfile.TemporaryDirectory(prefix="uu-job-api-diagnostics-") as temporary:
    diag_runner = Path(temporary) / "job-runner.sh"
    diag_runner.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
    diag_runner.chmod(0o750)
    handler = CommandHandler(
        diag_runner, SimpleNamespace(returncode=9, stdout="", stderr="secret-not-logged"),
    )
    with web._JOB_LIST_LOG_LOCK:
        web._JOB_LIST_LOG_TIMES.clear()
    with TestCase().assertLogs(web.JOB_LIST_LOGGER, level="WARNING") as records:
        for _ in range(3):
            try:
                web.StatusHandler.jobs(handler, reconcile=False)
            except RuntimeError:
                pass
    assert len(records.output) == 1
    assert "reason=runner_failed" in records.output[0] and "exit_code=9" in records.output[0]
    assert "secret-not-logged" not in records.output[0]

    handler = CommandHandler(diag_runner, subprocess.TimeoutExpired("job-runner", 5))
    with web._JOB_LIST_LOG_LOCK:
        web._JOB_LIST_LOG_TIMES.clear()
    with TestCase().assertLogs(web.JOB_LIST_LOGGER, level="WARNING") as records:
        try:
            web.StatusHandler.jobs(handler, reconcile=False)
        except RuntimeError:
            pass
    assert len(records.output) == 1
    assert "reason=runner_timeout" in records.output[0]
    assert "timeout_seconds=5" in records.output[0]

print("web job-list availability HTTP tests: PASS")
