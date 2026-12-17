#!/usr/bin/env python3
"""Connectivity errors are safely and clearly projected by the status API."""

import importlib.util
from pathlib import Path
import sys

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("uu_connectivity_error_api", ROOT / "web-ui" / "server.py")
web = importlib.util.module_from_spec(spec)
spec.loader.exec_module(web)

expected = {
    "CONNECTIVITY_FAILED": "does not establish",
    "CONNECTIVITY_PROBE_UNAVAILABLE": "not available",
    "CONNECTIVITY_CHECK_TIMEOUT": "timed out",
    "CONNECTIVITY_CHECK_UNCLASSIFIED": "could not be determined",
    "CONNECTIVITY_CONFIGURATION_INVALID": "invalid or missing",
    "SSH_TRANSPORT": "SSH transport failed",
    "SSH_CONNECTION_FAILED": "SSH connection to the external target could not be established",
    "SSH_TIMEOUT": "timed out",
    "QGA_TRANSPORT": "QEMU Guest Agent transport failed",
    "QGA_GUEST_EXEC_FAILED": "exact cause could not be established",
}
for code, phrase in expected.items():
    result = web.StatusHandler._api_v1_error({
        "code": code,
        "message": "sensitive raw output must not be exposed",
    })
    assert result["code"] == code
    assert phrase in result["message"]
    assert "sensitive raw output" not in result["message"]

print(f"connectivity API error projection: PASS ({len(expected)} classes)")
