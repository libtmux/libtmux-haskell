"""Pure unit tests for transport_probe helpers."""

import hashlib
from pathlib import Path

import transport_probe as probe


def test_spread_balances_counts() -> None:
    """Counts sum to total and differ by at most one."""
    assert probe.spread(75, 25) == [3] * 25
    assert sum(probe.spread(80, 15)) == 80
    assert max(probe.spread(80, 15)) - min(probe.spread(80, 15)) <= 1


def test_summarize_reports_percentiles_total_and_samples() -> None:
    """Summary reports min, median, nearest-rank p95, max, total, and raw samples."""
    values = [float(i) for i in reversed(range(1, 26))]
    assert probe.summarize(values) == {
        "min": 1.0,
        "median": 13.0,
        "p95": 24.0,
        "max": 25.0,
        "total": 325.0,
        "samplesMs": values,
    }
    assert probe.summarize([4.2567]) == {
        "min": 4.257,
        "median": 4.257,
        "p95": 4.257,
        "max": 4.257,
        "total": 4.257,
        "samplesMs": [4.257],
    }


def test_sha256_file_matches_hashlib(tmp_path: Path) -> None:
    """File digest matches hashlib over the exact bytes."""
    payload = b"libtmux-transport-probe"
    target = tmp_path / "sample.bin"
    target.write_bytes(payload)
    assert probe.sha256_file(target) == hashlib.sha256(payload).hexdigest()
