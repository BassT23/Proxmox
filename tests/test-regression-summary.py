#!/usr/bin/env python3
"""Exercise the CI summary's success, failure, missing-report, and PowerShell gates."""

from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
SUMMARY_SCRIPT = ROOT / "scripts/summarize-regression-results.py"


def report_payload(*, fail: bool = False, powershell_output: str = "PowerShell worker parser test: PASS\n") -> dict[str, object]:
    tests: list[dict[str, object]] = [
        {"name": "tests/test-unit.py", "status": "PASS", "exit_code": 0, "reason": None, "stdout": "", "stderr": "", "started": True},
        {"name": "tests/test-powershell-syntax-safety.sh", "status": "PASS", "exit_code": 0, "reason": None, "stdout": powershell_output, "stderr": "", "started": True},
    ]
    counts = {"PASS": 2, "FAIL": 0, "TIMEOUT": 0, "ERROR": 0, "SKIP": 0}
    if fail:
        tests[0] = {"name": "tests/test-unit.py", "status": "FAIL", "exit_code": 9, "reason": None, "stdout": "", "stderr": "expected fixture failure", "started": True}
        counts["PASS"] = 1
        counts["FAIL"] = 1
    return {"selected_tests": 2, "executed_tests": 2, "counts": counts, "total_runtime_seconds": 1.25, "tests": tests}


def run_case(report: dict[str, object] | None, *, raw: str | None = None) -> tuple[subprocess.CompletedProcess[str], str]:
    with tempfile.TemporaryDirectory(prefix="uu-regression-summary-") as temporary:
        root = Path(temporary)
        report_path = root / "report.json"
        summary_path = root / "summary.md"
        if raw is not None:
            report_path.write_text(raw, encoding="utf-8")
        elif report is not None:
            report_path.write_text(json.dumps(report), encoding="utf-8")
        env = os.environ.copy()
        env["GITHUB_STEP_SUMMARY"] = str(summary_path)
        result = subprocess.run(
            [sys.executable, str(SUMMARY_SCRIPT), str(report_path)],
            check=False, capture_output=True, text=True, env=env,
        )
        summary = summary_path.read_text(encoding="utf-8") if summary_path.exists() else ""
        return result, summary


passed, pass_summary = run_case(report_payload())
assert passed.returncode == 0, passed.stderr
assert "Selected: **2**" in pass_summary and "Runtime: **1.250s**" in pass_summary
assert "PowerShell parser: **PASS (real parser output observed)**" in pass_summary

failed, failed_summary = run_case(report_payload(fail=True))
assert failed.returncode == 1, "summary converted a failing runner report to success"
assert "tests/test-unit.py" in failed_summary and "FAIL" in failed_summary

skipped_powershell, skipped_summary = run_case(
    report_payload(powershell_output="PowerShell worker parser test: SKIP (pwsh unavailable)\n")
)
assert skipped_powershell.returncode == 1, "skipped PowerShell parser counted as a complete CI pass"
assert "PowerShell parser: **FAIL" in skipped_summary

missing, missing_summary = run_case(None)
assert missing.returncode == 1 and "required JSON test report is missing" in missing_summary

invalid, invalid_summary = run_case(None, raw="{invalid JSON")
assert invalid.returncode == 1 and "INVALID / INCOMPLETE" in invalid_summary

print("CI regression summary success/failure and PowerShell gates: PASS")
