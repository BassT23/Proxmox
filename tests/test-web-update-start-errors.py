#!/usr/bin/env python3
"""Verify safe, actionable WebUI update-start errors."""

from types import SimpleNamespace
from pathlib import Path
from http import HTTPStatus
import subprocess
import sys
from unittest import TestCase

sys.path.insert(0, str(Path(__file__).parents[1] / "web-ui"))
import server  # noqa: E402


def result(rc, stdout="", stderr=""):
    return SimpleNamespace(returncode=rc, stdout=stdout, stderr=stderr)


class Handler:
    def __init__(self, command_result=None, command_error=None):
        self.server = SimpleNamespace(
            cli=Path("/usr/bin/ultimate-updater"),
            job_runner=Path("/usr/bin/job-runner"),
        )
        self.command_result = command_result
        self.command_error = command_error
        self.calls = []
        self.responses = []

    def run_command(self, args, timeout=30, extra_env=None):
        self.calls.append((args, timeout, extra_env))
        if self.command_error:
            raise self.command_error
        return self.command_result

    def send_json(self, payload, status):
        self.responses.append((payload, status))

    def known_node(self, node):
        return node == "host:node3"

    def node_action_target(self, node):
        return node


class NodeHandler(Handler):
    def __init__(self, command_result=None, command_error=None, registered=None):
        super().__init__(command_result, command_error)
        self.server.cli = Path("/usr/bin/ultimate-updater")
        self.registered = registered

    def known_node(self, node):
        return node in {"node3", "host:node3"}

    def node_action_target(self, node):
        return "node3"

    def job_record(self, unit):
        return self.registered if self.registered and self.registered.get("unit") == unit else None


assert server.update_start_failure_message(
    result(6, stderr="Interactive job bridge is not available: /tmp/secret/path"), "generic"
) == "Interactive job setup failed."
assert server.update_start_failure_message(
    result(6, stderr="Could not prepare remote update workspace on node2"), "generic"
) == "The remote node is unavailable."
assert server.update_start_failure_message(
    result(124, stderr="timeout"), "generic"
) == "Job start timed out."
assert server.update_start_failure_message(result(9), "The update job could not be started.") == \
    "The update job could not be started. (exit code 9)."
assert server.update_start_failure_message(
    result(41, stderr="Reason: no verified recent backup."),
    "The full check could not be started.",
    "check-all",
) == "The full check could not be started. (exit code 41)."

fixed_message = (
    "Full update blocked: selected External targets require a recent verified backup. "
    "Verify their backups or exclude them from this update."
)
raw_diagnostic = "Blocked external targets: external-name\nReason: no verified recent backup.\n/root/private"
update_all = Handler(result(41, stdout=raw_diagnostic))
server.StatusHandler.action_update_all(update_all)
payload, status = update_all.responses[0]
assert status == HTTPStatus.UNPROCESSABLE_ENTITY
assert payload == {"error": {"code": "UPDATE_START_FAILED", "message": fixed_message}}
assert update_all.calls[0][0] == ["/usr/bin/ultimate-updater", "update-all"]
assert "external-name" not in str(payload)
assert "/root/private" not in str(payload)

untrusted = Handler(result(41, stderr="Reason: no verified recent backup. /untrusted"))
server.StatusHandler.action_update_all(untrusted)
assert untrusted.responses[0] == (
    {"error": {"code": "UPDATE_START_FAILED", "message": "The full update job could not be started. (exit code 41)."}},
    HTTPStatus.UNPROCESSABLE_ENTITY,
)

check_all = Handler(result(41, stderr=raw_diagnostic))
server.StatusHandler.action_check_all(check_all)
assert check_all.responses[0] == (
    {"error": {"code": "CHECK_START_FAILED", "message": "The full check could not be started. (exit code 41)."}},
    HTTPStatus.UNPROCESSABLE_ENTITY,
)

other_failure = Handler(result(9, stderr=raw_diagnostic))
server.StatusHandler.action_update_all(other_failure)
assert other_failure.responses[0] == (
    {"error": {"code": "UPDATE_START_FAILED", "message": "The full update job could not be started. (exit code 9)."}},
    HTTPStatus.UNPROCESSABLE_ENTITY,
)

remote_failure = Handler(result(
    6,
    stderr=(
        "UU_REMOTE_UPDATE_START_FAILURE stage=remote_ssh_start "
        "ssh_exit=255 reason=ssh_authentication_failed\n"
        "Could not start update job on node3.\n"
        "PRIVATE_TOKEN=must-not-be-logged-or-returned"
    ),
))
with TestCase().assertLogs(server.UPDATE_START_LOGGER, level="WARNING") as captured:
    server.StatusHandler.action_update_node(remote_failure, "host:node3")
remote_payload, remote_status = remote_failure.responses[0]
assert remote_status == HTTPStatus.UNPROCESSABLE_ENTITY
assert remote_payload == {
    "error": {
        "code": "UPDATE_START_FAILED",
        "message": "The remote job runner could not start the job.",
    }
}
assert "PRIVATE_TOKEN" not in str(remote_payload)
logged = "\n".join(captured.output)
assert "node=node3" in logged
assert "ssh_exit=255" in logged
assert "reason=ssh_authentication_failed" in logged
assert "PRIVATE_TOKEN" not in logged
assert "Permission denied" not in logged

already_running = Handler(result(3))
server.StatusHandler.action_update_all(already_running)
assert already_running.responses[0] == (
    {"error": {"code": "JOB_ALREADY_RUNNING", "message": "A full update is already running."}},
    HTTPStatus.CONFLICT,
)

timed_out = Handler(command_error=subprocess.TimeoutExpired(["update-all"], 30))
server.StatusHandler.action_update_all(timed_out)
assert timed_out.responses[0] == (
    {"error": {"code": "UPDATE_START_FAILED", "message": "The full update job could not be started."}},
    HTTPStatus.BAD_GATEWAY,
)

# The legacy WebUI node-action endpoint only acknowledges a start after the
# CLI returned a valid unit and that unit is present in the central job list.
node_unit = "ultimate-updater-update-host-node3-fixture"
node_start_failed = NodeHandler(result(9, stderr="remote handoff rejected"))
server.StatusHandler.action_update_node(node_start_failed, "host:node3")
assert node_start_failed.responses[0][0]["error"]["code"] == "UPDATE_START_FAILED"
assert node_start_failed.responses[0][1] == HTTPStatus.UNPROCESSABLE_ENTITY

node_not_registered = NodeHandler(result(0, stdout=f"Job: {node_unit}\n"))
server.StatusHandler.action_update_node(node_not_registered, "host:node3")
assert node_not_registered.responses[0] == (
    {"error": {"code": "UPDATE_NOT_REGISTERED",
                "message": "The node update started remotely but was not registered in the central job list."}},
    HTTPStatus.BAD_GATEWAY,
)

node_started = NodeHandler(result(0, stdout=f"Job: {node_unit}\n"),
                           registered={"unit": node_unit, "state": "running"})
server.StatusHandler.action_update_node(node_started, "host:node3")
assert node_started.responses[0] == (
    {"node": "host:node3", "job": node_unit, "state": "running",
     "message": "Node update job started."},
    HTTPStatus.ACCEPTED,
)
assert node_started.calls[0][0] == ["/usr/bin/ultimate-updater", "update-node", "node3"]

print("web update-start error tests: PASS")
