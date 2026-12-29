# Contributing

The native core provides owned and borrowed server scopes, typed graph
queries, pane operations, and bounded control notifications. The
[status guide](../docs/status.md) lists available operations and tested
configurations.

Read [AGENTS.md](../AGENTS.md) for change discipline,
[REVIEW.md](../REVIEW.md) for architecture and review rules, and
[WRITING.md](WRITING.md) for prose and commit conventions.
For Hackage account setup, candidate uploads and version-tag publication, read
[RELEASE.md](RELEASE.md).

## Package and dependency policy

This repository develops a native core. Keep the existing `libtmux-haskell`
core package at the repository root. Register any additional package explicitly
in the root `cabal.project`.
[Multi-package Cabal projects](https://cabal.readthedocs.io/en/stable/cabal-project-description-file.html#specifying-the-local-packages)
resolve local package dependencies together. An additional package depends on
the core's public API; the core must not depend on it. Add another package only
for a separate consumer boundary, dependency set or distribution requirement.
Each published package owns its metadata, tests and `CHANGELOG.md`.

Prefer the selected GHC's boot libraries, native types and ordinary `IO`.
Use `base`, `bytestring`, `containers`, `stm`, `text` and `unix` where they
fit. An external dependency must solve a concrete need with less ownership
and maintenance burden than local code, support the selected compiler, and
have a recorded purpose in the resolved dependency plan. Keep effect
frameworks optional. Keep file-format and CLI dependencies out of the
core; keep test libraries out of runtime dependencies. Do not replace
working scoped concurrency or process code merely to reduce a dependency
count. Qualify cancellation and cleanup before changing those boundaries.

## Toolchain

Follow [Cabal's dependency-range guidance](https://cabal.readthedocs.io/en/stable/cabal-package-description-file.html#build-depends)
and the [Package Versioning Policy](https://pvp.haskell.org/) for package API
bounds. Retain compatible ranges rather than exact dependency pins. Record only
actually exercised compilers in `tested-with`; Cabal treats that field as test
metadata, not a solver constraint. Keep reproducibility pins in the toolchain
file and project configuration.

Use a current GHC and Cabal that satisfy the
[package bounds](../libtmux-haskell.cabal).
The package declares its language edition and dependency minimums there.
[.tool-versions](../.tool-versions) records the exact configuration exercised
by CI; it does not restrict users to those patch versions.

Install the tools with [GHCup](https://www.haskell.org/ghcup/install/) or your
existing tool manager. Select the recorded pins when reproducing a CI failure.
Confirm the active tools before checking the package:

```console
$ ghc --numeric-version
```

```console
$ cabal --numeric-version
```

Keep support claims separate from test evidence. Newer versions that satisfy
the package bounds are allowed; a successful run on one configuration does
not establish that every newer version has been tested. Installation and
dependency downloads happen before timed checks.

## Checks

Download and build dependencies before timed checks:

```console
$ cabal build all --only-dependencies
```

Run public specifications and properties without network access. Strict mode
rejects pending/focused examples and empty selections:

```console
$ cabal test specs \
    --offline \
    --test-show-details=direct \
    --test-options='--strict --fail-on=empty'
```

Run the Tasty unit tree, including direct QuickCheck graph properties:

```console
$ cabal test unit --offline --test-show-details=direct
```

The two runners have separate executables. Read [testing](TESTING.md)
for specification authoring, generation/shrinking, and suite assembly.

For bug fixes and behavioral changes, confirm test bite after the fix passes by
temporarily reverting production sources to `origin/master` (or
`<pre_fix_head>` when fixing a defect introduced earlier in the same pull
request) while keeping `test/` and `workspace/test/` at `HEAD`, verifying the
regression suite fails (substitute `specs` or `integration` when the new test
lives there), and restoring `HEAD`:

```console
$ git diff --name-only --diff-filter=A origin/master..HEAD \
    -- src internal cbits workspace/src | \
    while IFS= read -r path; do rm -f -- "$path"; done && \
  git restore --source=origin/master --worktree \
    -- src internal cbits workspace/src && \
  ! cabal test unit --offline --test-show-details=direct && \
  git restore --source=HEAD --worktree \
    -- src internal cbits workspace/src
```

Support scripts live in `scripts/<name>/` with a README and `tests/`, as
[SCRIPTS.md](SCRIPTS.md) requires. They are typed Python 3.12 or newer with
PEP 723 inline metadata, run with `uv run`. `scripts/pyproject.toml` and
`scripts/uv.lock` pin pytest, ruff and ty for these checks only; the Haskell
package has no Python dependency. They need uv 0.9.17 or newer, which reads
the relative `exclude-newer` cutoff in `scripts/pyproject.toml`. Only ty and
ruff are exempt from the three-day cutoff. CI runs these checks
on Python 3.12. Provision the tools before timed checks:

```console
$ uv sync --project scripts --python 3.12 --locked
```

Run the format, lint and type checks with uv.

```console
$ uv run --project scripts --python 3.12 --locked ruff format --check scripts
```

```console
$ uv run --project scripts --python 3.12 --locked ruff check scripts
```

```console
$ uv run \
    --project scripts \
    --python 3.12 \
    --locked \
    ty check \
    --project scripts \
    --error-on-warning \
    scripts
```

Run every script's fixture-based tests and doctests without network access:

```console
$ uv run --project scripts --python 3.12 --locked --offline pytest scripts
```

Check the example catalogue, displayed source/output and local guide links in
the working tree, without compiling or contacting a server. The `pytest`
command above runs this check's regression cases, which introduce deliberate
documentation defects into disposable copies:

```console
$ uv run scripts/check_docs/check_docs.py
```

Run the exact documented checkout commands after provisioning. The outer
check compares exit status, stdout and stderr:

```console
$ uv run scripts/check_docs/check_docs.py --run
```

Run the outer integration tier against an explicitly selected tmux binary.
These tests start real daemons and check teardown:

```console
$ LIBTMUX_TEST_TMUX="$(command -v tmux)" cabal test integration \
    --offline \
    --test-show-details=direct
```

Check public record access, scalar types and typed queries with positive and
intended negative compilation cases in the outer tier. The check builds the
library, then verifies the specific GHC diagnostic rather than accepting any
compiler failure:

```console
$ uv run scripts/check_types/check_types.py
```

Check package metadata:

```console
$ cabal check
```

Build API documentation after provisioning its dependency variants. Cabal
gives documentation-enabled dependencies separate store identities; this
step supplements the ordinary dependency build above:

```console
$ cabal build all --enable-documentation --only-dependencies
```

```console
$ cabal haddock lib:libtmux-haskell --offline
```

Prepare the separate native browser copy and its local-link/digest report.
The output directory must be new:

```console
$ uv run scripts/prepare_haddock/prepare_haddock.py \
    dist-newstyle/haddock-prepared \
    --build-plan dist-newstyle/cache/plan.json
```

The [API guide](../docs/api.md) explains the navigation corrections and
qualification limits. Run the fast artifact regression suite:

```console
$ uv run \
    --project scripts \
    --python 3.12 \
    --locked \
    --offline \
    pytest scripts/prepare_haddock
```

Create the source archive for isolated consumer verification:

```console
$ cabal sdist all
```

Build and execute every declared consumer and the public Haddock examples
from the archive outside the checkout:

```console
$ uv run scripts/check_sdist/check_sdist.py
```

Check whitespace in tracked changes:

```console
$ git diff --check
```

Review new, untracked files directly; `git diff` does not inspect them.
Check staged changes before committing:

```console
$ git diff --cached --check
```

Check relative documentation links, the `CLAUDE.md` symlink target, and the
actual changed tree. Report `PASS`, `FAIL`, `PARTIAL`, or `UNVERIFIED` with
the commands and whole-command times. Passing a subset of tests does not
qualify the complete library or compatibility matrix.

## Shared documentation

The [docs workflow](workflows/docs.yml) builds these docs with the
`libtmux/docs` action, pinned to a full commit, and publishes them at
[libtmux.org/haskell](https://libtmux.org/haskell/). A push to `master`
publishes, and so does a `v*` release tag, so that the install commands
name the new release. Both build the newest `master`. A pull request is
built and checked, never published.

To check another branch without publishing it, run the workflow there:

```console
$ gh workflow run docs.yml --ref BRANCH
```

The site holds one copy of these docs, and each publication replaces it.
Only `master` and release tags can use the `docs` environment, which holds
the publishing role. After a publication, read `build-provenance.json` at
that address: it names the commit the pages were built from.

## Test loops

Time each command from startup through setup and cleanup. Libraries should
aim for the stretch budgets.

| Loop | Budget | Stretch | Scope |
| --- | --- | --- | --- |
| Inner | Under 5 seconds | Under 2 seconds | Tests for changed code |
| Mid | Under 30 seconds | Under 10 seconds | Unit suites, lint, generated-file checks |
| Outer | Under 5 minutes | Under 60 seconds | Type checks, builds, integration, matrices |

Run the inner loop after edits, the mid loop before handoff, and the outer
loop before commits or pull requests. Keep network access, installations,
production builds, browser launches, sleeps, and broad scans out of the
inner and mid loops.

Treat timeouts or waits over one second as structural bugs. Investigate
them and use events or subscriptions instead of sleeps. Tag slow checks
with a one-line reason and place them in the outer loop. Fix an over-budget
loop before adding tests; do not raise its budget.

Benchmarks are a separate tier: under ten minutes per run and under one
hour for a sweep. Reduce workload sizes when needed. The capture benchmark
driver is `scripts/capture_benchmark`; [performance](../docs/performance.md)
describes how to run it.

## Testing tmux behavior

tmux tests and examples must use an isolated server. Give each run
a unique socket and temporary directory with a `libtmux-haskell-` prefix.
The integration and archive runners establish `withSandbox` before starting
workers. It clears `TMUX`, `TMUX_PANE`, `LIBTMUX_SOCKET` and
`LIBTMUX_SOCKET_PATH`, and exports the same private, owner-only directory as
`TMUX_TMPDIR` and `LIBTMUX_TEST_SANDBOX`. The fixture refuses a missing marker
and keeps every socket path under 100 bytes. Address the owned socket
explicitly.

Clean up only the server, clients, processes, and files owned by that run,
including after failure or cancellation. Verify that the owned server exits.
Never use or stop the default tmux server.

The fixture owns a foreground `tmux -D` process. It is not a public startup
API contract.

- Start: the fixture waits for socket readiness through filesystem events. This
  test setup disables tmux's ordinary empty-server exit policy. It starts
  `/bin/cat -` directly and observes that initial pane process's exit through a
  Linux pidfd after daemon teardown.
- Ownership: the fixture starts the daemon and every client used by `command`
  and `withAttachedClient` with `pidfd_spawnp` (glibc 2.39 or newer). It holds
  the pidfd the kernel creates with each child, signals and collects only
  through that pidfd, and waits on private duplicates. No signal reaches a
  recycled PID, no wait uses a recycled descriptor number and no other child
  is reaped. Nothing else in the test process may reap children it did not
  start.
- Retirement: the fixture sends SIGTERM, then SIGKILL, waiting at most two
  seconds after each. A daemon or client that survives both stays owned, with
  its pidfd open and its fixture's directory in place.
- Runner guard: retirement writes nothing, so the integration runner and the
  archive consumer each end through `guardRetained`, which exits 3 and names any
  owner left.
- Requirements: the exit watch needs `pidfd_open` support (Linux 5.3 or newer).
  The private process suite additionally requires the
  [atomic-launch host operations](https://github.com/libtmux/libtmux-haskell/blob/master/docs/contracts/process.md#launch-and-host-requirements).

Callback success, failure and cancellation are covered. Startup checkpoints
also cover cancellation before session dispatch and after its response but
before pane tracking. A waiting after-new-session hook also covers cancellation
after creation/output but before command-client completion. Separate test-owned
pidfds observe the original pane's exit. A client's output and error pipes are
drained concurrently by readers that are joined before retirement closes the
pipes, and a client's failure, cancellation and refused start keep the
caller's exception. Earlier daemon
acquisition, cancellation before creation or its first output, and additional
descendants remain separate qualification work. No numeric PID is used to
signal a pane.

Private socket-pin cases also require writable `/dev/shm` on a different
filesystem from `/tmp` for the cross-device refusal check. They create and
remove only owned directories there. The fixture, scalar decoder and pin
checks are prerequisites; passing them does not qualify public commands,
byte-safe process arguments, bootstrap or runtime child ownership.

Record the exact tmux version and platform for each check. The required
support floor is tmux 3.3a on Linux x86_64 and aarch64, with no upper bound.
Routine CI tests 3.3a and 3.8, the newest release tested; intermediate and newer
releases are admitted but not run. Capability-specific flags do not raise the
floor.
Retain earlier intermediate results as evidence without adding those releases
to routine CI. Test admission of newer and intermediate releases and rejection
below the floor separately. Parser tests with synthetic tokens check admission
only; qualify a release with its released binary.
