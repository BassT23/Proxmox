#!/usr/bin/env python3
"""A late initial status response must not overwrite a post-job refresh."""

from pathlib import Path
import subprocess
import tempfile


root = Path(__file__).parents[1]
source = (root / "web-ui" / "server.py").read_text(encoding="utf-8")
load_status = next(line.strip() for line in source.splitlines()
                   if line.strip().startswith("async function loadStatus("))

script = r"""
const assert = require('node:assert/strict');
let authGeneration = 1, statusLoadSequence = 0, csrfToken = 'fixture';
let currentStatus = null, notices = [], completed = [], pending = [];
const window = {__uu_authenticated:true};
const api = () => new Promise((resolve, reject) => pending.push({resolve, reject}));
const render = value => { currentStatus = value; };
const notice = (...args) => notices.push(args);
const set = () => {};
const document = {getElementById:() => ({innerHTML:''})};
const completeInitialSystemDataPart = (...args) => completed.push(args);
__LOAD_STATUS__

(async () => {
  const stale = {targets:[{id:'host:node3', normal_updates:174, security_updates:59,
                           updates:{available:233}, reboot_required:false}]};
  const fresh = {targets:[{id:'host:node3', normal_updates:0, security_updates:0,
                           updates:{available:0}, reboot_required:true}]};

  // The initial dashboard request can remain in flight while the first
  // terminal /api/jobs poll observes status_refresh=done and starts a refresh.
  const initialLoad = loadStatus(1);
  const postRefreshLoad = loadStatus(1);
  assert.equal(pending.length, 2);

  pending[1].resolve(fresh);
  await postRefreshLoad;
  assert.equal(currentStatus, fresh);

  // A late response carrying the older snapshot must not repaint the card.
  pending[0].resolve(stale);
  await initialLoad;
  assert.equal(currentStatus, fresh);
  assert.equal(currentStatus.targets[0].normal_updates, 0);
  assert.equal(currentStatus.targets[0].security_updates, 0);
  assert.equal(currentStatus.targets[0].updates.available, 0);
  assert.equal(currentStatus.targets[0].reboot_required, true);
  assert.deepEqual(notices, []);
  assert.equal(completed.length, 2);

  // A stale request failure must not replace the successful refresh with an
  // error notice either.
  pending = [];
  const older = loadStatus(1);
  const newer = loadStatus(1);
  pending[1].resolve(fresh);
  await newer;
  pending[0].reject(new Error('stale request failed'));
  await older;
  assert.deepEqual(notices, []);
  assert.equal(currentStatus, fresh);
  console.log('web status refresh ordering tests: PASS');
})().catch(error => { console.error(error); process.exitCode = 1; });
""".replace("__LOAD_STATUS__", load_status)

with tempfile.TemporaryDirectory(prefix="uu-web-status-order-"):
    result = subprocess.run(["node", "-e", script], check=False,
                            capture_output=True, text=True)
    assert result.returncode == 0, result.stderr or result.stdout
    assert "web status refresh ordering tests: PASS" in result.stdout

print("web status refresh ordering regression tests: PASS")
