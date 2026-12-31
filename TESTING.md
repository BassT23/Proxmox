# Ultimate Updater test environments

The canonical reusable real-cluster lab is documented in
[`tests/e2e/TEST_LAB.md`](tests/e2e/TEST_LAB.md), with the dated fixture
inventory snapshot in [`tests/e2e/test-lab-inventory.json`](tests/e2e/test-lab-inventory.json).
Run [`tests/e2e/test-lab-audit.sh`](tests/e2e/test-lab-audit.sh) on
`Proxmox-Test-1` only when the current task authorizes that read-only live
audit and the endpoint identity is freshly verified.

## Safety

- The explicitly verified test endpoints are `192.168.10.101`
  (Proxmox-Test-1) and `192.168.10.102` (Proxmox-Test-2), in `Test-Cluster`.
  Do not infer that every address in `192.168.10.0/24` is test infrastructure.
  Older inventory files mention Test-3 at `.103`; treat that mapping and
  access as unverified until the current task independently authorizes and
  confirms it.
- VMID/CTID 900–999 is an additional fixture scope restriction, not
  permission to mutate. Every live mutation still requires explicit
  authorization for the current task and fresh verification of cluster
  identity, quorum, node, and guest ownership.
- `192.168.3.0/24` and node1 are production. Do not contact or mutate them
  unless the current task explicitly requires a read-only check; a jump path
  through node1 never authorizes a production change.
- PBS is production infrastructure. Never change its configuration, jobs,
  retention, or datastore contents. A backup of a specifically identified
  test guest to an existing PBS is permitted only when the current task
  explicitly authorizes that exact test; never delete, overwrite, or prune
  backups. pfSense, Mediacenter, HMC, and bridge infrastructure are not test
  targets.
- Keep fixtures stopped unless a test requires them and restore their state.
- The 2026-09-26 inventory marked CT921 as an intentional failure fixture;
  do not repair or reuse it unless its role is explicitly revalidated.
- The same inventory marked CT930 and several older guests
  `UNKNOWN_DO_NOT_TOUCH`; treat those labels as historical and re-establish
  purpose, identity, and authorization before any contact.

## Repository-owned source verification

The file-by-file inventory is maintained in [`tests/manifest.json`](tests/manifest.json);
field meanings and execution boundaries are summarized in
[`tests/TEST_MANIFEST.md`](tests/TEST_MANIFEST.md). New files under `tests/`
must be classified there. Entries marked H are unresolved and are not eligible
for automatic execution. Documentation and golden/config fixtures are catalogued
as resources rather than executed as tests.

Run `bash scripts/verify.sh` for the bounded, repository-owned source-test
entrypoint. It compiles the native Web UI source, checks the core shell
entrypoints with `bash -n`, then invokes the manifest runner for the explicitly
approved `verify-python` and `verify-shell` groups. The manifest is the only
test-selection source; adding a file without classifying it makes verification
fail. The runner validates safety metadata and required command dependencies
before execution, uses the manifest's stable order and per-test timeout, and
continues after an individual failure while preserving a failed overall result.

The runner captures stdout and stderr separately for every test and prints a
status, elapsed time, and exit code where applicable. A machine-readable report
can be written outside the repository with, for example,
`python3 scripts/test-runner.py --group verify-python --group verify-shell
--json-report /tmp/uu-verify.json`. The runner rejects report paths inside the
repository. It does not execute manual, live, mutating, or unclassified groups.

The verifier sets `PYTHONDONTWRITEBYTECODE=1` and does not invoke host-control,
guest-control, package-manager, deployment, or network commands itself. The
selected fixtures use local mocks and loopback-only test servers where needed;
live-cluster and end-to-end lab tests remain outside this entrypoint. The
current complete source suite remains the broader regression gate. Each
automatically selected fixture uses its manifest-declared timeout (currently
30–300 seconds); manually reviewed or live entries do not receive an automatic
timeout because they are not selected by this runner. The PowerShell worker
fixture always checks generated-worker safety. Local runs may omit `pwsh`, in
which case the parser subtest reports an explicit skip; set
`UU_REQUIRE_PWSH=true` to make its absence a failure. The GitHub regression
workflow sets that mode and verifies actual parser-pass output, so a skipped
PowerShell parser cannot count as a CI pass. This parser check is not a Windows
guest or live Windows updater acceptance test.

For Linux source verification, the declared direct test commands are Bash,
Python 3, Git, jq, Node.js, `stty`, `tee`, and `timeout`, plus fixture-declared
utilities such as `grep` and `mktemp`; the separate repository validation
checklist also requires ShellCheck 0.11.0. The GitHub regression workflow uses
the GitHub-hosted `ubuntu-24.04` image and requires `pwsh` for its parser test.
It prints the versions of its required tools and derives the selected test
count from the validated manifest. PTY fixtures need Linux
PTY support and readable `/proc` process state. Loopback fixtures need local
loopback bind and connect permission, but no external network. The selected
suite declares no root requirement and performs no real system mutation;
package, SSH, Proxmox, and other system boundaries are represented by local
fixtures. Standard utilities used by the shell tests are also required. The
repository does not currently pin minimum Bash, Python, or Node.js versions.

## GitHub regression workflow

`.github/workflows/regression-tests.yml` runs the same manifest-based
`bash scripts/verify.sh` entrypoint on pushes and pull requests targeting
`develop`, `beta`, or `master`, and on manual dispatch. It uses a GitHub-hosted
Ubuntu 24.04 runner, a 20-minute job limit, no test parallelism or retries, and
read-only repository contents permission. Checkout does not persist Git
credentials. ShellCheck remains in its existing separate workflow; this job
does not replace that lint check or run live/private test-lab scenarios.

The workflow writes its JSON report and complete verify log only under the
runner temporary directory. It uploads those two explicit files for seven
days, including on failure when available. A report-summary step fails closed
if the report is absent, invalid, incomplete, contains any non-PASS result, or
lacks evidence that the PowerShell parser actually ran and passed. The runner's
exit status remains authoritative; the summary does not convert a failed test
run to success. No secrets or private runner access are used.

The current inventory has 307 files, with 56 Python and 226 shell test files
selected by the two verification groups (282 total). Four known harnesses
remain classified `G` and outside automatic execution. The sporadic PTY socket
read failure observed during review was not reproduced in the recorded
repeated runs; its cause is unknown. These automated results do not replace
private live-cluster acceptance.

This entrypoint is an Ultimate Updater adaptation of the source-only testing
proposal and implementation direction from X1/X1pheR in Issue #375 and PR
#376. Reach, deployment, release, artifact, and downstream workflow logic is
not included.

## Historical lab snapshot

The 2026-09-26 audit recorded 29 stopped 9xx guests across the then-observed
cluster. This is a historical inventory snapshot, not current live state or
authorization; re-discover every target under the safety rules above before
any test. The most important candidate roles at that time were:

| Fixture | Role |
| --- | --- |
| CT910 | Debian APT/check/filter |
| CT914 | Alpine APK |
| CT916 | Arch Pacman |
| CT918 | Fedora DNF |
| CT920 | Test-2 remote-node Debian guest |
| CT921 | intentional failure |
| CT927 | External-only Debian 13 APT |
| CT928 | Test-2 remote Debian APT guest |
| CT930 | Test-3 additional-node guest; SSH was unverified in the historical snapshot |
| VM971/978 | Linux QGA; 978 is the healthy SSH/QGA reference |
| VM980 | Rocky 10 / #256 investigation; not a passing reference |
| VM983 | Test-2 Debian VM/QGA |
| CT984 | Rocky/CentOS DNF candidate |

That historical inventory also included CT926 and VM972 templates and CT900,
CT913, CT923 and CT924 Community-Scripts fixtures. No guest was deleted during
the audit because unique, stopped, and legacy fixtures could not all be
classified with sufficient confidence. Current membership and guest ownership
must be rechecked before any use; old Test-3 entries do not authorize contact.

For the complete reset procedure, External-only selection rules, capability
gaps, cleanup policy and addition/removal rules, use TEST_LAB.md.
