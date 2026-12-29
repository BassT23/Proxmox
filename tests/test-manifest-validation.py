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
        "dependencies": ["bash"],
        "requires_root": False,
        "network_access": "none",
        "filesystem_effects": "Temporary fixture under the test root.",
        "system_mutation": "none",
        "ci_eligible": True,
        "timeout_seconds": 30,
        "known_limitations": [],
    }


def expect_error(root: Path, payload: dict[str, object], fragment: str) -> None:
    errors = validator.validate_manifest_data(root, payload)
    assert any(fragment in error for error in errors), (fragment, errors)


def manifest(*entries: dict[str, object]) -> dict[str, object]:
    return {
        "execution_groups": ["verify-python", "verify-shell", "manual-live", "resource", "unclassified"],
        "entries": list(entries),
    }


with tempfile.TemporaryDirectory(prefix="uu-manifest-test-") as temporary:
    root = Path(temporary)
    (root / "tests").mkdir()
    (root / "tests/sample.sh").write_text("#!/bin/bash\nexit 0\n", encoding="utf-8")
    valid = manifest(entry())
    assert validator.validate_manifest_data(root, valid) == []

    expect_error(root, manifest(entry(), entry()), "duplicate paths")
    expect_error(root, manifest(entry("tests/missing.sh")), "does not exist")
    missing_field = entry()
    del missing_field["purpose"]
    expect_error(root, manifest(missing_field), "missing fields")
    expect_error(root, manifest({**entry(), "classification": "Z"}), "A-H")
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
    (root / "tests/extra.py").write_text("# intentionally unclassified\n", encoding="utf-8")
    expect_error(root, manifest(entry()), "unmanifested file")

with tempfile.TemporaryDirectory(prefix="uu-manifest-verify-") as temporary:
    root = Path(temporary)
    (root / "tests").mkdir()
    (root / "scripts").mkdir()
    (root / "tests/sample.sh").write_text("#!/bin/bash\nexit 0\n", encoding="utf-8")
    (root / "tests/test-example.py").write_text("print('fixture')\n", encoding="utf-8")
    (root / "scripts/verify.sh").write_text(
        "shell_tests=(\n  tests/sample.sh\n)\nfor test in tests/test-*.py; do :; done\n",
        encoding="utf-8",
    )
    python_entry = {
        **entry("tests/test-example.py"),
        "kind": "python-test",
        "execution_group": "verify-python",
        "dependencies": ["python3"],
    }
    complete = manifest(entry(), python_entry)
    assert validator.validate_manifest_data(root, complete) == []
    misgrouped = {**entry(), "execution_group": "verify-python"}
    expect_error(root, manifest(misgrouped, python_entry), "shell allowlist differs")

print("Test manifest validator negative cases: PASS")
