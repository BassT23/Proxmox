#!/usr/bin/env python3
"""Negative and positive checks for the manifest-driven test runner."""

from __future__ import annotations

import contextlib
import importlib.util
import io
import json
import os
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from unittest.mock import patch


ROOT = Path(__file__).resolve().parents[1]
RUNNER_PATH = ROOT / "scripts/test-runner.py"
spec = importlib.util.spec_from_file_location("uu_test_runner", RUNNER_PATH)
assert spec is not None and spec.loader is not None
runner = importlib.util.module_from_spec(spec)
spec.loader.exec_module(runner)


def entry(path: str, *, order: int = 0, timeout: int = 2, **overrides) -> dict[str, object]:
    result: dict[str, object] = {
        "path": path,
        "kind": "python-test",
        "classification": "A",
        "component": "runner fixture",
        "purpose": "Exercise the manifest runner using an isolated temporary process.",
        "execution_group": "verify-python",
        "dependencies": ["command:python3"],
        "requires_root": False,
        "network_access": "none",
        "filesystem_effects": "Temporary files confined to the test's TemporaryDirectory.",
        "system_mutation": "none",
        "ci_eligible": True,
        "execution_order": order,
        "timeout_seconds": timeout,
        "known_limitations": [],
    }
    result.update(overrides)
    return result


def resource_entry(path: str = "tests/manifest.json") -> dict[str, object]:
    return {
        "path": path,
        "kind": "manifest",
        "classification": "C",
        "component": "runner fixture",
        "purpose": "Temporary manifest data used by runner regression tests.",
        "execution_group": "resource",
        "dependencies": [],
        "requires_root": False,
        "network_access": "none",
        "filesystem_effects": "Temporary file inside a TemporaryDirectory.",
        "system_mutation": "none",
        "ci_eligible": False,
        "execution_order": None,
        "timeout_seconds": None,
        "known_limitations": [],
    }


def write_project(root: Path, test_entries: list[dict[str, object]], *, declared_groups=None) -> Path:
    tests_dir = root / "tests"
    scripts_dir = root / "scripts"
    tests_dir.mkdir(parents=True, exist_ok=True)
    scripts_dir.mkdir(parents=True, exist_ok=True)
    (scripts_dir / "verify.sh").write_text(
        "python3 scripts/test-runner.py --group verify-python --group verify-shell\n",
        encoding="utf-8",
    )
    entries = [*test_entries, resource_entry()]
    manifest_path = tests_dir / "manifest.json"
    manifest = {
        "manifest_version": 1,
        "classifications": list("ABCDEFGH"),
        "execution_groups": declared_groups or [
            "verify-python", "verify-shell", "manual-live", "resource", "unclassified", "manual-review"
        ],
        "entries": entries,
    }
    manifest_path.write_text(json.dumps(manifest), encoding="utf-8")
    return manifest_path


def test_result_capture_failure_continuation_and_summary() -> None:
    with tempfile.TemporaryDirectory(prefix="uu-runner-results-") as temporary:
        root = Path(temporary)
        (root / "pass.py").write_text("import sys\nprint('pass-out')\nprint('pass-err', file=sys.stderr)\n", encoding="utf-8")
        (root / "fail.py").write_text("import sys\nprint('fail-out')\nprint('fail-err', file=sys.stderr)\nsys.exit(7)\n", encoding="utf-8")
        (root / "after.py").write_text("print('after-failure-ran')\n", encoding="utf-8")
        output = io.StringIO()
        summary = runner.execute_entries([
            entry("pass.py", order=0),
            entry("fail.py", order=1),
            entry("after.py", order=2),
        ], root, output=output)
        assert [test["status"] for test in summary["tests"]] == ["PASS", "FAIL", "PASS"]
        assert summary["tests"][1]["exit_code"] == 7
        assert summary["tests"][0]["stdout"].strip() == "pass-out"
        assert summary["tests"][0]["stderr"].strip() == "pass-err"
        assert "after-failure-ran" in output.getvalue()
        assert summary["selected_tests"] == 3 and summary["executed_tests"] == 3
        assert summary["counts"] == {"PASS": 2, "FAIL": 1, "TIMEOUT": 0, "ERROR": 0, "SKIP": 0}
        assert runner.summary_exit_code(summary) == 1, "a failure followed by a pass became a false-green run"
        with tempfile.TemporaryDirectory(prefix="uu-runner-failed-report-") as report_dir:
            report_path = Path(report_dir) / "failed-results.json"
            runner.write_json_report(report_path, root, summary)
            report = json.loads(report_path.read_text(encoding="utf-8"))
            assert report["counts"]["FAIL"] == 1
            assert [item["status"] for item in report["tests"]] == ["PASS", "FAIL", "PASS"]


def test_skip_missing_dependency_missing_file_and_process_init_error() -> None:
    with tempfile.TemporaryDirectory(prefix="uu-runner-errors-") as temporary:
        root = Path(temporary)
        existing = root / "exists.py"
        existing.write_text("print('must-not-run')\n", encoding="utf-8")
        skip = runner.execute_entry(entry("exists.py", skip_reason="explicit fixture skip"), root)
        assert skip["status"] == "SKIP" and not skip["started"]
        missing_dep = runner.execute_entry(
            entry("exists.py", dependencies=["command:uu-runner-dependency-must-not-exist-73"]), root
        )
        assert missing_dep["status"] == "ERROR" and "missing required command" in missing_dep["reason"]
        missing_file = runner.execute_entry(entry("missing.py"), root)
        assert missing_file["status"] == "ERROR" and "does not exist" in missing_file["reason"]
        mixed = runner.execute_entries([
            entry("exists.py", dependencies=["command:uu-runner-dependency-must-not-exist-73"]),
            entry("exists.py", order=1),
        ], root)
        assert mixed["counts"]["ERROR"] == 1 and mixed["counts"]["PASS"] == 1
        assert runner.summary_exit_code(mixed) == 1, "missing mandatory dependency did not fail the suite"
        with patch.object(runner.subprocess, "Popen", side_effect=OSError("synthetic spawn refusal")):
            spawn_error = runner.execute_entry(entry("exists.py"), root)
        assert spawn_error["status"] == "ERROR" and "process could not be initialized" in spawn_error["reason"]


def _process_is_not_running(pid: int) -> bool:
    proc_stat = Path(f"/proc/{pid}/stat")
    if not proc_stat.exists():
        return True
    try:
        tail = proc_stat.read_text(encoding="ascii").rsplit(") ", 1)[1].split()
    except (OSError, IndexError):
        return True
    return tail[0] == "Z"


def test_timeout_stops_only_its_owned_process_group() -> None:
    with tempfile.TemporaryDirectory(prefix="uu-runner-timeout-") as temporary:
        root = Path(temporary)
        timeout_path = root / "timeout.py"
        timeout_path.write_text(
            "import os, pathlib, subprocess, sys, time\n"
            "child = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(60)'])\n"
            "pathlib.Path(os.environ['UU_RUNNER_CHILD_PID_FILE']).write_text(str(child.pid))\n"
            "time.sleep(60)\n",
            encoding="utf-8",
        )
        sentinel = subprocess.Popen(
            [sys.executable, "-c", "import time; time.sleep(60)"], start_new_session=True
        )
        try:
            child_pid_file = root / "child.pid"
            result = runner.execute_entry(
                entry("timeout.py", timeout=0), root,
                env={**os.environ, "UU_RUNNER_CHILD_PID_FILE": str(child_pid_file)},
            )
            assert result["status"] == "ERROR" and "individual timeout" in result["reason"]
            result = runner.execute_entry(
                entry("timeout.py", timeout=1), root,
                env={**os.environ, "UU_RUNNER_CHILD_PID_FILE": str(child_pid_file)},
            )
            assert result["status"] == "TIMEOUT", result
            assert result["exit_code"] is not None
            assert child_pid_file.is_file()
            child_pid = int(child_pid_file.read_text(encoding="ascii"))
            deadline = time.monotonic() + 2
            while time.monotonic() < deadline and not _process_is_not_running(child_pid):
                time.sleep(0.02)
            assert _process_is_not_running(child_pid), f"timed-out descendant {child_pid} survived cleanup"
            assert sentinel.poll() is None, "timeout cleanup signalled an unrelated process group"
        finally:
            sentinel.terminate()
            sentinel.wait(timeout=3)


def test_manifest_selection_validation_and_json_report() -> None:
    with tempfile.TemporaryDirectory(prefix="uu-runner-project-") as temporary:
        root = Path(temporary) / "fixture-project"
        root.mkdir()
        test_path = root / "tests/test_case.py"
        test_path.parent.mkdir()
        test_path.write_text("print('manifest-selected')\n", encoding="utf-8")
        skip_path = root / "tests/test_skip.py"
        skip_path.write_text("raise SystemExit('explicitly skipped test must not execute')\n", encoding="utf-8")
        skip_entry = entry(
            "tests/test_skip.py", order=1, timeout=None,
            ci_eligible=False, dependencies=["note:explicit skip fixture"],
            skip_reason="not applicable in this environment",
        )
        manifest_path = write_project(root, [entry("tests/test_case.py", order=0), skip_entry])
        output = io.StringIO()
        summary = runner.run_manifest(root, manifest_path, ["verify-python"], output=output)
        assert summary["counts"]["PASS"] == 1
        assert summary["counts"]["SKIP"] == 1
        assert summary["selected_tests"] == 2 and summary["executed_tests"] == 1
        assert runner.summary_exit_code(summary) == 0
        assert "manifest-selected" in output.getvalue()
        assert runner.select_entries(
            {"entries": [entry("a.py", order=1), entry("b.py", order=0)]}, ["verify-python"]
        )[0]["path"] == "b.py"
        try:
            runner.run_manifest(root, manifest_path, ["manual-live"])
        except runner.RunnerError as error:
            assert "prohibited" in str(error)
        else:
            raise AssertionError("manual live group was accepted for automatic execution")

        with tempfile.TemporaryDirectory(prefix="uu-runner-report-") as report_dir:
            report_path = Path(report_dir) / "result.json"
            runner.write_json_report(report_path, root, summary)
            assert json.loads(report_path.read_text(encoding="utf-8"))["counts"]["PASS"] == 1
        try:
            runner.write_json_report(root / "tests/result.json", root, summary)
        except runner.RunnerError as error:
            assert "outside the repository" in str(error)
        else:
            raise AssertionError("runner wrote a report into the repository")
        try:
            runner.write_json_report(Path(temporary) / "missing-parent" / "result.json", root, summary)
        except runner.RunnerError as error:
            assert "parent directory does not exist" in str(error)
        else:
            raise AssertionError("runner accepted a report path with a missing parent directory")

        invalid_cases = [
            ([entry("tests/missing.py")], "does not exist"),
            ([entry("tests/test_case.py", classification="H", ci_eligible=False)], "unsafe for an automatic CI execution group"),
        ]
        for invalid_entries, expected_message in invalid_cases:
            invalid_root = Path(temporary) / f"invalid-{len(list(Path(temporary).glob('invalid-*')))}"
            invalid_root.mkdir()
            actual_test = invalid_root / "tests/test_case.py"
            actual_test.parent.mkdir()
            actual_test.write_text("raise SystemExit('should never execute')\n", encoding="utf-8")
            invalid_manifest = write_project(invalid_root, invalid_entries)
            try:
                runner.run_manifest(invalid_root, invalid_manifest, ["verify-python"])
            except runner.RunnerError as error:
                assert expected_message in str(error), str(error)
            else:
                raise AssertionError("runner accepted an invalid or unclassified manifest")


test_result_capture_failure_continuation_and_summary()
test_skip_missing_dependency_missing_file_and_process_init_error()
test_timeout_stops_only_its_owned_process_group()
test_manifest_selection_validation_and_json_report()
print("manifest-driven runner negative and positive tests: PASS")
