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
    "execution_order",
    "timeout_seconds",
    "known_limitations",
}
CLASSIFICATIONS = set("ABCDEFGH")
NETWORK_VALUES = {"none", "loopback", "external", "test-cluster", "unknown"}
MUTATION_VALUES = {"none", "mocked", "read-only", "mutating-live", "unknown"}
VERIFY_GROUPS = {"verify-python", "verify-shell"}
RESOURCE_KINDS = {"documentation", "fixture", "golden", "manifest"}
COMMAND_DEPENDENCY = re.compile(r"^command:([A-Za-z0-9._+-]+)$")
NOTE_DEPENDENCY = re.compile(r"^note:.+$")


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

        for field in ("kind", "component", "purpose", "execution_group", "filesystem_effects"):
            if not isinstance(entry[field], str) or not entry[field].strip():
                errors.append(f"{prefix}.{field} must be a non-empty string")
        classification_value = entry["classification"]
        classification = classification_value if isinstance(classification_value, str) else ""
        if classification not in CLASSIFICATIONS:
            errors.append(f"{prefix}.classification must be one of A-H")
        kind_value = entry["kind"]
        kind = kind_value if isinstance(kind_value, str) else ""
        group_value = entry["execution_group"]
        group = group_value if isinstance(group_value, str) else ""
        for field in ("dependencies", "known_limitations"):
            if not isinstance(entry[field], list) or any(not isinstance(item, str) for item in entry[field]):
                errors.append(f"{prefix}.{field} must be an array of strings")
        for dependency in entry["dependencies"] if isinstance(entry["dependencies"], list) else []:
            if isinstance(dependency, str) and dependency.startswith(("command:", "note:")) and not (
                COMMAND_DEPENDENCY.fullmatch(dependency) or NOTE_DEPENDENCY.fullmatch(dependency)
            ):
                errors.append(f"{prefix} has an invalid dependency declaration: {dependency}")
        if not isinstance(entry["requires_root"], bool) and not (
            classification == "H" and entry["requires_root"] is None
        ):
            errors.append(f"{prefix}.requires_root must be boolean")
        network_value = entry["network_access"]
        network_access = network_value if isinstance(network_value, str) else ""
        if network_access not in NETWORK_VALUES:
            errors.append(f"{prefix}.network_access has an invalid value")
        mutation_value = entry["system_mutation"]
        system_mutation = mutation_value if isinstance(mutation_value, str) else ""
        if system_mutation not in MUTATION_VALUES:
            errors.append(f"{prefix}.system_mutation has an invalid value")
        if not isinstance(entry["ci_eligible"], bool):
            errors.append(f"{prefix}.ci_eligible must be boolean")
        timeout = entry["timeout_seconds"]
        if timeout is not None and (type(timeout) is not int or timeout <= 0):
            errors.append(f"{prefix}.timeout_seconds must be null or a positive integer")
        order = entry["execution_order"]
        if order is not None and (type(order) is not int or order < 0):
            errors.append(f"{prefix}.execution_order must be null or a non-negative integer")

        skip_reason = entry.get("skip_reason")
        if isinstance(group_value, str) and group not in declared_groups:
            errors.append(f"{prefix} uses an undeclared execution group: {group}")
        if entry["ci_eligible"] and (
            classification in {"D", "E", "H"}
            or system_mutation in {"mutating-live", "unknown"}
            or network_access in {"test-cluster", "external", "unknown"}
        ):
            errors.append(f"{prefix} is not safe for CI but is marked ci_eligible")
        if group in VERIFY_GROUPS and (
            classification in {"D", "E", "H"}
            or system_mutation in {"mutating-live", "unknown"}
            or network_access in {"test-cluster", "external", "unknown"}
        ):
            errors.append(f"{prefix} is unsafe for an automatic CI execution group")
        if group in {"verify-python", "verify-shell"}:
            expected_kind = "python-test" if group == "verify-python" else "shell-test"
            required_interpreter = "command:python3" if group == "verify-python" else "command:bash"
            if kind != expected_kind:
                errors.append(f"{prefix} has the wrong kind for {group}")
            if classification not in {"A", "B"}:
                errors.append(f"{prefix} classification {classification} is not eligible for automatic execution")
            if not entry["ci_eligible"] and skip_reason is None:
                errors.append(f"{prefix} is selected for {group} but is not CI eligible or explicitly skipped")
            if entry["requires_root"] is True:
                errors.append(f"{prefix} requires root and cannot run in an automatic verification group")
            if any(not (COMMAND_DEPENDENCY.fullmatch(dep) or NOTE_DEPENDENCY.fullmatch(dep))
                   for dep in entry["dependencies"] if isinstance(dep, str)):
                errors.append(f"{prefix} dependencies must use command: or note: declarations")
            if entry["ci_eligible"] and required_interpreter not in entry["dependencies"]:
                errors.append(f"{prefix} does not declare its required interpreter {required_interpreter}")
            if entry["ci_eligible"] and (timeout is None or type(timeout) is not int or timeout <= 0):
                errors.append(f"{prefix} requires a positive per-test timeout")
            if order is None or type(order) is not int or order < 0:
                errors.append(f"{prefix} requires a non-negative execution_order")
        if skip_reason is not None and (not isinstance(skip_reason, str) or not skip_reason.strip()):
            errors.append(f"{prefix}.skip_reason must be a non-empty string when present")
        if skip_reason is not None and entry["ci_eligible"]:
            errors.append(f"{prefix} cannot have skip_reason while CI eligible")
        if entry["ci_eligible"] and group not in VERIFY_GROUPS:
            errors.append(f"{prefix} has an unsupported CI execution group: {group}")
        if classification == "H" and (entry["ci_eligible"] or group in VERIFY_GROUPS):
            errors.append(f"{prefix} is unclassified and must not run automatically")
        if kind in RESOURCE_KINDS and entry["ci_eligible"]:
            errors.append(f"{prefix} is a non-executable resource and cannot be a CI test")

    duplicates = sorted({path for path in paths if paths.count(path) > 1})
    if duplicates:
        errors.append(f"duplicate paths: {', '.join(duplicates)}")
    for group in ("verify-python", "verify-shell"):
        group_orders = [
            item.get("execution_order") for item in entries
            if isinstance(item, dict) and item.get("execution_group") == group
        ]
        valid_orders = [order for order in group_orders if type(order) is int]
        if len(valid_orders) != len(set(valid_orders)):
            errors.append(f"duplicate execution_order values in {group}")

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
            direct_runner_calls = re.findall(
                r"(?m)^\s*python3 scripts/test-runner\.py((?:\s+--group\s+[A-Za-z0-9_-]+)+)\s*$",
                verify_text,
            )
            runner_arrays = re.findall(r"(?m)^\s*runner_args=\(([^)]*)\)\s*$", verify_text)
            array_invocations = re.findall(
                r'(?m)^\s*python3 scripts/test-runner\.py "\$\{runner_args\[@\]\}"\s*$', verify_text
            )
            if len(direct_runner_calls) == 1 and not runner_arrays:
                runner_groups = re.findall(r"--group\s+([A-Za-z0-9_-]+)", direct_runner_calls[0])
                runner_selection_valid = runner_groups == ["verify-python", "verify-shell"]
            elif not direct_runner_calls and len(runner_arrays) == 1 and len(array_invocations) == 1:
                runner_groups = re.findall(r"--group\s+([A-Za-z0-9_-]+)", runner_arrays[0])
                runner_selection_valid = runner_groups == ["verify-python", "verify-shell"]
            else:
                runner_selection_valid = False
            if not runner_selection_valid:
                errors.append("verify.sh must select exactly verify-python and verify-shell through test-runner.py")
            if "shell_tests=(" in verify_text or "tests/test-*.py" in verify_text:
                errors.append("verify.sh contains a duplicate test-selection list instead of using the manifest runner")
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
