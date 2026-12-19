"""Pure unit tests for transport_probe helpers."""

import hashlib
import subprocess
from pathlib import Path

import pytest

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


def test_git_revision_returns_commit_sha(monkeypatch: pytest.MonkeyPatch) -> None:
    """Repository revision helper strips whitespace from ``git rev-parse HEAD``."""
    expected = "1af4c01077055edf5104995e9eb06c5f66a8d589"
    seen: list[list[str]] = []

    def fake_output(args: list[str], **_kwargs: object) -> str:
        seen.append(args)
        return f"{expected}\n"

    monkeypatch.setattr(probe.bounded, "output", fake_output)
    assert probe.git_revision() == expected
    assert seen == [["git", "rev-parse", "HEAD"]]


def test_probe_zero_session_raises_on_start_server_failure(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """Nonzero ``start-server`` exits loudly without calling ``kill-server``."""
    calls: list[tuple[tuple[str, ...], bool]] = []

    def fake_cmd(
        _binary: str, _sock: str, *args: str, allow_start: bool = False
    ) -> subprocess.CompletedProcess[bytes]:
        calls.append((args, allow_start))
        return subprocess.CompletedProcess(args, 1, b"", b"start failed")

    monkeypatch.setattr(probe, "_cmd", fake_cmd)
    with pytest.raises(RuntimeError, match="start failed"):
        probe._probe_zero_session("/usr/bin/tmux", "/tmp/fake-sock")
    assert calls == [(("start-server", ";", "set-option", "-s", "exit-empty", "off"), True)]


def test_probe_zero_session_raises_on_list_sessions_failure(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """Nonzero ``list-sessions`` exits loudly and still kills the test server."""
    calls: list[tuple[str, ...]] = []

    def fake_cmd(
        _binary: str, _sock: str, *args: str, allow_start: bool = False
    ) -> subprocess.CompletedProcess[bytes]:
        del allow_start
        calls.append(args)
        if args == ("list-sessions",):
            return subprocess.CompletedProcess(args, 1, b"", b"list failed")
        return subprocess.CompletedProcess(args, 0, b"1234\n", b"")

    monkeypatch.setattr(probe, "_cmd", fake_cmd)
    with pytest.raises(RuntimeError, match="list failed"):
        probe._probe_zero_session("/usr/bin/tmux", "/tmp/fake-sock")
    assert ("kill-server",) in calls


def test_probe_zero_session_records_live_empty_server_reply(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """Records live server metadata, verifies argv, and kills the server."""
    calls: list[tuple[tuple[str, ...], bool]] = []
    run_calls: list[list[str]] = []

    def fake_cmd(
        _binary: str, _sock: str, *args: str, allow_start: bool = False
    ) -> subprocess.CompletedProcess[bytes]:
        calls.append((args, allow_start))
        if args == ("list-sessions",):
            return subprocess.CompletedProcess(args, 0, b"", b"")
        if args == ("display-message", "-p", "#{pid}"):
            return subprocess.CompletedProcess(args, 0, b"4242\n", b"")
        return subprocess.CompletedProcess(args, 0, b"", b"")

    def fake_run(args: list[str], **_kwargs: object) -> subprocess.CompletedProcess[bytes]:
        run_calls.append(args)
        return subprocess.CompletedProcess(
            args,
            1,
            b"%begin 1 2 0\nno sessions\n%error 1 2 0\n%exit\n",
            b"",
        )

    monkeypatch.setattr(probe, "_cmd", fake_cmd)
    monkeypatch.setattr(probe.bounded, "run", fake_run)
    assert probe._probe_zero_session("/usr/bin/tmux", "/tmp/fake-sock") == {
        "serverAlive": True,
        "listSessionsExitCode": 0,
        "listSessionsStderr": "",
        "sessionCount": 0,
        "exitCode": 1,
        "stdoutLines": ["%begin 1 2 0", "no sessions", "%error 1 2 0", "%exit"],
        "stderr": "",
    }
    assert calls[0] == (("start-server", ";", "set-option", "-s", "exit-empty", "off"), True)
    assert calls[-1] == (("kill-server",), False)
    assert run_calls == [
        ["/usr/bin/tmux", "-u", "-N", "-S", "/tmp/fake-sock", "-C", "attach-session"]
    ]
