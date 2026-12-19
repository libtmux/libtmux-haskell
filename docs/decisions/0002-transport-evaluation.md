# 0002: Transport evaluation (`pidfd_spawn` vs `tmux -C`)

Status: Accepted (2026-12-19)

## Context

Every public RPC currently spawns a short-lived `tmux -u -N -S <socket>` client
under Linux `pidfd` supervision. We evaluated whether pooling a persistent
`tmux -C attach-session` control-mode client reduces RPC latency without
breaking existing hook isolation, mutation attribution, cancellation, empty
daemon, client-observation, or raw-byte `argv[]` guarantees.

## Evidence (tmux 3.4, WSL2 aarch64 Linux)

### Raw protocol latency (25 samples each, 50-op burst)

Measurements below come from two ad-hoc Python subprocess probes (not checked
into the repository) against private sockets on WSL2 aarch64 Linux (tmux 3.4),
excluding Haskell graph decoding and forcing. Ratios are computed from
unrounded medians.

| Workload | Single-shot median (total) | Persistent `-C` median (total) | Median ratio |
| --- | ---: | ---: | ---: |
| 1/3/6 capture | 3.88 ms (107.2 ms) | 0.04 ms (1.0 ms) | 104.6x |
| 5/25/75 capture | 4.78 ms (125.9 ms) | 0.19 ms (5.9 ms) | 24.7x |
| 15/80/250 capture | 5.35 ms (155.6 ms) | 0.43 ms (15.7 ms) | 12.6x |
| 50 `select-pane -T` | 3.34 ms (178.6 ms) | 0.03 ms (3.2 ms) | 96.3x |

Total elapsed time on the 50-operation burst fell from 178.6 ms to 3.2 ms
(55.8x faster). In a separate Round 2 probe run under heavier host load, a
single `;`-separated batched `tmux` invocation executing 50 `select-pane -T`
commands (25 trials) took 9.04 ms median (p95 16.60 ms, max 29.79 ms) compared
to 481.7 ms total for 50 separate spawns in that same run (53.3x faster),
with zero attached clients and preserved `execve` `argv[]` bytes. (Literal
`;` tokens would need escaping as `\;`, and mid-batch failures or hooks still
complicate per-command attribution.)

### Contract probes on persistent `tmux -C`

1. **Hook output shifts naive framing.** With
   `set-hook -g after-display-message 'display-message -p EXTRA_HOOK_LINE'`,
   `display-message -p CLEAN_REPLY` emitted:
   ```text
   %begin 1797651171 341 1
   CLEAN_REPLY
   %end 1797651171 341 1
   %begin 1797651171 342 0
   EXTRA_HOOK_LINE
   %end 1797651171 342 0
   ```
   A naive reader consumes the extra `flags=0` block as the next command's
   reply, shifting every subsequent response and hiding the next command's
   error.
2. **Hook errors arrive unframed.** With
   `set-hook -g after-rename-window 'run-shell -C missing-hook-cmd'`,
   `rename-window -t @0 RENAMED_OK` emitted:
   ```text
   %begin 1797651171 347 1
   %end 1797651171 347 1
   %begin 1797651171 348 0
   %end 1797651171 348 0
   %window-renamed @0 RENAMED_OK
   unknown command: missing-hook-cmd
   ```
   The window renamed and the hook error appeared after `%end 347 1`, outside
   any `%error` guard. Even a `flags`-aware parser cannot reliably attribute
   `MutationRejected` versus `MutationAppliedWithErrors` over `-C`.
3. **Client observation pollution.** While `-C attach-session` was open,
   `list-clients` reported `client-2533544:1:s0` and `session_attached` rose
   from `0` to `1`. Both returned to empty/`0` after detach.
4. **Zero-session incompatibility.** Running `-C attach-session` against a
   daemon started with `start-server` (no sessions) exited `1` with
   `no server running on <socket>`.
5. **Cancellation coupling.** tmux processes a control client's commands in a
   single FIFO queue, so aborting one timed-out RPC without disrupting sibling
   commands requires tearing down the shared client and abandoning in-flight
   responses.
6. **Raw-byte `argv[]` loss.** Commands over `-C` go through text-line
   parsing and escaping rather than kernel `execve` argument vectors.

## Decision

Retain per-RPC `pidfd_spawn` as the default transport. Do not pool persistent
`tmux -C` clients for general RPCs while those contract failures exist.
Batched `;`-separated `pidfd_spawn` invocations remain a candidate future
optimization for multi-op workflows because they eliminate spawn overhead
without polluting `list-clients`, breaking empty daemons, or sacrificing
`argv[]` byte fidelity (at the cost of escaping literal `;` and designing
per-command attribution on mid-batch failures).

## Consequences

- `LibTmux.Control` stays dedicated to opt-in notification streams and callers
  that explicitly accept control-mode attachment semantics.
- Capture and mutation latency continues to reflect one supervised client per
  RPC; see [performance](../performance.md) for the 25-sample and 50-op burst
  measurements.
