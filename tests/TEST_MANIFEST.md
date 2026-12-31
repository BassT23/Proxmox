# Test manifest

`manifest.json` classifies every file under `tests/`. Executable fixtures are
selected only from `verify-python` and `verify-shell`. `scripts/verify.sh`
selects these groups explicitly; it contains no separate test filename list.
Within each group, `execution_order` preserves deterministic execution order.
Each selected test has its own positive `timeout_seconds` value. Bare
`command:` dependency declarations are checked before the test starts;
`note:` entries are explanatory metadata.

Resources such as runbooks and golden outputs are catalogued but are not
executed as tests. Unclassified (`H`) entries stay outside automatic execution
until a maintainer reviews their effects and dependencies. Live, mutating,
manual, resource, and unresolved groups cannot be selected by the automatic
runner. Manifest validation checks inventory completeness, duplicate and
missing paths, required metadata, group safety, interpreter dependencies, and
the connection between `verify.sh` and the manifest runner.

The runner uses only Python's standard library, starts each test without a
shell, captures stdout and stderr separately, records per-test duration and
exit status, and continues after individual failures. Timed-out tests are
started in a new session; timeout cleanup signals only that test's own process
group. Optional JSON reports must be placed outside the repository.

Run the normal source suite with:

```bash
bash scripts/verify.sh
```

To request an external machine-readable report, run:

```bash
python3 scripts/test-runner.py --group verify-python --group verify-shell --json-report /tmp/uu-verify.json
```

The manifest is the source of automatic test selection, not authorization for
separately approved Test-Lab acceptance.

## GitHub regression verification

The `Regression Tests` workflow runs `bash scripts/verify.sh` on GitHub-hosted
Ubuntu 24.04 for pushes and pull requests targeting `develop`, `beta`, and
`master`, and for manual dispatch. It uses the manifest-selected groups only;
there is no second CI filename list. The job is non-root, read-only, has a
20-minute timeout, and does not parallelize or retry tests. ShellCheck remains
in its existing independent workflow.

The workflow requires `pwsh` and enables `UU_REQUIRE_PWSH=true`. The existing
PowerShell safety fixture must execute its generated-worker parser check and
emit a passing marker. Missing PowerShell or a skipped parser fails CI. Local
runs may leave `pwsh` optional. CI writes the machine-readable runner report
and complete log under the runner temporary directory, creates a fail-closed
job summary, and uploads only those explicit files for seven days, including
on failure when available.

At this revision, 307 files are classified and the verification groups select
56 Python and 226 shell tests (282 total). Four known `G` harnesses remain
outside the automatic groups. The separately observed intermittent
`test-job-interactive.py` PTY socket read failure remains unreproduced and has
no established cause. CI covers simulated regression fixtures only, not the
private live test lab or Windows guest acceptance.

## H.6C review

The 102 entries previously marked unresolved (`H`) were reviewed individually.
Ninety safe regression fixtures were added to `verify-shell` after passing
individually; 75 are classified `A` and 15 `B`. The
other 12 reviewed entries are not auto-selected: ten have independently
reproduced harness failures (`G`), and two useful checks require full Git
history for historical-source comparisons and remain in `manual-review`.
Their specific limitations are recorded in each manifest entry. No test file
was deleted, and these classifications do not claim live-cluster coverage.

The resulting manifest contains 305 files: 249 `A`, 39 `B`, 10 `G`, 3 `E`,
2 `C`, 1 `D`, and 1 `F`; there are no remaining `H` entries. The automatic
groups contain 55 Python tests and 219 shell fixtures. The 90 newly reviewed
fixtures plus the separately revalidated API 2.7 preflight fixture use local
inputs and command shims; they do not authorize or perform live test-cluster
operations.

## UU-H.6D harness repairs

Six formerly broken harnesses were repaired and individually verified, then
added to `verify-shell`: global update failure-result preservation, stopped
guest update lifecycle, partial VM post-update refresh, DPKG repair, update
repair/no-op baseline, and Community Scripts PTY job control. These fixtures
now include their required production helpers and valid operation/lifecycle
contexts; safety guards remain active. Four other former `G` harnesses remain
in `manual-review` because their remote handoff or transport fixtures still
cannot establish the required production provenance safely.

The Community Scripts PTY fixture now waits up to thirty seconds for both
helper and child-process state checkpoints before starting its bounded
job-control observation window. It passed ten consecutive isolated runs after
that change. The interactive PTY bridge test also passed ten consecutive runs;
the previously observed socket read failure was not reproduced, so no cause is
claimed and no exception is suppressed.

The manifest now contains 305 entries: 253 `A`, 41 `B`, 4 `G`, 3 `E`, 2 `C`,
1 `D`, and 1 `F`. The automatic groups contain 55 Python tests and 225 shell
fixtures (280 total). This is an inventory of selected test files, not a
statement of source-code coverage or live-cluster validation.
