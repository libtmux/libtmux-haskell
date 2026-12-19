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

Measurements come from the checked-in probe
[transport_probe.py](../../scripts/capture_benchmark/transport_probe.py)
against private sockets on WSL2 aarch64 Linux (tmux 3.4, host load average
~6.2 at collection time, `HEAD` `82aa176` with the updated harness),
excluding Haskell graph decoding and forcing. The
[raw JSON receipt](../../bench/results/transport-2026-12-19.json) records the
commit hash, tmux binary SHA-256, and every raw `samplesMs` array.

```console
$ uv run scripts/capture_benchmark/transport_probe.py \
    --tmux /usr/bin/tmux --samples 25 --burst-ops 50 \
    --output bench/results/transport-2026-12-19.json
```

| Workload | Single-shot median (total) | Persistent `-C` median (total) | Median ratio |
| --- | ---: | ---: | ---: |
| 1/3/6 capture | 3.657 ms (94.377 ms) | 0.132 ms (3.613 ms) | 27.7x |
| 5/25/75 capture | 3.232 ms (81.857 ms) | 0.176 ms (4.834 ms) | 18.4x |
| 15/80/250 capture | 4.196 ms (103.984 ms) | 0.249 ms (9.301 ms) | 16.9x |
| 50 `select-pane -T` | 3.039 ms (165.946 ms) | 0.136 ms (7.389 ms) | 22.4x |

In the same probe run, a single `;`-separated batched `tmux` invocation
executing 50 `select-pane -T` commands (25 trials) took 4.743 ms median
(p95 6.483 ms, max 6.902 ms) compared to 165.946 ms total for 50 separate
spawns (**35.0x** faster), with zero attached clients and preserved `execve`
`argv[]` bytes. (Literal `;` tokens would need escaping as `\;`, and
mid-batch failures or hooks still complicate per-command attribution.)

### Contract probes on persistent `tmux -C`

1. **Hook output shifts naive framing.** With
   `set-hook -g after-display-message 'display-message -p EXTRA_HOOK_LINE'`,
   `display-message -p CLEAN_REPLY` emitted:
   ```text
   %begin 1797681860 341 1
   CLEAN_REPLY
   %end 1797681860 341 1
   %begin 1797681860 342 0
   EXTRA_HOOK_LINE
   %end 1797681860 342 0
   ```
   A naive reader consumes the extra `flags=0` block as the next command's
   reply, shifting every subsequent response and hiding the next command's
   error.
2. **Hook errors arrive unframed.** With
   `set-hook -g after-rename-window 'run-shell -C missing-hook-cmd'`,
   `rename-window -t @0 RENAMED_OK` emitted:
   ```text
   %begin 1797681860 347 1
   %end 1797681860 347 1
   %begin 1797681860 348 0
   %end 1797681860 348 0
   %window-renamed @0 RENAMED_OK
   unknown command: missing-hook-cmd
   ```
   The window renamed and the hook error appeared after `%end 347 1`, outside
   any `%error` guard. Even a `flags`-aware parser cannot reliably attribute
   `MutationRejected` versus `MutationAppliedWithErrors` over `-C`.
3. **Client observation pollution.** While `-C attach-session` was open,
   `list-clients` reported `1:s0` (`client_control_mode:session_name`) and
   `session_attached` rose from `0` to `1`. Both returned to empty/`0` after
   detach.
4. **Zero-session incompatibility.** Running `-C attach-session` against a
   live daemon started with `start-server ; set-option -s exit-empty off`
   (`serverAlive: true`, `listSessionsExitCode: 0`, `sessionCount: 0`) exited
   `1` with empty stderr after emitting:
   ```text
   %begin 1797681861 333 0
   no sessions
   %error 1797681861 333 0
   %exit
   ```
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
