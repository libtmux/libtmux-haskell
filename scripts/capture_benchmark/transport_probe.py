# /// script
# requires-python = ">=3.12"
# dependencies = []
# ///
"""Reproduce single-shot, batched, and persistent tmux -C transport probes."""

import argparse
import hashlib
import json
import os
import select
import shutil
import statistics
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from typing import Any

sys.path.append(str(Path(__file__).resolve().parents[1] / "bounded"))

import bounded

ROOT = Path(__file__).resolve().parents[2]
PAYLOAD_FMT = (
    "#{S:#{session_id}:#{session_name}:#{session_attached}|}"
    "#{W:#{window_id}:#{window_name}:#{window_width}x#{window_height}|}"
    "#{P:#{pane_id}:#{pane_window}:#{pane_index}:#{pane_width}x#{pane_height}:#{pane_title}|}"
)


def spread(total: int, parts: int) -> list[int]:
    """Split ``total`` into ``parts`` balanced counts."""
    return [total // parts + (index < total % parts) for index in range(parts)]


def sha256_file(path: Path) -> str:
    """Return the lowercase SHA-256 hex digest of ``path``."""
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(65536), b""):
            digest.update(chunk)
    return digest.hexdigest()


def git_revision() -> str:
    """Return the current HEAD commit hash for the repository."""
    return bounded.output(["git", "rev-parse", "HEAD"], timeout=10, cwd=ROOT).strip()


def summarize(samples_ms: list[float]) -> dict[str, Any]:
    """Compute min, median, nearest-rank p95, max, total, and raw samples in ms."""
    ordered = sorted(samples_ms)
    p95_index = max(0, min(len(ordered) - 1, int(0.95 * len(ordered) + 0.999999) - 1))
    return {
        "min": round(ordered[0], 3),
        "median": round(statistics.median(ordered), 3),
        "p95": round(ordered[p95_index], 3),
        "max": round(ordered[-1], 3),
        "total": round(sum(ordered), 3),
        "samplesMs": [round(sample, 3) for sample in samples_ms],
    }


def _cmd(
    binary: str, sock: str, *args: str, allow_start: bool = False
) -> subprocess.CompletedProcess[bytes]:
    flags = ["-u", "-S", sock] if allow_start else ["-u", "-N", "-S", sock]
    return bounded.run(
        [binary, *flags, *args],
        check=False,
        capture_output=True,
        timeout=10,
    )


def _build_graph(binary: str, sock: str, sessions: int, windows: int, panes: int) -> None:
    targets: list[str] = []
    for s_idx, wc in enumerate(spread(windows, sessions)):
        out = _cmd(
            binary,
            sock,
            "new-session",
            "-d",
            "-s",
            f"s{s_idx}",
            "-x",
            "200",
            "-y",
            "60",
            "-P",
            "-F",
            "#{pane_id}",
            "/bin/cat",
            "-",
            allow_start=(s_idx == 0),
        )
        if out.returncode != 0:
            raise RuntimeError(out.stderr.decode(errors="replace"))
        targets.append(out.stdout.decode().strip())
        for _ in range(wc - 1):
            wout = _cmd(
                binary,
                sock,
                "new-window",
                "-d",
                "-t",
                f"s{s_idx}",
                "-P",
                "-F",
                "#{pane_id}",
                "/bin/cat",
                "-",
            )
            if wout.returncode != 0:
                raise RuntimeError(wout.stderr.decode(errors="replace"))
            targets.append(wout.stdout.decode().strip())
    for target, pc in zip(targets, spread(panes, windows), strict=True):
        for _ in range(pc - 1):
            sout = _cmd(binary, sock, "split-window", "-d", "-h", "-t", target, "/bin/cat", "-")
            if sout.returncode != 0:
                raise RuntimeError(sout.stderr.decode(errors="replace"))


class ControlClient:
    """Minimal tmux -C client for protocol latency and framing probes."""

    def __init__(self, binary: str, sock: str, *, read_initial: bool = True) -> None:
        self.proc = bounded.popen(
            [binary, "-u", "-N", "-S", sock, "-C", "attach-session"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
        )
        assert self.proc.stdout is not None
        assert self.proc.stdin is not None
        self.fd = self.proc.stdout.fileno()
        self.buf = bytearray()
        if read_initial:
            try:
                self.read_block(timeout=5.0)
            except BaseException:
                self.close()
                raise

    def _readline(self, timeout: float) -> bytes:
        deadline = time.monotonic() + timeout
        while True:
            idx = self.buf.find(b"\n")
            if idx != -1:
                line = bytes(self.buf[: idx + 1])
                del self.buf[: idx + 1]
                return line
            rem = deadline - time.monotonic()
            if rem <= 0:
                raise TimeoutError("control readline timed out")
            ready, _, _ = select.select([self.fd], [], [], rem)
            if not ready:
                raise TimeoutError("control readline timed out")
            chunk = os.read(self.fd, 65536)
            if not chunk:
                raise EOFError("control EOF")
            self.buf.extend(chunk)

    def read_block(self, timeout: float = 5.0) -> tuple[str, list[bytes]]:
        """Read one %begin ... %end/%error reply block."""
        body: list[bytes] = []
        in_block = False
        while True:
            line = self._readline(timeout)
            if not in_block:
                if line.startswith(b"%begin "):
                    in_block = True
            elif line.startswith(b"%end "):
                return ("end", body)
            elif line.startswith(b"%error "):
                return ("error", body)
            else:
                body.append(line)

    def drain_lines(self, timeout: float = 0.25) -> list[str]:
        """Collect raw control-mode lines until ``timeout`` elapses."""
        lines: list[str] = []
        deadline = time.monotonic() + timeout
        while True:
            while True:
                idx = self.buf.find(b"\n")
                if idx == -1:
                    break
                lines.append(self.buf[: idx + 1].decode(errors="replace").strip())
                del self.buf[: idx + 1]
            rem = deadline - time.monotonic()
            if rem <= 0:
                return lines
            ready, _, _ = select.select([self.fd], [], [], rem)
            if not ready:
                return lines
            chunk = os.read(self.fd, 65536)
            if not chunk:
                return lines
            self.buf.extend(chunk)

    def run(self, command: str, timeout: float = 5.0) -> tuple[str, list[bytes]]:
        """Send one command line and wait for its reply block."""
        assert self.proc.stdin is not None
        self.proc.stdin.write(command.encode("utf-8") + b"\n")
        self.proc.stdin.flush()
        return self.read_block(timeout)

    def close(self) -> None:
        """Terminate and reap the probe client and close its pipes."""
        try:
            if self.proc.poll() is None:
                self.proc.terminate()
                try:
                    self.proc.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    bounded.stop_group(self.proc)
                    self.proc.wait(timeout=3)
        except BaseException:
            bounded.stop_group(self.proc)
            raise
        finally:
            for stream in (self.proc.stdin, self.proc.stdout):
                if stream is not None and not stream.closed:
                    stream.close()


def _probe_zero_session(binary: str, sock_empty: str) -> dict[str, Any]:
    """Start a live zero-session server and probe ``-C attach-session``."""
    start_empty = _cmd(
        binary,
        sock_empty,
        "start-server",
        ";",
        "set-option",
        "-s",
        "exit-empty",
        "off",
        allow_start=True,
    )
    if start_empty.returncode != 0:
        raise RuntimeError(start_empty.stderr.decode(errors="replace"))
    try:
        alive_check = _cmd(binary, sock_empty, "display-message", "-p", "#{pid}")
        session_check = _cmd(binary, sock_empty, "list-sessions")
        if session_check.returncode != 0:
            raise RuntimeError(session_check.stderr.decode(errors="replace"))
        empty_res = bounded.run(
            [binary, "-u", "-N", "-S", sock_empty, "-C", "attach-session"],
            stdin=subprocess.DEVNULL,
            capture_output=True,
            timeout=5,
            check=False,
        )
        return {
            "serverAlive": alive_check.returncode == 0
            and alive_check.stdout.decode(errors="replace").strip().isdigit(),
            "listSessionsExitCode": session_check.returncode,
            "listSessionsStderr": session_check.stderr.decode(errors="replace").strip(),
            "sessionCount": len(session_check.stdout.decode(errors="replace").splitlines()),
            "exitCode": empty_res.returncode,
            "stdoutLines": empty_res.stdout.decode(errors="replace").splitlines(),
            "stderr": empty_res.stderr.decode(errors="replace").strip(),
        }
    finally:
        _cmd(binary, sock_empty, "kill-server")


def run_probe(binary: str, samples: int, burst_ops: int) -> dict[str, Any]:
    """Run latency and contract probes against a private tmux server."""
    version = _cmd(binary, "/nonexistent", "-V").stdout.decode().strip()
    tmp = tempfile.mkdtemp(prefix="libtmux-transport-probe-")
    latency: dict[str, Any] = {}
    contracts: dict[str, Any] = {}
    try:
        for name, sessions, windows, panes in [
            ("small", 1, 3, 6),
            ("medium", 5, 25, 75),
            ("large", 15, 80, 250),
        ]:
            sock = str(Path(tmp) / f"sock-{name}")
            _build_graph(binary, sock, sessions, windows, panes)
            try:
                single_ms: list[float] = []
                for _ in range(samples):
                    t0 = time.monotonic()
                    out = _cmd(binary, sock, "display-message", "-p", "-F", PAYLOAD_FMT)
                    single_ms.append((time.monotonic() - t0) * 1000)
                    if out.returncode != 0:
                        raise RuntimeError(out.stderr.decode(errors="replace"))
                client = ControlClient(binary, sock)
                try:
                    ctrl_ms: list[float] = []
                    for _ in range(samples):
                        t0 = time.monotonic()
                        status, _ = client.run(f"display-message -p -F '{PAYLOAD_FMT}'")
                        ctrl_ms.append((time.monotonic() - t0) * 1000)
                        if status != "end":
                            raise RuntimeError(f"unexpected control reply: {status}")
                finally:
                    client.close()
                single_stats = summarize(single_ms)
                ctrl_stats = summarize(ctrl_ms)
                latency[name] = {
                    "sessions": sessions,
                    "windows": windows,
                    "panes": panes,
                    "samples": samples,
                    "singleShotMs": single_stats,
                    "controlModeMs": ctrl_stats,
                    "medianRatio": round(
                        statistics.median(single_ms) / statistics.median(ctrl_ms), 1
                    ),
                }
                if name == "small":
                    single_burst: list[float] = []
                    for idx in range(burst_ops):
                        t0 = time.monotonic()
                        out = _cmd(binary, sock, "select-pane", "-t", "%0", "-T", f"s-{idx}")
                        single_burst.append((time.monotonic() - t0) * 1000)
                        if out.returncode != 0:
                            raise RuntimeError(out.stderr.decode(errors="replace"))
                    batch_args: list[str] = []
                    for idx in range(burst_ops):
                        if idx > 0:
                            batch_args.append(";")
                        batch_args.extend(["select-pane", "-t", "%0", "-T", f"b-{idx}"])
                    batch_ms: list[float] = []
                    for _ in range(samples):
                        t0 = time.monotonic()
                        out = _cmd(binary, sock, *batch_args)
                        batch_ms.append((time.monotonic() - t0) * 1000)
                        if out.returncode != 0:
                            raise RuntimeError(out.stderr.decode(errors="replace"))
                    client = ControlClient(binary, sock)
                    try:
                        ctrl_burst: list[float] = []
                        for idx in range(burst_ops):
                            t0 = time.monotonic()
                            status, _ = client.run(f"select-pane -t %0 -T c-{idx}")
                            ctrl_burst.append((time.monotonic() - t0) * 1000)
                            if status != "end":
                                raise RuntimeError(f"unexpected control reply: {status}")
                    finally:
                        client.close()
                    latency[f"burst-{burst_ops}"] = {
                        "ops": burst_ops,
                        "samples": samples,
                        "singleShotMs": summarize(single_burst),
                        "batchedSingleClientMs": summarize(batch_ms),
                        "controlModeMs": summarize(ctrl_burst),
                        "controlMedianRatio": round(
                            statistics.median(single_burst) / statistics.median(ctrl_burst), 1
                        ),
                        "batchedTotalVsSingleRatio": round(
                            sum(single_burst) / statistics.median(batch_ms), 1
                        ),
                    }
            finally:
                _cmd(binary, sock, "kill-server")

        sock_c = str(Path(tmp) / "sock-contract")
        _build_graph(binary, sock_c, 1, 1, 1)
        try:
            cc = ControlClient(binary, sock_c, read_initial=False)
            assert cc.proc.stdin is not None
            try:
                cc.drain_lines(0.2)
                clients_during = (
                    _cmd(
                        binary,
                        sock_c,
                        "list-clients",
                        "-F",
                        "#{client_control_mode}:#{session_name}",
                    )
                    .stdout.decode()
                    .strip()
                )
                attached_during = (
                    _cmd(binary, sock_c, "display-message", "-t", "s0", "-p", "#{session_attached}")
                    .stdout.decode()
                    .strip()
                )
                _cmd(
                    binary,
                    sock_c,
                    "set-hook",
                    "-g",
                    "after-display-message",
                    "display-message -p EXTRA_HOOK_LINE",
                )
                cc.proc.stdin.write(b"display-message -p CLEAN_REPLY\n")
                cc.proc.stdin.flush()
                display_hook_lines = cc.drain_lines(0.25)
                _cmd(binary, sock_c, "set-hook", "-gu", "after-display-message")

                _cmd(
                    binary,
                    sock_c,
                    "set-hook",
                    "-g",
                    "after-rename-window",
                    "run-shell -C missing-hook-cmd",
                )
                cc.proc.stdin.write(b"rename-window -t @0 RENAMED_OK\n")
                cc.proc.stdin.flush()
                rename_hook_lines = cc.drain_lines(0.25)
                window_name = (
                    _cmd(binary, sock_c, "display-message", "-t", "@0", "-p", "#{window_name}")
                    .stdout.decode()
                    .strip()
                )
                _cmd(binary, sock_c, "set-hook", "-gu", "after-rename-window")
            finally:
                cc.close()
            clients_after = _cmd(binary, sock_c, "list-clients").stdout.decode().strip()
            attached_after = (
                _cmd(binary, sock_c, "display-message", "-t", "s0", "-p", "#{session_attached}")
                .stdout.decode()
                .strip()
            )
            contracts["clientPollution"] = {
                "duringControl": {"clients": clients_during, "sessionAttached": attached_during},
                "afterDetach": {"clients": clients_after, "sessionAttached": attached_after},
            }
            contracts["afterDisplayMessageHookLines"] = display_hook_lines
            contracts["afterRenameWindowHookLines"] = rename_hook_lines
            contracts["windowNameAfterFailingHook"] = window_name
        finally:
            _cmd(binary, sock_c, "kill-server")

        sock_empty = str(Path(tmp) / "sock-empty")
        contracts["zeroSessionAttach"] = _probe_zero_session(binary, sock_empty)
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    return {
        "schema": "libtmux.transport-probe/1",
        "revision": git_revision(),
        "tmuxVersion": version,
        "tmuxBinarySha256": sha256_file(Path(binary)),
        "loadAverage": list(os.getloadavg()),
        "latency": latency,
        "contracts": contracts,
    }


def main() -> None:
    """Run the transport probe and write a JSON receipt."""
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--tmux", required=True)
    parser.add_argument("--samples", type=int, default=25)
    parser.add_argument("--burst-ops", type=int, default=50)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    binary = shutil.which(args.tmux)
    if binary is None:
        raise RuntimeError("tmux executable was not found")
    report = run_probe(binary, args.samples, args.burst_ops)
    args.output.write_text(json.dumps(report, indent=2) + "\n")


if __name__ == "__main__":
    main()
