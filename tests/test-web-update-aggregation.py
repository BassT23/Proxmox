#!/usr/bin/env python3
"""Exercise partial package aggregation used by the WebUI overview and groups."""

from pathlib import Path
import subprocess


root = Path(__file__).parents[1]
source = (root / "web-ui" / "server.py").read_text(encoding="utf-8")
prefixes = (
    "const packageDataCurrent=", "const packageObservationCurrent=", "const knownUpdates=",
    "const securitySplitSupported=", "const knownNormalUpdates=", "const knownSecurityUpdates=",
    "const knownTotalOnlyUpdates=", "const aggregateCategory=", "const aggregateField=",
    "const aggregateTotalOnly=", "const aggregateTotalUpdates=", "const aggregateCoverage=",
    "const updateSummaryDetails=", "const updateSummary=",
)
helpers = "\n".join(
    next(line.strip() for line in source.splitlines() if line.strip().startswith(prefix))
    for prefix in prefixes
)
assert "setAggregateMetric('normal-updates','Normal updates',normal)" in source
assert "setAggregateMetric('security-updates','Security updates',security)" in source
assert "aggregateTotalUpdates(ts)" in source
assert "updateSummaryDetails((host?[host]:guests).filter(Boolean))" in source
assert "title=\"${esc(summary.title)}\"" in source
assert "updateSummaryDetails(targets)" in source

script = """
const assert = require('node:assert/strict');
let currentStatus = {targets: []};
""" + helpers + """
const split = (id, normal, security, extra={}) => ({
  id, type:'host', security_split_supported:true, reachable:true,
  check_status:'updates_available', package_freshness:{state:'current'},
  normal_updates:normal, security_updates:security,
  updates:{available:normal+security}, ...extra,
});
const totalOnly = (id, available, extra={}) => ({
  id, type:'external', security_split_supported:false, reachable:true,
  check_status:'updates_available', package_freshness:{state:'current'},
  updates:{available}, ...extra,
});

// Fully valid split and total-only observations retain separate categories.
const complete = [split('host:a', 4, 2), split('host:b', 0, 0), totalOnly('ext:a', 3)];
currentStatus = {targets:complete};
assert.deepEqual(aggregateField('normal_updates'), {value:4,known:2,total:2,complete:true});
assert.deepEqual(aggregateField('security_updates'), {value:2,known:2,total:2,complete:true});
assert.deepEqual(aggregateTotalOnly(), {value:3,known:1,total:1,complete:true});
assert.equal(updateSummary(complete), '4 normal · 2 security · 3 other');

// Historical invalidated values and offline systems never contaminate known sums.
const staleHistory = split('host:old', 171, 58, {
  package_data_invalidated:true, package_mutation_in_progress:true,
  package_freshness:{state:'current'},
});
const offline = split('host:offline', 80, 9, {reachable:false,check_status:'offline'});
const mixed = [split('host:current', 0, 1), staleHistory, offline, totalOnly('ext:current', 5),
               totalOnly('ext:stale', 12, {package_freshness:{state:'stale'}})];
currentStatus = {targets:mixed};
assert.deepEqual(aggregateField('normal_updates'), {value:0,known:1,total:3,complete:false});
assert.deepEqual(aggregateField('security_updates'), {value:1,known:1,total:3,complete:false});
assert.deepEqual(aggregateTotalOnly(), {value:5,known:1,total:2,complete:false});
assert.equal(updateSummary(mixed), '0 normal · 1 security · 5 other');
assert.match(updateSummaryDetails(mixed).title, /Partial total: 1 of 3 eligible systems/);
assert.deepEqual(aggregateTotalUpdates(mixed), {value:6,known:2,total:5,complete:false});
assert.match(aggregateCoverage('Available updates',aggregateTotalUpdates(mixed)), /invalidated, stale, offline/);

// Not-checked and otherwise unknown data do not turn absence into a valid zero.
const unknowns = [
  split('host:stale', 233, 0, {package_freshness:{state:'stale'}}),
  split('host:offline', 3, 0, {reachable:false,check_status:'offline'}),
  split('host:unchecked', 9, 1, {check_status:'not_checked'}),
];
assert.equal(aggregateCategory(unknowns,'normal').value, null);
assert.equal(updateSummary(unknowns), 'Unknown normal · Unknown security');
assert.match(updateSummaryDetails(unknowns).title, /No current valid normal updates observations/);

// A valid zero is a known observation, not Unknown.
const zero = [split('host:zero', 0, 0)];
currentStatus = {targets:zero};
assert.equal(aggregateField('normal_updates').value, 0);
assert.equal(aggregateField('security_updates').value, 0);
assert.equal(aggregateTotalUpdates(zero).value, 0);

// Systems without a security split contribute only to Other, never to either split.
const noSplit = [totalOnly('bsd', 7)];
assert.equal(aggregateCategory(noSplit,'normal').value, null);
assert.equal(aggregateCategory(noSplit,'security').value, null);
assert.equal(aggregateCategory(noSplit,'other').value, 7);
assert.equal(updateSummary(noSplit), '7 other');
assert.equal(updateSummary([split('host:no-data', 4, 2, {package_freshness:{state:'stale'}})]),
             'Unknown normal · Unknown security');

// A current but incomplete split is not mislabeled as zero for the missing field.
const missingSecurity = split('host:partial-fields', 2, 0, {security_updates:null});
assert.equal(aggregateCategory([missingSecurity],'normal').value, 2);
assert.equal(aggregateCategory([missingSecurity],'security').value, null);
console.log('web update aggregation tests: PASS');
"""

result = subprocess.run(["node", "-e", script], check=False, capture_output=True, text=True)
assert result.returncode == 0, result.stderr or result.stdout
assert "web update aggregation tests: PASS" in result.stdout
print("web update aggregation regression tests: PASS")
