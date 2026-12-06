"""Archive-member and Haddock-example checks that need no Cabal build."""

import io
import json
import subprocess
import sys
import tarfile
from collections.abc import Callable
from pathlib import Path
from typing import Any

import pytest

import check_sdist

PLAN = {
    "install-plan": [
        {"id": "base-4.22", "pkg-name": "base"},
        {"id": "libtmux-haskell-0.0.1.0-inplace", "pkg-name": "libtmux-haskell"},
    ]
}


def write_tar(path: Path, files: dict[str, bytes], *, unsafe: str | None = None) -> None:
    """Write an archive of ``files``, plus an empty member named ``unsafe``."""
    with tarfile.open(path, "w:gz") as archive:
        for name, data in files.items():
            member = tarfile.TarInfo(name)
            member.size = len(data)
            archive.addfile(member, io.BytesIO(data))
        if unsafe is not None:
            archive.addfile(tarfile.TarInfo(unsafe))


@pytest.fixture
def checkout(tmp_path: Path) -> Path:
    """A checkout with one source file."""
    root = tmp_path / "checkout"
    (root / "src").mkdir(parents=True)
    (root / "src/LibTmux.hs").write_bytes(b"module LibTmux where\n")
    return root


def verify(tmp_path: Path, root: Path, files: dict[str, bytes], unsafe: str | None = None) -> None:
    """Run the member check on an archive of ``files``."""
    archive = tmp_path / "source.tar.gz"
    write_tar(archive, files, unsafe=unsafe)
    with tarfile.open(archive) as source:
        check_sdist.verify_members(source, root)


def test_archive_members_must_equal_their_checkout_files(tmp_path: Path, checkout: Path) -> None:
    """An archive whose bytes match the checkout passes; a changed member fails."""
    verify(
        tmp_path, checkout, {"libtmux-haskell-0.0.1.0/src/LibTmux.hs": b"module LibTmux where\n"}
    )
    with pytest.raises(ValueError, match=r"differs from source: LibTmux\.hs"):
        verify(tmp_path, checkout, {"libtmux-haskell-0.0.1.0/src/LibTmux.hs": b"changed\n"})


@pytest.mark.parametrize("name", ["../escape.hs", "/etc/passwd"])
def test_unsafe_archive_member_names_are_rejected(
    tmp_path: Path, checkout: Path, name: str
) -> None:
    """Members that leave the archive root are never compared or read."""
    with pytest.raises(ValueError, match="Unsafe"):
        verify(tmp_path, checkout, {}, unsafe=name)


def test_haddock_example_directives_are_limited_to_overloaded_strings() -> None:
    """Only the one setup directive the archive consumer understands is accepted."""
    modules = ["LibTmux"]
    ok = [(":set -XOverloadedStrings", ""), ('parseWindowId "@1"', "Right (WindowId 1)\n")]
    command = check_sdist.haddock_command(PLAN, modules, ok)
    assert command[command.index("-package-id") + 1] == "base-4.22"
    assert command.count("-e") == 3
    with pytest.raises(ValueError, match="Unknown Haddock setup directive"):
        check_sdist.haddock_command(PLAN, modules, [(":set -XCPP", "")])


@pytest.mark.parametrize(
    "plan",
    [
        {"install-plan": [PLAN["install-plan"][0]]},
        {"install-plan": [*PLAN["install-plan"], {"id": "base-4.23", "pkg-name": "base"}]},
    ],
)
def test_haddock_examples_need_one_exact_base_and_library_unit(plan: dict[str, Any]) -> None:
    """A plan with a missing or ambiguous unit is refused instead of guessed."""
    with pytest.raises(ValueError, match="one exact base/library unit"):
        check_sdist.haddock_command(plan, ["LibTmux"], [("1 + 1", "2\n")])


def test_no_executable_haddock_example_is_an_error(tmp_path: Path) -> None:
    """A library whose documentation holds no runnable example fails the check."""
    (tmp_path / "dist-newstyle/cache").mkdir(parents=True)
    (tmp_path / "dist-newstyle/cache/plan.json").write_text(json.dumps(PLAN))
    for examples in [[], [(":set -XOverloadedStrings", "")]]:
        with pytest.raises(ValueError, match="No executable Haddock examples"):
            check_sdist.check_haddock_examples(tmp_path, ["LibTmux"], examples)


@pytest.mark.parametrize(
    "project",
    [
        "packages: .\n",
        f"  tag: {'a1' * 20}\n  tag: {'b2' * 20}\n",
        f"  tag: {'A1' * 20}\n",
        f"  tag: {'a1' * 19}\n",
    ],
)
def test_installation_must_name_exactly_one_full_source_revision(project: str) -> None:
    """No pin, two pins, an uppercase or a short revision are all refused."""
    with pytest.raises(ValueError, match="one reviewed source revision"):
        check_sdist.installation_pin(project)


@pytest.fixture
def commands(monkeypatch: pytest.MonkeyPatch) -> list[tuple[str, object]]:
    """Record each external command and its time limit; none of them runs."""
    seen: list[tuple[str, object]] = []

    def run(command: list[str], **kwargs: object) -> subprocess.CompletedProcess[bytes]:
        seen.append((command[0], kwargs.get("timeout")))
        return subprocess.CompletedProcess(command, 0, b"ok\n", b"")

    def output(command: list[str], **kwargs: object) -> str:
        seen.append((command[0], kwargs.get("timeout")))
        return "program"

    monkeypatch.setattr(check_sdist, "bounded_run", run)
    monkeypatch.setattr(check_sdist, "output", output)
    return seen


@pytest.mark.parametrize(("declared", "limit"), [({}, 120), ({"timeout": 7}, 7)])
def test_an_example_consumer_bounds_its_build_and_run(
    tmp_path: Path,
    commands: list[tuple[str, object]],
    declared: dict[str, int],
    limit: int,
) -> None:
    """Build, binary lookup and the example's own run each carry a time limit."""
    entry = {
        "id": "demo",
        "source": "Main.hs",
        "package": "demo.cabal",
        "stdout": "expected.stdout",
        "executable": "demo",
        **declared,
    }
    check_sdist.check_example_consumers(
        [entry],
        tmp_path / "consumers",
        ("../lib.tar.gz", "../workspace.tar.gz"),
        lambda path: b"ok\n",
    )
    assert (tmp_path / "consumers/cabal.project").read_text().splitlines()[0] == (
        "packages: ../lib.tar.gz ../workspace.tar.gz demo"
    )
    assert commands == [("cabal", 600), ("cabal", 120), ("program", limit)]


def test_pinned_archives_select_both_package_roots(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    revision = "ab" * 20
    paths: list[str] = []
    trees: list[str] = []

    def show(command: list[str], **_: object) -> str:
        paths.append(command[-1])
        return "version: 0.0.7.0\n"

    def archive(command: list[str], **_: object) -> subprocess.CompletedProcess[bytes]:
        trees.append(command[-1])
        return subprocess.CompletedProcess(command, 0, command[-1].encode(), b"")

    monkeypatch.setattr(check_sdist, "output", show)
    monkeypatch.setattr(check_sdist, "bounded_run", archive)
    archives = check_sdist.pinned_archives(tmp_path, revision)
    assert [path.name for path in archives] == [
        "libtmux-haskell-0.0.7.0.tar.gz",
        "libtmux-haskell-workspace-0.0.7.0.tar.gz",
    ]
    assert paths == [
        revision + ":libtmux-haskell.cabal",
        revision + ":workspace/libtmux-haskell-workspace.cabal",
    ]
    assert trees == [revision, revision + ":workspace"]
    assert [path.read_bytes() for path in archives] == [tree.encode() for tree in trees]


def test_haddock_examples_run_with_a_time_limit(
    tmp_path: Path, commands: list[tuple[str, object]]
) -> None:
    """The ``ghc -e`` run that executes the documentation examples is bounded."""
    (tmp_path / "dist-newstyle/cache").mkdir(parents=True)
    (tmp_path / "dist-newstyle/cache/plan.json").write_text(json.dumps(PLAN))
    with pytest.raises(ValueError, match="Haddock example output differs"):
        check_sdist.check_haddock_examples(tmp_path, ["LibTmux"], [("1 + 1", "2\n")])
    assert commands == [("cabal", 600)]


@pytest.mark.parametrize("corrupt", [False, True])
def test_batched_consumers_still_check_each_distinct_output(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, corrupt: bool
) -> None:
    """One build must execute both components and detect a bad second result."""
    monkeypatch.delenv("LIBTMUX_TEST_TMUX", raising=False)
    monkeypatch.delenv("LIBTMUX_TEST_FLOOR_TMUX", raising=False)
    entries = [
        {
            "id": name,
            "executable": name,
            "source": name + "/Main.hs",
            "package": name + "/" + name + ".cabal",
            "stdout": name + "/stdout",
        }
        for name in ["first", "second"]
    ]
    expected = {entry["stdout"]: (entry["id"] + "\n").encode() for entry in entries}
    builds: list[tuple[list[str], Path, int]] = []
    targets: list[str] = []
    executed: list[str] = []
    workspace = tmp_path / "consumers"

    def source(path: str) -> bytes:
        return expected.get(path, b"source")

    def executable(args: list[str], **kwargs: object) -> str:
        assert kwargs == {"cwd": workspace, "timeout": check_sdist.QUICK}
        targets.append(args[2])
        return "/consumer/" + args[2].removeprefix("exe:")

    def run(
        args: list[str],
        *,
        cwd: Path,
        capture_output: bool,
        timeout: int,
        env: dict[str, str] | None,
    ) -> subprocess.CompletedProcess[bytes]:
        if env is not None:
            pytest.fail("The stand-in example unexpectedly selected a tmux executable")
        assert cwd == workspace
        assert capture_output
        assert timeout == check_sdist.DEFAULT_TIMEOUT
        name = Path(args[0]).name
        executed.append(name)
        output = b"wrong" if corrupt and name == "second" else (name + "\n").encode()
        return subprocess.CompletedProcess(args, 0, output, b"")

    monkeypatch.setattr(
        check_sdist, "run", lambda args, cwd, timeout: builds.append((args, cwd, timeout))
    )
    monkeypatch.setattr(check_sdist, "output", executable)
    monkeypatch.setattr(check_sdist, "bounded_run", run)
    if corrupt:
        with pytest.raises(ValueError, match="second produced unexpected output"):
            check_sdist.check_example_consumers(entries, workspace, ("../core.tar.gz",), source)
    else:
        check_sdist.check_example_consumers(entries, workspace, ("../core.tar.gz",), source)
    assert builds == [(["cabal", "build", "all", "--offline"], workspace, check_sdist.BUILD)]
    assert targets == ["exe:first", "exe:second"]
    assert set(executed) == {"first", "second"}
    assert len(executed) == 2
    project = (workspace / "cabal.project").read_text()
    assert project.startswith("packages: ../core.tar.gz first second\n")
    assert "\njobs: 4\noptimization: False\n" in project
    assert "\npackage libtmux-haskell\n  ghc-options: -j4\n  optimization: False\n" in project
    assert all((workspace / entry["id"] / "Main.hs").read_bytes() == b"source" for entry in entries)


def test_installed_consumers_run_on_their_qualified_endpoints(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    """Each floor example must use both releases without a second Cabal build."""
    monkeypatch.setenv("LIBTMUX_TEST_TMUX", "tmux-new")
    monkeypatch.setenv("LIBTMUX_TEST_FLOOR_TMUX", "tmux-floor")
    builds: list[list[str]] = []
    executed: set[tuple[str, str]] = set()

    def run(
        args: list[str], *, env: dict[str, str] | None = None, **kwargs: object
    ) -> subprocess.CompletedProcess[bytes]:
        endpoint = env["LIBTMUX_TEST_TMUX"] if env else "tmux-new"
        executed.add((args[0], endpoint))
        return subprocess.CompletedProcess(args, 0, b"ok\n", b"")

    monkeypatch.setattr(check_sdist, "run", lambda args, cwd, timeout: builds.append(args))
    monkeypatch.setattr(check_sdist, "output", lambda args, **kwargs: args[2].removeprefix("exe:"))
    monkeypatch.setattr(check_sdist, "bounded_run", run)
    entries = [
        {
            "id": name,
            "executable": name,
            "source": "Main.hs",
            "package": f"{name}.cabal",
            "stdout": "expected.stdout",
            "minimum_tmux": minimum,
        }
        for name, minimum in [("offline", None), ("floor", "3.3a"), ("program", "3.8")]
    ]
    check_sdist.check_example_consumers(
        entries, tmp_path / "consumers", ("../core.tar.gz",), lambda _: b"ok\n"
    )
    assert len(builds) == 1
    assert executed == {
        ("offline", "tmux-new"),
        ("floor", "tmux-new"),
        ("floor", "tmux-floor"),
        ("program", "tmux-new"),
    }


@pytest.fixture
def public_consumer(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> Callable[[int, str], None]:
    """Run a stand-in archive consumer without building its Haskell inputs."""
    archive = tmp_path / "source.tar.gz"
    prefix = "libtmux-haskell-0.0.1.0/"
    sources = [
        "test/integration/PublicMutationTest.hs",
        "test/integration/PublicCreationTest.hs",
        "test-support/Fixture.hs",
        "test-support/fixture-watch.c",
    ]
    write_tar(archive, {prefix + name: b"" for name in sources})

    def check(status: int, errors: str) -> None:
        directory = tmp_path / f"run-{status}-{len(errors)}"
        directory.mkdir()
        program = directory / "consumer"
        program.write_text(
            f"#!{sys.executable} -S\nimport sys\nsys.stderr.write({errors!r})\nsys.exit({status})\n"
        )
        program.chmod(0o755)
        monkeypatch.setattr(check_sdist, "run", lambda *_args: None)
        monkeypatch.setattr(check_sdist, "output", lambda *_args, **_kwargs: str(program))
        with tarfile.open(archive) as source:
            check_sdist.check_public_commands(source, prefix, directory, "0.0.1.0")

    return check


def test_generated_consumer_ends_through_the_retained_owner_guard(
    tmp_path: Path, public_consumer: Callable[[int, str], None]
) -> None:
    """Retirement writes no diagnostic, so only the runner's guard reports a retained owner."""
    public_consumer(0, "")
    runner = (tmp_path / "run-0-0/public-mutations/Main.hs").read_text()
    assert "import Fixture (guardRetained, withSandbox)\n" in runner
    assert "main = withSandbox (guardRetained (defaultMain (testGroup" in runner
    project = (tmp_path / "run-0-0/public-mutations/cabal.project").read_text()
    assert "\njobs: 4\noptimization: False\n" in project
    assert "\npackage libtmux-haskell\n  ghc-options: -j4\n  optimization: False\n" in project


@pytest.mark.parametrize(
    ("status", "errors", "message"),
    [
        pytest.param(
            3, "fixture processes still owned: sleeper\n", "exited 3: .*sleeper", id="owned"
        ),
        pytest.param(1, "", "exited 1", id="failed"),
        pytest.param(0, "noise\n", "emitted stderr: noise", id="stderr"),
    ],
)
def test_public_consumer_failures_report_the_status_and_stderr(
    public_consumer: Callable[[int, str], None], status: int, errors: str, message: str
) -> None:
    """A retained owner, failed test or stderr makes the archive check fail with its cause."""
    public_consumer(0, "")
    with pytest.raises(ValueError, match=message):
        public_consumer(status, errors)
