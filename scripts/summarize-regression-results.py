#!/usr/bin/env python3
"""Validate the manifest runner report and write a GitHub Actions job summary."""

from __future__ import annotations

import html
import json
import os
import sys
from pathlib import Path
from typing import Any


STATUSES = ("PASS", "FAIL", "TIMEOUT", "ERROR", "SKIP")
POWERSHELL_TEST = "tests/test-powershell-syntax-safety.sh"
POWERSHELL_PASS = "PowerShell worker parser test: PASS"
POWERSHELL_SKIP = "PowerShell worker parser test: SKIP"


def escaped(value: object) -> str:
    return html.escape(str(value), quote=True).replace("|", "\\|").replace("`", "\\`")


def write_lines(output: Path, lines: list[str]) -> None:
    output.write_text("\n".join(lines) + "\n", encoding="utf-8")


def failure(output: Path, message: str) -> int:
    write_lines(output, ["## Regression Tests", "", f"JSON test report: **INVALID / INCOMPLETE** — {escaped(message)}"])
    print(message, file=sys.stderr)
    return 1


def summarize(report_path: Path, output_path: Path) -> int:
    if not report_path.is_file():
        return failure(output_path, "required JSON test report is missing")
    try:
        report: Any = json.loads(report_path.read_text(encoding="utf-8"))
        counts = report["counts"]
        tests = report["tests"]
        selected = report["selected_tests"]
        executed = report["executed_tests"]
        runtime = report["total_runtime_seconds"]
        if not isinstance(counts, dict) or any(type(counts.get(status)) is not int for status in STATUSES):
            raise ValueError("test status counts are incomplete")
        if not isinstance(tests, list) or type(selected) is not int or type(executed) is not int:
            raise ValueError("test list or selected/executed counts are invalid")
        if not isinstance(runtime, (int, float)) or isinstance(runtime, bool) or runtime < 0:
            raise ValueError("total test runtime is invalid")
        if selected != len(tests) or sum(counts[status] for status in STATUSES) != selected:
            raise ValueError("JSON report test totals are inconsistent")
        if any(not isinstance(item, dict) or not isinstance(item.get("name"), str) for item in tests):
            raise ValueError("JSON report contains a malformed test result")
    except (OSError, UnicodeError, json.JSONDecodeError, KeyError, TypeError, ValueError) as error:
        return failure(output_path, f"invalid required JSON test report: {error}")

    powershell = next((item for item in tests if item["name"] == POWERSHELL_TEST), None)
    powershell_stdout = powershell.get("stdout", "") if powershell else ""
    powershell_passed = bool(
        powershell
        and powershell.get("status") == "PASS"
        and isinstance(powershell_stdout, str)
        and POWERSHELL_PASS in powershell_stdout
        and POWERSHELL_SKIP not in powershell_stdout
    )
    powershell_status = "PASS (real parser output observed)" if powershell_passed else "FAIL (missing, failed, or skipped)"
    bad_tests = [item for item in tests if item.get("status") != "PASS"]
    if executed != selected:
        bad_tests.append({"name": "manifest-selected test execution", "status": "INCOMPLETE", "reason": "not every selected test started"})
    if not powershell_passed:
        bad_tests.append({"name": "PowerShell parser subtest", "status": "FAIL", "reason": powershell_status})

    lines = [
        "## Regression Tests",
        "",
        f"- Selected: **{selected}**",
        f"- Executed: **{executed}**",
        f"- PASS: **{counts['PASS']}**",
        f"- FAIL: **{counts['FAIL']}**",
        f"- TIMEOUT: **{counts['TIMEOUT']}**",
        f"- ERROR: **{counts['ERROR']}**",
        f"- SKIP: **{counts['SKIP']}**",
        f"- Runtime: **{runtime:.3f}s**",
        f"- PowerShell parser: **{powershell_status}**",
    ]
    if bad_tests:
        lines.extend(["", "### Failed or incomplete checks", ""])
        for item in bad_tests:
            detail = ""
            if item.get("exit_code") is not None:
                detail += f"; exit {item['exit_code']}"
            if item.get("reason"):
                detail += f"; {item['reason']}"
            lines.append(f"- `{escaped(item['name'])}` — {escaped(item.get('status', 'ERROR'))}{escaped(detail)}")
    write_lines(output_path, lines)

    if bad_tests or any(counts[status] for status in ("FAIL", "TIMEOUT", "ERROR", "SKIP")):
        print("regression summary contains a failure, skip, incomplete test, or missing PowerShell parser result", file=sys.stderr)
        return 1
    return 0


def main(argv: list[str] | None = None) -> int:
    args = sys.argv[1:] if argv is None else argv
    if len(args) != 1:
        print("usage: summarize-regression-results.py REPORT.json", file=sys.stderr)
        return 2
    output_value = os.environ.get("GITHUB_STEP_SUMMARY")
    if not output_value:
        print("GITHUB_STEP_SUMMARY is required", file=sys.stderr)
        return 2
    return summarize(Path(args[0]), Path(output_value))


if __name__ == "__main__":
    raise SystemExit(main())
