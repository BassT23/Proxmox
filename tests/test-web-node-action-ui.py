#!/usr/bin/env python3
"""Exercise the WebUI node-action acknowledgement and refresh decisions."""

import json
from pathlib import Path
import subprocess
import tempfile


root = Path(__file__).parents[1]
source = (root / "web-ui" / "server.py").read_text(encoding="utf-8")
action = next(line.strip() for line in source.splitlines()
              if line.strip().startswith("async function nodeAction("))
refresh_helper = next(line.strip() for line in source.splitlines()
                      if line.strip().startswith("function needsStatusRefresh("))
load_jobs = next(line.strip() for line in source.splitlines()
                 if line.strip().startswith("async function loadJobs("))
summary_helpers = "\n".join(next(line.strip() for line in source.splitlines()
                                if line.strip().startswith(prefix)) for prefix in (
    "const packageDataCurrent=", "const packageObservationCurrent=", "const knownUpdates=",
    "const securitySplitSupported=", "const knownNormalUpdates=", "const knownSecurityUpdates=",
    "const knownTotalOnlyUpdates=", "const aggregateCategory=", "const aggregateField=",
    "const aggregateTotalOnly=", "const aggregateTotalUpdates=", "const aggregateCoverage=",
    "const updateSummaryDetails=", "const updateSummary="))
assert "jobs.some(job=>needsStatusRefresh(previous.get(job.unit),job))" in source
assert "if(statusRefreshJobFinished)await loadStatus(generation)" in source
assert "setAggregateMetric('other-updates','Other updates',other)" in source
assert "aggregateTotalUpdates(ts)" in source
assert "title=\"${esc(summary.title)}\"" in source

script = f"""
const assert = require('node:assert/strict');
let jobs = [], apiCall, apiImpl, noticeValue, statusLoads = 0, jobsLoads = 0;
let button, controls;
let authGeneration = 0, jobsLoadError = false, pollTimer = null;
let currentStatus = {{targets:[]}}, nextStatus = {{targets:[]}}, nextJobs = [];
let visibleSummary = '';
const window = {{__uu_authenticated:true}};
const setTimeout = () => 1, clearTimeout = () => {{}};
const sortJobs = items => items;
const renderJobs = () => {{}}, reorderJobDom = () => {{}}, render = () => {{}};
const document = {{
  querySelector: () => button,
  querySelectorAll: () => controls,
}};
const CSS = {{escape: value => value}};
const confirm = () => true;
const updateGate = () => ({{enabled: true, warning: null}});
const api = (...args) => {{ apiCall = args; return apiImpl ? apiImpl(...args) : Promise.resolve({{jobs:nextJobs}}); }};
const notice = (message, error=false) => {{ noticeValue = {{message, error}}; }};
const loadStatus = async () => {{ statusLoads++; currentStatus = nextStatus; visibleSummary = updateSummary(currentStatus.targets); }};
{summary_helpers}
function isStatusRefreshJob(job){{return job?.type==='check'||job?.type==='update'}}
{refresh_helper}
{load_jobs}
{action}
function prepare() {{
  button = {{disabled: false, textContent: 'Update node', isConnected: true}};
  controls = [button, {{disabled: false, textContent: 'Check node', isConnected: true}}];
  jobs = []; apiCall = null; noticeValue = null; statusLoads = 0; jobsLoads = 0;
}}
(async () => {{
  const active = {{unit:'unit', type:'update', state:'running', remote:true, status_refresh:'pending'}};
  const done = {{...active, state:'completed', status_refresh:'done'}};
  assert.equal(needsStatusRefresh(active, {{...active, state:'completed'}}), true);
  assert.equal(needsStatusRefresh(active, done), true);
  assert.equal(needsStatusRefresh(done, done), false);
  const oldTransitionOnly = (previous, job) =>
    ['completed','completed_with_warnings','failed','interrupted','cancelled'].includes(job?.state) &&
    ['running','pending','starting'].includes(previous?.state);
  assert.equal(oldTransitionOnly(undefined, done), false);
  assert.equal(oldTransitionOnly(active, done), true);
  assert.equal(oldTransitionOnly(done, done), false);
  assert.equal(needsStatusRefresh(undefined, done), true);
  const completedGlobal = {{unit:'global-unit', type:'update', target:'all-systems', state:'failed', remote:false}};
  assert.equal(needsStatusRefresh(undefined, completedGlobal), true);
  assert.equal(needsStatusRefresh(completedGlobal, completedGlobal), false);
  assert.equal(needsStatusRefresh(undefined, {{...completedGlobal, target:'901'}}), false);
  assert.equal(needsStatusRefresh({{...active, remote:false}}, {{...active, remote:false, state:'completed'}}), true);
  assert.equal(needsStatusRefresh(undefined, {{...done, status_refresh:'pending'}}), false);

  const oldHost = {{type:'host', updater:'apt', security_split_supported:true, reachable:true,
                   check_status:'updates_available', package_freshness:{{state:'current'}},
                   normal_updates:171, security_updates:58, updates:{{available:229}}}};
  const freshHost = {{...oldHost, normal_updates:0, security_updates:0, updates:{{available:0}}}};
  currentStatus = {{targets:[oldHost]}};
  nextStatus = {{targets:[freshHost]}};
  assert.equal(updateSummary(currentStatus.targets), '171 normal · 58 security');
  assert.equal(aggregateField('normal_updates').value, 171);
  assert.equal(aggregateField('security_updates').value, 58);
  const invalidatedHost = {{...oldHost, package_data_invalidated:true,
                           package_mutation_in_progress:true,
                           package_freshness:{{state:'stale'}}}};
  assert.equal(knownUpdates(invalidatedHost), null);
  assert.equal(updateSummary([invalidatedHost]), 'Unknown normal · Unknown security');
  currentStatus = {{targets:[invalidatedHost]}};
  assert.equal(aggregateField('normal_updates').value, null);
  assert.equal(aggregateField('security_updates').value, null);
  const invalidatedTotalOnly = {{type:'external', security_split_supported:false,
                                 updates:{{available:12}},
                                 package_freshness:{{state:'stale'}}}};
  currentStatus = {{targets:[invalidatedTotalOnly]}};
  assert.equal(aggregateTotalOnly().value, null);
  currentStatus = {{targets:[oldHost]}};
  assert.equal(aggregateTotalOnly().value, null);
  currentStatus = {{targets:[oldHost]}};
  jobs = [];
  nextJobs = [{{unit:'remote-update', type:'update', state:'completed', remote:true, status_refresh:'done'}}];
  await loadJobs(0);
  assert.equal(statusLoads, 1);
  assert.equal(visibleSummary, '0 normal · 0 security');

  currentStatus = {{targets:[oldHost]}};
  nextStatus = {{targets:[freshHost]}};
  jobs = [{{unit:'remote-update', type:'update', state:'completed', remote:true, status_refresh:'pending'}}];
  nextJobs = [{{unit:'remote-update', type:'update', state:'completed', remote:true, status_refresh:'done'}}];
  await loadJobs(0);
  assert.equal(statusLoads, 2);
  assert.equal(visibleSummary, '0 normal · 0 security');

  // A browser reopened after the global job finished has no prior running
  // observation; the first terminal job-list response must still refresh data.
  currentStatus = {{targets:[oldHost]}};
  nextStatus = {{targets:[freshHost]}};
  const activeGlobal = {{...completedGlobal, state:'running'}};
  const loadsBeforeClosedBrowser = statusLoads;
  jobs = [];
  nextJobs = [activeGlobal];
  await loadJobs(0);
  assert.equal(statusLoads, loadsBeforeClosedBrowser);

  // Closing the browser drops only its in-memory observations; the server-side
  // job continues. A new page sees the terminal state on its first poll.
  jobs = [];
  nextJobs = [completedGlobal];
  await loadJobs(0);
  assert.equal(statusLoads, loadsBeforeClosedBrowser + 1);
  assert.equal(visibleSummary, '0 normal · 0 security');

  prepare();
  apiImpl = async () => {{ throw new Error('The requested Proxmox node is not known.'); }};
  await nodeAction('host:node3', true, {{type:'host'}});
  assert.equal(apiCall[0], '/api/update-node/host%3Anode3');
  assert.deepEqual(noticeValue, {{message:'The requested Proxmox node is not known.', error:true}});
  assert.equal(statusLoads, 0);
  assert.equal(button.disabled, false);

  prepare();
  const unit = 'ultimate-updater-update-host-node3-fixture';
  apiImpl = async () => ({{job:unit, state:'running', message:'Node update job started.'}});
  loadJobs = async () => {{ jobsLoads++; jobs = [{{unit, state:'running'}}]; }};
  await nodeAction('host:node3', true, {{type:'host'}});
  assert.equal(statusLoads, 1);
  assert.equal(jobsLoads, 1);
  assert.equal(noticeValue.error, false);
  assert.ok(noticeValue.message.includes(unit));

  prepare();
  apiImpl = async () => ({{job:unit, state:'running', message:'Node update job started.'}});
  loadJobs = async () => {{ jobsLoads++; jobs = []; }};
  await nodeAction('host:node3', true, {{type:'host'}});
  assert.equal(noticeValue.error, true);
  assert.ok(noticeValue.message.includes('could not be confirmed in the job list'));
  assert.ok(!noticeValue.message.startsWith('Node update job started.'));
  console.log('web node action UI tests: PASS');
}})().catch(error => {{ console.error(error); process.exitCode = 1; }});
"""

with tempfile.TemporaryDirectory(prefix="uu-web-node-action-") as temporary:
    result = subprocess.run(["node", "-e", script], check=False, capture_output=True, text=True)
    assert result.returncode == 0, result.stderr or result.stdout
    assert "web node action UI tests: PASS" in result.stdout

print("web node action UI regression tests: PASS")
