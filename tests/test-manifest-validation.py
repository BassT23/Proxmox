#!/usr/bin/env python3
"""Negative fixtures for the test manifest validator."""

from __future__ import annotations

import importlib.util
import tempfile
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
VALIDATOR_PATH = ROOT / "scripts/validate-test-manifest.py"
spec = importlib.util.spec_from_file_location("uu_manifest_validator", VALIDATOR_PATH)
assert spec is not None and spec.loader is not None
validator = importlib.util.module_from_spec(spec)
spec.loader.exec_module(validator)


def entry(path: str = "tests/sample.sh") -> dict[str, object]:
    return {
        "path": path,
        "kind": "shell-test",
        "classification": "A",
        "component": "manifest-fixture",
        "purpose": "Validate manifest invariants using a temporary fixture.",
        "execution_group": "verify-shell",
        "dependencies": ["command:bash"],
        "requires_root": False,
        "network_access": "none",
        "filesystem_effects": "Temporary fixture under the test root.",
        "system_mutation": "none",
        "ci_eligible": True,
        "execution_order": 0,
        "timeout_seconds": 30,
        "known_limitations": [],
    }


def expect_error(root: Path, payload: dict[str, object], fragment: str) -> None:
    errors = validator.validate_manifest_data(root, payload)
    assert any(fragment in error for error in errors), (fragment, errors)


def manifest(*entries: dict[str, object]) -> dict[str, object]:
    return {
        "execution_groups": ["verify-python", "verify-shell", "manual-live", "resource", "unclassified", "manual-review"],
        "entries": list(entries),
    }


with tempfile.TemporaryDirectory(prefix="uu-manifest-test-") as temporary:
    root = Path(temporary)
    (root / "tests").mkdir()
    (root / "tests/sample.sh").write_text("#!/bin/bash\nexit 0\n", encoding="utf-8")
    valid = manifest(entry())
    assert validator.validate_manifest_data(root, valid) == []
    explicit_skip = {**entry(), "ci_eligible": False, "skip_reason": "not applicable in this environment",
                     "timeout_seconds": None}
    assert validator.validate_manifest_data(root, manifest(explicit_skip)) == []

    expect_error(root, manifest(entry(), entry()), "duplicate paths")
    expect_error(root, manifest(entry("tests/missing.sh")), "does not exist")
    missing_field = entry()
    del missing_field["purpose"]
    expect_error(root, manifest(missing_field), "missing fields")
    expect_error(root, manifest({**entry(), "classification": "Z"}), "A-H")
    expect_error(root, manifest({**entry(), "classification": []}), "classification")
    expect_error(root, manifest({**entry(), "network_access": []}), "network_access")
    expect_error(root, manifest({**entry(), "system_mutation": {}}), "system_mutation")
    expect_error(root, manifest({**entry(), "dependencies": [[]]}), "array of strings")
    expect_error(root, manifest({**entry(), "classification": "C"}), "not eligible for automatic execution")
    expect_error(root, manifest({**entry(), "classification": "H", "ci_eligible": False,
                                 "execution_group": "verify-shell"}),
                 "unsafe for an automatic CI execution group")
    expect_error(root, manifest({**entry(), "classification": "D",
                                 "execution_group": "manual-live",
                                 "network_access": "test-cluster",
                                 "ci_eligible": True}), "not safe for CI")
    expect_error(root, manifest({**entry(), "classification": "E",
                                 "execution_group": "verify-shell",
                                 "network_access": "test-cluster",
                                 "system_mutation": "mutating-live",
                                 "ci_eligible": False}), "unsafe for an automatic CI execution group")
    expect_error(root, manifest({**entry(), "path": "../outside.sh"}), "not canonical")
    expect_error(root, manifest({**entry(), "timeout_seconds": None}), "positive per-test timeout")
    second = {**entry("tests/second.sh"), "execution_order": 0}
    (root / "tests/second.sh").write_text("#!/bin/bash\nexit 0\n", encoding="utf-8")
    expect_error(root, manifest(entry(), second), "duplicate execution_order")
    (root / "tests/extra.py").write_text("# intentionally unclassified\n", encoding="utf-8")
    expect_error(root, manifest(entry()), "unmanifested file")

with tempfile.TemporaryDirectory(prefix="uu-manifest-verify-") as temporary:
    root = Path(temporary)
    (root / "tests").mkdir()
    (root / "scripts").mkdir()
    (root / "tests/sample.sh").write_text("#!/bin/bash\nexit 0\n", encoding="utf-8")
    (root / "tests/test-example.py").write_text("print('fixture')\n", encoding="utf-8")
    (root / "scripts/verify.sh").write_text(
        "python3 scripts/test-runner.py --group verify-python --group verify-shell\n",
        encoding="utf-8",
    )
    python_entry = {
        **entry("tests/test-example.py"),
        "kind": "python-test",
        "execution_group": "verify-python",
        "dependencies": ["command:python3"],
        "execution_order": 0,
    }
    complete = manifest(entry(), python_entry)
    assert validator.validate_manifest_data(root, complete) == []
    misgrouped = {**entry(), "execution_group": "verify-python"}
    expect_error(root, manifest(misgrouped, python_entry), "wrong kind for verify-python")

print("Test manifest validator negative cases: PASS")
