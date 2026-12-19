# 0006: GHC 9.12–9.14 compatibility floor

Status: Accepted (2026-12-19)

## Context

All packages previously pinned `cabal-version: 3.18` and `base >=4.22 && <4.23`
(GHC 9.14 only). Widening to GHC 9.10 (`base-4.20`) was evaluated first, but
verification against Hackage exports showed two blocking gaps without CPP
shims:

1. `tryWithContext`, `catchNoPropagate`, and `rethrowIO` were introduced in
   `base-4.21.0.0` (GHC 9.12), not `base-4.20.0.0`. They are called across
   31 files in `internal/`, `workspace/`, `examples/`, `test/`, and
   `test-support/` (plus Haddock mentions in `src/LibTmux/Recovery.hs`).
2. `System.OsString.Posix.fromBytestring` was introduced in
   `os-string-2.0.6` (GHC 9.10.1 bundles `2.0.2`; GHC 9.12.2 bundles `2.0.7`).

## Decision

Set the compatibility floor to **GHC 9.12–9.14** with zero CPP, zero shims,
and zero warning suppressions:

- `cabal-version: 3.12` (minimum for `GHC2024`).
- `base >=4.21 && <4.23` and matching GHC 9.12.2 boot-library lower bounds
  (`bytestring >=0.12.2`, `containers >=0.7`, `deepseq >=1.5.1`,
  `directory >=1.3.9`, `filepath >=1.5.4`, `os-string >=2.0.7`,
  `process >=1.6.25`, `stm >=2.5.3`, `text >=2.1.2`, `time >=1.14`,
  `unix >=2.8.6`).
- Verify `cabal build all --project-file=cabal.project.ci --enable-tests
  --disable-documentation` plus `specs` and `unit` on GHC 9.12.2 in CI
  (`CI/GHC compatibility (9.12.2)`).

## Consequences

- Consumers on GHC 9.12 and GHC 9.14 build from the same source.
- Supporting GHC 9.10 would require either CPP exception-context shims and
  `os-string >=2.0.6` or removing `tryWithContext`/`catchNoPropagate`/
  `rethrowIO` calls; that trade-off is rejected.
