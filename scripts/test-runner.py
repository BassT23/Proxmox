#!/usr/bin/env python3
"""Run explicitly selected, CI-eligible tests from tests/manifest.json."""

from __future__ import annotations

import argparse
import importlib.util
import json
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from typing import Any, TextIO


ROOT = Path(__file__).resolve().parents[1]
ALLOWED_GROUPS = {"verify-python", "verify-shell"}
RESULTS = ("PASS", "FAIL", "TIMEOUT", "ERROR", "SKIP")
EXECUTED_RESULTS = {"PASS", "FAIL", "TIMEOUT"}


class RunnerError(Exception):
    """A manifest or invocation error that must fail the verification run."""


def load_validator():
    validator_path = Path(__file__).resolve().with_name("validate-test-manifest.py")
    spec = importlib.util.spec_from_file_location("uu_test_manifest_validator", validator_path)
    if spec is None or spec.loader is None:
        raise RunnerError(f"cannot load manifest validator: {validator_path}")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def load_manifest(root: Path, manifest_path: Path) -> dict[str, Any]:
    try:
        payload = json.loads(manifest_path.read_text(encoding="utf-8"))
    except (OSError, UnicodeError, json.JSONDecodeError) as error:
        raise RunnerError(f"manifest unreadable: {error}") from error
    errors = load_validator().validate_manifest_data(root, payload)
    if errors:
        raise RunnerError("manifest validation failed: " + "; ".join(errors))
    return payload


def checked_groups(groups: list[str]) -> list[str]:
    if not groups:
        raise RunnerError("at least one explicit --group is required")
    requested = list(dict.fromkeys(groups))
    rejected = [group for group in requested if group not in ALLOWED_GROUPS]
    if rejected:
        raise RunnerError("automatic execution is prohibited for group(s): " + ", ".join(rejected))
    return requested


def select_entries(payload: dict[str, Any], groups: list[str]) -> list[dict[str, Any]]:
    requested = checked_groups(groups)
    selected: list[dict[str, Any]] = []
    for group in requested:
        group_entries = [entry for entry in payload["entries"] if entry["execution_group"] == group]
        group_entries.sort(key=lambda entry: (entry["execution_order"], entry["path"]))
        if not group_entries:
            raise RunnerError(f"selected group has no tests: {group}")
        selected.extend(group_entries)
    return selected


def _result(
    entry: dict[str, Any], status: str, started_at: float, *,
    started: bool = False, exit_code: int | None = None,
    reason: str | None = None, stdout: str = "", stderr: str = "",
) -> dict[str, Any]:
    return {
        "name": entry.get("path", "<unknown>"),
        "status": status,
        "elapsed_seconds": round(time.monotonic() - started_at, 6),
        "started": started,
        "exit_code": exit_code,
        "reason": reason,
        "stdout": stdout,
        "stderr": stderr,
    }


def _owned_process_group_signal(process: subprocess.Popen[bytes], signum: int) -> None:
    process_group = process.pid
    if process_group <= 1 or process_group == os.getpgrp():
        raise RunnerError("refusing to signal a process group not uniquely owned by the test runner")
    try:
        os.killpg(process_group, signum)
    except ProcessLookupError:
        return


def stop_owned_process_group(process: subprocess.Popen[bytes], grace_seconds: float = 0.2) -> str | None:
    """Stop only the new-session process group created for this test."""
    try:
        _owned_process_group_signal(process, signal.SIGTERM)
        time.sleep(grace_seconds)
        _owned_process_group_signal(process, 0)
        _owned_process_group_signal(process, signal.SIGKILL)
        process.wait(timeout=2)
        return None
    except ProcessLookupError:
        try:
            process.wait(timeout=2)
            return None
        except subprocess.TimeoutExpired:
            return "owned test process did not exit after its process group was signalled"
    except (OSError, RunnerError, subprocess.TimeoutExpired) as error:
        return f"timeout cleanup failed for the owned test process group: {error}"


def execute_entry(
    entry: dict[str, Any], root: Path, *, env: dict[str, str] | None = None,
    output: TextIO | None = None,
) -> dict[str, Any]:
    started_at = time.monotonic()
    if entry.get("skip_reason"):
        return _result(entry, "SKIP", started_at, reason=entry["skip_reason"])

    relative = Path(str(entry.get("path", "")))
    if relative.is_absolute() or ".." in relative.parts:
        return _result(entry, "ERROR", started_at, reason="test path is not a safe repository-relative path")
    root = root.resolve()
    test_path = (root / relative).resolve()
    try:
        test_path.relative_to(root)
    except ValueError:
        return _result(entry, "ERROR", started_at, reason="test path resolves outside the repository")
    if not test_path.is_file():
        return _result(entry, "ERROR", started_at, reason="test file does not exist or is not a regular file")

    dependencies = entry.get("dependencies", [])
    commands = [
        item.removeprefix("command:")
        for item in dependencies
        if isinstance(item, str) and item.startswith("command:")
    ]
    missing = [command for command in commands if shutil.which(command) is None]
    if missing:
        return _result(entry, "ERROR", started_at, reason="missing required command(s): " + ", ".join(missing))

    kind = entry.get("kind")
    if kind == "python-test":
        argv = [sys.executable, str(test_path)]
    elif kind == "shell-test":
        bash = shutil.which("bash")
        if bash is None:
            return _result(entry, "ERROR", started_at, reason="required command is unavailable: bash")
        argv = [bash, str(test_path)]
    else:
        return _result(entry, "ERROR", started_at, reason=f"unsupported executable test kind: {kind}")

    timeout = entry.get("timeout_seconds")
    if type(timeout) is not int or timeout <= 0:
        return _result(entry, "ERROR", started_at, reason="test has no valid individual timeout")
    test_env = dict(os.environ if env is None else env)
    test_env.setdefault("PYTHONDONTWRITEBYTECODE", "1")

    process: subprocess.Popen[bytes] | None = None
    stdout_text = ""
    stderr_text = ""
    timeout_cleanup_error: str | None = None
    status = "ERROR"
    exit_code: int | None = None
    reason: str | None = None
    try:
        with tempfile.TemporaryFile(mode="w+b") as stdout_file, tempfile.TemporaryFile(mode="w+b") as stderr_file:
            try:
                process = subprocess.Popen(
                    argv,
                    cwd=root,
                    env=test_env,
                    stdin=subprocess.DEVNULL,
                    stdout=stdout_file,
                    stderr=stderr_file,
                    close_fds=True,
                    start_new_session=True,
                )
            except OSError as error:
                reason = f"test process could not be initialized: {error}"
            else:
                try:
                    exit_code = process.wait(timeout=timeout)
                    status = "PASS" if exit_code == 0 else "FAIL"
                except subprocess.TimeoutExpired:
                    status = "TIMEOUT"
                    timeout_cleanup_error = stop_owned_process_group(process)
                    exit_code = process.returncode
                    reason = f"exceeded per-test timeout of {timeout} seconds"
                    if timeout_cleanup_error:
                        reason += "; " + timeout_cleanup_error
            stdout_file.seek(0)
            stderr_file.seek(0)
            stdout_text = stdout_file.read().decode("utf-8", errors="replace")
            stderr_text = stderr_file.read().decode("utf-8", errors="replace")
    except OSError as error:
        reason = f"test output capture failed: {error}"

    result = _result(
        entry,
        status,
        started_at,
        started=process is not None,
        exit_code=exit_code,
        reason=reason,
        stdout=stdout_text,
        stderr=stderr_text,
    )
    if output is not None:
        result_line = f"[{result['status']}] {result['name']} ({result['elapsed_seconds']:.3f}s"
        if result["exit_code"] is not None:
            result_line += f", exit {result['exit_code']}"
        output.write(result_line + ")\n")
        if result["reason"]:
            output.write(f"  reason: {result['reason']}\n")
        for label, content in (("stdout", stdout_text), ("stderr", stderr_text)):
            if content:
                output.write(f"--- {label}: {result['name']} ---\n")
                output.write(content)
                if not content.endswith("\n"):
                    output.write("\n")
        output.flush()
    return result


def execute_entries(
    entries: list[dict[str, Any]], root: Path, *, env: dict[str, str] | None = None,
    output: TextIO | None = None,
) -> dict[str, Any]:
    started_at = time.monotonic()
    if output is not None:
        output.write(f"Running {len(entries)} manifest-selected tests.\n")
        output.flush()
    results: list[dict[str, Any]] = []
    for index, entry in enumerate(entries, start=1):
        if output is not None:
            output.write(f"[{index}/{len(entries)}] RUN {entry.get('path', '<unknown>')}\n")
            output.flush()
        results.append(execute_entry(entry, root, env=env, output=output))
    counts = {status: sum(item["status"] == status for item in results) for status in RESULTS}
    summary = {
        "selected_tests": len(entries),
        "executed_tests": sum(item["started"] for item in results),
        "counts": counts,
        "total_runtime_seconds": round(time.monotonic() - started_at, 6),
        "tests": results,
    }
    if output is not None:
        output.write(
            "Summary: selected={selected_tests} executed={executed_tests} "
            "PASS={PASS} FAIL={FAIL} TIMEOUT={TIMEOUT} ERROR={ERROR} SKIP={SKIP} "
            "runtime={total_runtime_seconds:.3f}s\n".format(**summary, **counts)
        )
        output.flush()
    return summary


def summary_exit_code(summary: dict[str, Any]) -> int:
    return 0 if not any(summary["counts"][status] for status in ("FAIL", "TIMEOUT", "ERROR")) else 1


def run_manifest(
    root: Path, manifest_path: Path, groups: list[str], *,
    env: dict[str, str] | None = None, output: TextIO | None = None,
) -> dict[str, Any]:
    payload = load_manifest(root.resolve(), manifest_path.resolve())
    entries = select_entries(payload, groups)
    return execute_entries(entries, root.resolve(), env=env, output=output)


def write_json_report(path: Path, root: Path, summary: dict[str, Any]) -> None:
    report_path = path.resolve()
    project_root = root.resolve()
    try:
        report_path.relative_to(project_root)
    except ValueError:
        pass
    else:
        raise RunnerError("JSON result reports must be written outside the repository")
    if not report_path.parent.is_dir():
        raise RunnerError(f"JSON report parent directory does not exist: {report_path.parent}")
    temporary_path: Path | None = None
    try:
        with tempfile.NamedTemporaryFile(
            mode="w", encoding="utf-8", dir=report_path.parent,
            prefix=f".{report_path.name}.", suffix=".tmp", delete=False,
        ) as stream:
            temporary_path = Path(stream.name)
            json.dump(summary, stream, indent=2, ensure_ascii=False)
            stream.write("\n")
        os.replace(temporary_path, report_path)
    except OSError:
        if temporary_path is not None:
            temporary_path.unlink(missing_ok=True)
        raise


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--group", action="append", required=True, choices=sorted(ALLOWED_GROUPS))
    parser.add_argument("--json-report", type=Path, help="write a machine-readable report outside the repository")
    args = parser.parse_args(argv)
    try:
        summary = run_manifest(ROOT, ROOT / "tests/manifest.json", args.group, output=sys.stdout)
        if args.json_report is not None:
            write_json_report(args.json_report, ROOT, summary)
    except (OSError, RunnerError) as error:
        print(f"Runner ERROR: {error}", file=sys.stderr)
        return 1
    return summary_exit_code(summary)


if __name__ == "__main__":
    raise SystemExit(main())
