# Architecture decisions

- [0001: Native domain model][adr-0001] — detached snapshots, opaque IDs,
  checked scalars, and typed queries.
- [0002: Transport evaluation][adr-0002] — empirical probe retaining per-RPC
  `pidfd_spawn` over persistent `tmux -C` pooling.
- [0003: Unified exception hierarchy][adr-0003] — nesting operational errors
  under `TmuxException` and unifying pure errors.
- [0004: Linux `aarch64` support][adr-0004] — generic Linux syscalls in
  `guardian.c` and the internal backend seam.
- [0005: Indexed queries and selective fetch][adr-0005] — `O(log n + k)`
  relation lookup, `FetchPlan`, and 28 MiB capture reserves.
- [0006: GHC 9.12–9.14 floor][adr-0006] — why `base >=4.21` and
  `os-string >=2.0.7` form the zero-CPP floor.

[adr-0001]: 0001-native-domain-model.md
[adr-0002]: 0002-transport-evaluation.md
[adr-0003]: 0003-unified-exception-hierarchy.md
[adr-0004]: 0004-linux-backend-seam-aarch64.md
[adr-0005]: 0005-query-indexing-selective-fetch.md
[adr-0006]: 0006-ghc-9-12-floor.md
