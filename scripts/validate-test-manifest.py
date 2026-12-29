#!/usr/bin/env python3
"""Validate the repository's test inventory without executing tests."""

from __future__ import annotations

import argparse
import json
import re
from pathlib import Path
from typing import Any


REQUIRED_FIELDS = {
    "path",
    "kind",
    "classification",
    "component",
    "purpose",
    "execution_group",
    "dependencies",
    "requires_root",
    "network_access",
    "filesystem_effects",
    "system_mutation",
    "ci_eligible",
    "timeout_seconds",
    "known_limitations",
}
CLASSIFICATIONS = set("ABCDEFGH")
NETWORK_VALUES = {"none", "loopback", "external", "test-cluster", "unknown"}
MUTATION_VALUES = {"none", "mocked", "read-only", "mutating-live", "unknown"}
VERIFY_GROUPS = {"verify-python", "verify-shell", "manifest-validation"}
RESOURCE_KINDS = {"documentation", "fixture", "golden", "manifest"}


def validate_manifest_data(root: Path, payload: Any) -> list[str]:
    errors: list[str] = []
    if not isinstance(payload, dict) or not isinstance(payload.get("entries"), list):
        return ["manifest must be an object with an entries array"]

    entries = payload["entries"]
    declared_groups = payload.get("execution_groups")
    if not isinstance(declared_groups, list) or any(not isinstance(group, str) for group in declared_groups):
        return ["manifest execution_groups must be an array of strings"]
    paths: list[str] = []
    for index, entry in enumerate(entries):
        prefix = f"entries[{index}]"
        if not isinstance(entry, dict):
            errors.append(f"{prefix} must be an object")
            continue
        missing = REQUIRED_FIELDS - entry.keys()
        if missing:
            errors.append(f"{prefix} missing fields: {', '.join(sorted(missing))}")
            continue

        relative = entry["path"]
        if not isinstance(relative, str) or not relative or Path(relative).is_absolute():
            errors.append(f"{prefix}.path must be a non-empty relative path")
            continue
        path = Path(relative)
        if ".." in path.parts or path.as_posix() != relative:
            errors.append(f"{prefix}.path is not canonical: {relative}")
            continue
        paths.append(relative)
        if not (root / path).is_file():
            errors.append(f"{prefix}.path does not exist: {relative}")

        if entry["classification"] not in CLASSIFICATIONS:
            errors.append(f"{prefix}.classification must be one of A-H")
        for field in ("kind", "component", "purpose", "execution_group", "filesystem_effects"):
            if not isinstance(entry[field], str) or not entry[field].strip():
                errors.append(f"{prefix}.{field} must be a non-empty string")
        for field in ("dependencies", "known_limitations"):
            if not isinstance(entry[field], list) or any(not isinstance(item, str) for item in entry[field]):
                errors.append(f"{prefix}.{field} must be an array of strings")
        if not isinstance(entry["requires_root"], bool) and not (
            entry["classification"] == "H" and entry["requires_root"] is None
        ):
            errors.append(f"{prefix}.requires_root must be boolean")
        if entry["network_access"] not in NETWORK_VALUES:
            errors.append(f"{prefix}.network_access has an invalid value")
        if entry["system_mutation"] not in MUTATION_VALUES:
            errors.append(f"{prefix}.system_mutation has an invalid value")
        if not isinstance(entry["ci_eligible"], bool):
            errors.append(f"{prefix}.ci_eligible must be boolean")
        timeout = entry["timeout_seconds"]
        if timeout is not None and (type(timeout) is not int or timeout <= 0):
            errors.append(f"{prefix}.timeout_seconds must be null or a positive integer")

        classification = entry["classification"]
        group = entry["execution_group"]
        if group not in declared_groups:
            errors.append(f"{prefix} uses an undeclared execution group: {group}")
        if entry["ci_eligible"] and (
            classification in {"D", "E", "H"}
            or entry["system_mutation"] in {"mutating-live", "unknown"}
            or entry["network_access"] in {"test-cluster", "external", "unknown"}
        ):
            errors.append(f"{prefix} is not safe for CI but is marked ci_eligible")
        if group in VERIFY_GROUPS and (
            classification in {"D", "E", "H"}
            or entry["system_mutation"] in {"mutating-live", "unknown"}
            or entry["network_access"] in {"test-cluster", "external", "unknown"}
        ):
            errors.append(f"{prefix} is unsafe for an automatic CI execution group")
        if entry["ci_eligible"] and group not in VERIFY_GROUPS:
            errors.append(f"{prefix} has an unsupported CI execution group: {group}")
        if classification == "H" and (entry["ci_eligible"] or group in VERIFY_GROUPS):
            errors.append(f"{prefix} is unclassified and must not run automatically")
        if entry["kind"] in RESOURCE_KINDS and entry["ci_eligible"]:
            errors.append(f"{prefix} is a non-executable resource and cannot be a CI test")

    duplicates = sorted({path for path in paths if paths.count(path) > 1})
    if duplicates:
        errors.append(f"duplicate paths: {', '.join(duplicates)}")

    inventory = {
        path.relative_to(root).as_posix()
        for path in (root / "tests").rglob("*")
        if path.is_file()
    }
    listed = set(paths)
    for missing in sorted(inventory - listed):
        errors.append(f"unmanifested file: {missing}")
    for extra in sorted(listed - inventory):
        errors.append(f"manifest path is outside tests/: {extra}")

    verify_script = root / "scripts/verify.sh"
    if verify_script.is_file():
        try:
            verify_text = verify_script.read_text(encoding="utf-8")
        except (OSError, UnicodeError) as error:
            errors.append(f"verify.sh unreadable while comparing manifest groups: {error}")
        else:
            shell_match = re.search(r"(?ms)^shell_tests=\(\s*(.*?)^\)", verify_text)
            if not shell_match:
                errors.append("verify.sh shell allowlist is not statically recognizable")
            else:
                shell_allowlist = set(re.findall(r"(?m)^\s*(tests/[^\s]+\.sh)\s*$", shell_match.group(1)))
                manifest_shell = {
                    item.get("path") for item in entries
                    if isinstance(item, dict) and item.get("execution_group") == "verify-shell"
                }
                if shell_allowlist != manifest_shell:
                    errors.append("verify.sh shell allowlist differs from verify-shell manifest entries")
            if "for test in tests/test-*.py" not in verify_text:
                errors.append("verify.sh no longer declares the documented Python test pattern")
            manifest_python = {
                item.get("path") for item in entries
                if isinstance(item, dict) and item.get("execution_group") == "verify-python"
            }
            actual_python = {
                path.relative_to(root).as_posix() for path in (root / "tests").glob("test-*.py")
            }
            if manifest_python != actual_python:
                errors.append("verify.sh Python filename pattern differs from verify-python manifest entries")
    return errors


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=Path(__file__).resolve().parents[1])
    parser.add_argument("--manifest", type=Path, default=None)
    args = parser.parse_args()
    manifest = args.manifest or args.root / "tests/manifest.json"
    try:
        payload = json.loads(manifest.read_text(encoding="utf-8"))
    except (OSError, UnicodeError, json.JSONDecodeError) as error:
        print(f"Test manifest unreadable: {error}")
        return 1
    errors = validate_manifest_data(args.root.resolve(), payload)
    if errors:
        for error in errors:
            print(f"TEST_MANIFEST_INVALID {error}")
        return 1
    print(f"Test manifest valid: {len(payload['entries'])} files classified.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
