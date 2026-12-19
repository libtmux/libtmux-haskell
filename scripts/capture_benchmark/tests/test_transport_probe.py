"""Pure unit tests for transport_probe helpers."""

import transport_probe as probe


def test_spread_balances_counts() -> None:
    """Counts sum to total and differ by at most one."""
    assert probe.spread(75, 25) == [3] * 25
    assert sum(probe.spread(80, 15)) == 80
    assert max(probe.spread(80, 15)) - min(probe.spread(80, 15)) <= 1


def test_summarize_reports_percentiles_and_total() -> None:
    """Summary reports min, median, nearest-rank p95, max, and total."""
    values = [float(i) for i in reversed(range(1, 26))]
    assert probe.summarize(values) == {
        "min": 1.0,
        "median": 13.0,
        "p95": 24.0,
        "max": 25.0,
        "total": 325.0,
    }
