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
