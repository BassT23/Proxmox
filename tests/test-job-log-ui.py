#!/usr/bin/env python3
"""Static regression checks for bounded live logs and full-log downloads."""

from pathlib import Path

root = Path(__file__).parents[1]
source = (root / "web-ui" / "server.py").read_text(encoding="utf-8")
runner = (root / "job-runner.sh").read_text(encoding="utf-8")

assert "/api/jobs/${encodeURIComponent(unit)}/download" in source
assert "Content-Disposition" in source
assert "JOB_RE.fullmatch(unit)" in source
assert '"journalctl", "-u", unit, "--no-pager", "-o", "cat"' in source
assert '"Full log is no longer available."' in source
assert "remote-log-full" in source
assert "filter_proxmox_task_output" in source
assert "debug=self.debug_logging_enabled()" in source
assert 'self.send_sse("filtered", "", cursor)' in source
assert "UPDATE_NOT_REGISTERED" in source
assert "registered = self.job_record(job_unit)" in source
assert "journalctl -u %q --no-pager -o cat" in runner
assert "logAutoFollow" in source
assert "dataset.scrollAttached==='true'" in source
assert "createLogLatest" in source
assert "createLogActions" in source
assert "node.insertAdjacentElement('beforebegin',actions)" in source
assert "node.insertAdjacentElement('afterend',actions)" not in source
assert "data-log-latest" not in source
assert "item.querySelector('.log-actions')?.remove()" in source
assert "item.innerHTML=`<code></code><span></span><span class=\"pill\"></span><button data-job=" in source
assert "download.dataset.downloadJob=unit" in source
assert "logScrollTop" in source
assert 'text/plain; charset=utf-8' in source
assert 'strip_ansi(output).encode("utf-8")' in source
assert 'encoding="utf-8"' in source
assert 'errors="replace"' in source
assert ".job > button[data-job], .job .job-download, .job .log-latest" in source
assert ".job .log-actions { grid-column:5" in source
assert ".job .log { grid-column:1 / -1" in source
assert ".job > button[data-job] { grid-column:2; grid-row:3; width:auto }" in source
assert "job?.type==='update'&&job.state==='completed'&&job.exit_code===10?'Up to date'" in source

print("job log UI/download tests: PASS")
