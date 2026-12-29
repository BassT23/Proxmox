# Test manifest

`manifest.json` classifies every file under `tests/`. Executable fixtures are
split between `verify-python` and `verify-shell`; the former are discovered by
the existing Python filename pattern and the latter remain an explicit
allowlist in `scripts/verify.sh`. Manifest validation checks inventory
completeness, duplicate and missing paths, required metadata, classifications,
and the rule that live, mutating, or unresolved entries cannot be CI-eligible.

Resources such as runbooks and golden outputs are catalogued but are not
executed as tests. Unclassified (`H`) entries stay outside automatic execution
until a maintainer reviews their effects and dependencies. `timeout_seconds`
is `null` where the current runner does not impose a per-fixture timeout; it
does not imply that the fixture is known to terminate promptly.

Run the validator with:

```bash
python3 scripts/validate-test-manifest.py
```

The manifest is an inventory and safety gate, not a replacement for the
source-only test allowlist or for separately authorized Test-Lab acceptance.
