# 0005: Pre-indexed queries, selective fetch, and concurrent captures

Status: Accepted (2026-12-18)

## Context

Two relational query descriptors (`window.windowLinks` and `session.clients`)
previously scanned full collections on every traversal. `Q.fetch` always
captured the complete graph (including windows, panes, links, and clients),
even for `limit 0` or standalone `serverInfo`/`sessions` queries. In a
shared `Runtime`, a 64 MiB construction reservation restricted ordinary
admission to one complete capture at a time.

## Decision

1. Pre-index `windowLinksByWindow` on `EntityGraph` (`linksForWindow`) and
   attached clients by session on `Snapshot` (`clientsForSession`),
   preserving original order and multiplicity for `O(log n + k)` traversal.
2. Add selective `serverInfoFormat`/`decodeServerInfo` and
   `sessionsFormat`/`decodeSessions` wire profiles reusing
   `Graph.validateServerInfo` and `Graph.validateSession`.
3. Dispatch `LibTmux.Query.fetch` through a row-typed `FetchPlan` GADT:
   - `limit 0` returns `Right []` without tmux IO after validating evaluator
     support, daemon version, and handle liveness (`ServerClosed`).
   - Relationship-free `serverInfo` and `sessions` queries acquire only the
     corresponding selective profile.
   - All other queries capture one complete snapshot.
4. Set `captureReserveBytes = 28 * 1024 * 1024` (28 MiB) inside the 128 MiB
   `Budget` (~119.75 MiB ordinary limit after reserving ~8.25 MiB for
   inspection):
   - Three active captures consume `3 * ~36.25 MiB = ~108.75 MiB`.
   - A fourth capture is rejected synchronously at admission before reserving
     child credit (`4 * ~32.00 MiB = ~128.00 MiB > ~119.75 MiB`), preventing
     4-way burst over-admission.

## Consequences

- Query traversal no longer rescans full collections for links or clients.
- `limit 0` and metadata/session-only `Q.fetch` calls avoid full captures.
- Up to three concurrent complete captures run safely in one `Runtime`.
