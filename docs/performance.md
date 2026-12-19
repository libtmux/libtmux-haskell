# Measure capture cost

The benchmark times serial calls to `capture` (including decoding, graph
validation, indexes and forcing) and an optional sequential `setPaneTitle`
burst. Each capture uses the default two-second timeout. Daemon setup, graph
construction, occurrence counting and teardown run outside the measured
interval.

Run from a provisioned checkout. The driver builds the benchmark, runs three
capture workloads (25 samples each by default) and a 50-operation sequential
burst, and writes raw CSV samples, host context and a JSON summary to a new
output directory.

```console
$ uv run scripts/capture_benchmark/capture_benchmark.py \
    --tmux "$(command -v tmux)" \
    --samples 25 \
    --burst-ops 50 \
    --output .cache/capture-benchmark
```

Repeat `--tmux` to compare binaries in one sweep. Pass `--burst-ops 0` to skip
the mutation burst. Benchmarks stay out of routine tests.

- The [Haskell harness](../bench/Capture.hs) builds the graph using the public
  API inside `withOwnedServer`. The [driver](../scripts/capture_benchmark/capture_benchmark.py)
  checks each sample and records a case after the scope returns.
- Medium and large cases link three physical windows across sessions. Every
  case keeps two appearances of the initial window.

## Expanded run (December 2026, WSL2 aarch64 Linux)

The December 19 run used an `-O1` build, one RTS capability, 25 samples per
capture workload and 50 sequential `setPaneTitle` mutations on tmux 3.4
under WSL2 aarch64 Linux (host load average ~36; do not compare raw numbers
directly to the November x86-64 run). Every case completed with its private
daemon retired.
[Raw samples and source hashes](../bench/results/capture-2026-12-19.json)

| Workload | Sessions | Physical windows | Physical panes | Min | Median | p95 | Max |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| small (n=25) | 1 | 3 | 6 | 4.5 ms | 10.7 ms | 19.9 ms | 20.6 ms |
| medium (n=25) | 5 | 25 | 75 | 21.6 ms | 35.2 ms | 49.0 ms | 87.9 ms |
| large (n=25) | 15 | 80 | 250 | 33.9 ms | 74.8 ms | 127.5 ms | 158.3 ms |
| burst-50 (`setPaneTitle`) | 1 | 1 | 1 | 3.6 ms | 9.7 ms | 19.0 ms | 25.8 ms |

Total elapsed time for the 50-operation sequential burst was 547.1 ms.

For why per-RPC `pidfd_spawn` is retained over persistent `tmux -C` pooling
despite lower raw latency on `-C`, see
[ADR 0002](decisions/0002-transport-evaluation.md).

## x86-64 reference run (November 2026)

The November 19 run used an `-O1` build, one RTS capability, a four-core CPU
quota and an 8 GiB memory cap on a shared Linux host. Every case completed
with its private daemon retired. Each row includes five samples, starting
with the first capture in the scope.
[Raw samples and source hashes](../bench/results/capture-2026-11-19.json)

| tmux | Sessions | Physical windows | Physical panes | Median capture | Maximum capture |
| --- | ---: | ---: | ---: | ---: | ---: |
| 3.3a | 1 | 3 | 6 | 7.7 ms | 14.3 ms |
| 3.3a | 5 | 25 | 75 | 22.5 ms | 32.1 ms |
| 3.3a | 15 | 80 | 250 | 52.6 ms | 56.3 ms |
| 3.8 | 1 | 3 | 6 | 8.0 ms | 20.2 ms |
| 3.8 | 5 | 25 | 75 | 27.2 ms | 29.7 ms |
| 3.8 | 15 | 80 | 250 | 60.7 ms | 65.2 ms |

A second run of the same executable produced case medians from 3.5 ms to
40.2 ms. The JSON records elapsed and acquisition-interval nanoseconds,
Haskell process CPU time, cardinalities, binary hashes and host state. Use
those fields to compare measurements across runs.
[November 8 historical receipt](../bench/results/capture-2026-11-08.json)
