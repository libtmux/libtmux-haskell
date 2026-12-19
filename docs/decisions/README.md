# Architecture decisions

- [0001: Native domain model](0001-native-domain-model.md) — detached
  snapshots, opaque IDs, checked scalars, and typed queries.
- [0002: Transport evaluation](0002-transport-evaluation.md) — empirical probe
  retaining per-RPC `pidfd_spawn` over persistent `tmux -C` pooling.
- [0003: Unified exception hierarchy and `DomainError`](0003-unified-exception-hierarchy.md)
  — nesting operational errors under `TmuxException` and unifying pure errors.
- [0004: Linux `aarch64` support and backend seam](0004-linux-backend-seam-aarch64.md)
  — generic Linux syscalls in `guardian.c` and the internal backend boundary.
- [0005: Pre-indexed queries, selective fetch, and concurrent captures](0005-query-indexing-selective-fetch.md)
  — `O(log n + k)` relation lookup, `FetchPlan`, and 28 MiB capture reserves.
- [0006: GHC 9.12–9.14 compatibility floor](0006-ghc-9-12-floor.md) — why
  `base >=4.21` and `os-string >=2.0.7` form the zero-CPP floor.
