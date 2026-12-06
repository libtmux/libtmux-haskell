# /// script
# requires-python = ">=3.12"
# dependencies = []
# ///
"""Build and execute public consumers from the source archives."""

import json
import os
import re
import subprocess
import sys
import tarfile
import tempfile
from collections.abc import Callable
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parents[2]
SCRIPTS = Path(__file__).resolve().parents[1]
MANIFEST = ROOT / "libtmux-haskell.cabal"
PACKAGES = ("libtmux-haskell", "libtmux-haskell-workspace")
PACKAGE_DIRECTORIES = (ROOT, ROOT / "workspace")
CONSUMER_PROJECT_SETTINGS = """\
index-state: 2026-11-06T00:00:00Z
tests: False
jobs: 4
optimization: False
package libtmux-haskell
  ghc-options: -j4
  optimization: False
"""
for sibling in ("bounded", "check_docs", "prepare_haddock"):
    sys.path.append(str(SCRIPTS / sibling))

from bounded import BUILD, QUICK, output
from bounded import run as bounded_run
from check_docs import DEFAULT_TIMEOUT, Entry, example_endpoints
from check_docs import check as check_docs
from prepare_haddock import cabal_modules

type Example = tuple[str, str]
WORKERS = min(4, os.cpu_count() or 2)


def run(args: list[str], cwd: Path, timeout: int = QUICK) -> None:
    """Run a command that must succeed within ``timeout`` seconds."""
    bounded_run(args, cwd=cwd, check=True, timeout=timeout)


def archived(source: tarfile.TarFile, name: str) -> bytes:
    """Read one regular file from the archive."""
    member = source.extractfile(name)
    if member is None:
        raise ValueError(f"Source archive member is not a file: {name}")
    return member.read()


def verify_members(source: tarfile.TarFile, root: Path) -> None:
    """Require every archived file to be safe and identical to its checkout file."""
    for member in source.getmembers():
        name = Path(member.name)
        if name.is_absolute() or ".." in name.parts:
            raise ValueError("Unsafe source archive member")
        if member.isfile():
            local = root.joinpath(*name.parts[1:])
            if archived(source, member.name) != local.read_bytes():
                raise ValueError(f"Archive member differs from source: {local.name}")


def haddock_examples(source: str) -> list[Example]:
    """List the ``>>>`` examples of a module as ``(expression, expected output)`` pairs.

    >>> haddock_examples('''
    ... -- | Parse an id.
    ... --
    ... -- >>> parseWindowId "@1"
    ... -- Right (WindowId 1)
    ... -- >>> :set -XOverloadedStrings
    ... x = 1
    ... ''')
    [('parseWindowId "@1"', 'Right (WindowId 1)\\n'), (':set -XOverloadedStrings', '')]
    """
    lines = source.splitlines()
    examples = []
    for index, line in enumerate(lines):
        if not line.startswith("-- >>> "):
            continue
        command = line.removeprefix("-- >>> ")
        expected = []
        for following in lines[index + 1 :]:
            if not following.startswith("-- ") or following.startswith("-- >>> "):
                break
            expected.append(following.removeprefix("-- "))
        examples.append((command, "\n".join(expected) + ("\n" if expected else "")))
    return examples


def main() -> None:
    """Build both archives, then build and run every consumer from them."""
    examples = check_docs()
    versions = tuple(
        package_version((root / (package + ".cabal")).read_text())
        for package, root in zip(PACKAGES, PACKAGE_DIRECTORIES, strict=True)
    )
    with tempfile.TemporaryDirectory(prefix="libtmux-haskell-consumer-") as temporary:
        directory = Path(temporary)
        archives = directory / "archives"
        filenames = tuple(
            f"{package}-{version}.tar.gz"
            for package, version in zip(PACKAGES, versions, strict=True)
        )
        run(
            [
                "cabal",
                "sdist",
                *(f"pkg:{package}" for package in PACKAGES),
                "--output-directory=" + str(archives),
            ],
            ROOT,
        )
        archive = archives / filenames[0]
        with tarfile.open(archives / filenames[1]) as workspace:
            verify_members(workspace, PACKAGE_DIRECTORIES[1])
        with tarfile.open(archive) as source:
            verify_members(source, ROOT)
            prefix = filenames[0].removesuffix(".tar.gz") + "/"
            doctests: list[Example] = []
            doctest_modules: list[str] = []
            for module in sorted(cabal_modules(MANIFEST)[0]):
                path = "src/" + module.replace(".", "/") + ".hs"
                found = haddock_examples(archived(source, prefix + path).decode())
                if found:
                    doctest_modules.append(module)
                    doctests.extend(found)
            consumers = directory / "archive-examples"
            public_mutations = consumers / "public-mutations"
            prepare_public_commands_package(source, prefix, public_mutations, versions[0])
            check_example_consumers(
                examples,
                consumers,
                tuple(f"../archives/{name}" for name in filenames),
                lambda path: archived(source, prefix + path),
                extra_packages=("public-mutations",),
            )
            check_haddock_examples(consumers, doctest_modules, doctests)
            check_installation_pin(directory, examples)
            run_public_commands(consumers, directory)
        print("PASS: archive members, documented public examples and Haddock examples")


def package_version(manifest: str) -> str:
    """Read the version recorded by Cabal in a selected source tree."""
    match = re.search(r"^version:\s*(\S+)", manifest, re.MULTILINE)
    if match is None:
        raise ValueError("The Cabal manifest has no version")
    return match.group(1)


def installation_pin(project: str) -> str:
    """Return the one source revision a ``cabal.project.vcs`` names.

    >>> installation_pin("  tag: " + "a1" * 20)
    'a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1'
    """
    pins = re.findall(r"^\s+tag:\s+([a-f0-9]{40})\s*$", project, re.MULTILINE)
    if len(pins) != 1:
        raise ValueError("Installation must name one reviewed source revision")
    return pins[0]


def check_installation_pin(directory: Path, examples: list[Entry]) -> None:
    """Run current programs against the source revision offered for installation."""
    capture = next(entry for entry in examples if entry["id"] == "capture-graph")
    pin = installation_pin((ROOT / capture["vcs_project"]).read_text())
    run(["git", "merge-base", "--is-ancestor", pin, "HEAD"], ROOT)
    archives = pinned_archives(directory, pin)
    check_example_consumers(
        examples,
        directory / "installation-examples",
        tuple("../" + archive.name for archive in archives),
        lambda path: (ROOT / path).read_bytes(),
    )
    print("PASS: documented installation pin supports the current public examples")


def pinned_archives(directory: Path, revision: str) -> tuple[Path, ...]:
    """Archive each package at one revision, rooted at its Cabal manifest."""
    archives = []
    for package, root in zip(PACKAGES, PACKAGE_DIRECTORIES, strict=True):
        manifest = (root / (package + ".cabal")).relative_to(ROOT).as_posix()
        version = package_version(
            output(["git", "show", f"{revision}:{manifest}"], cwd=ROOT, timeout=QUICK)
        )
        name = f"{package}-{version}"
        archive = directory / (name + ".tar.gz")
        tree = revision if root == ROOT else f"{revision}:{root.relative_to(ROOT).as_posix()}"
        tarball = bounded_run(
            ["git", "archive", "--format=tar.gz", "--prefix=" + name + "/", tree],
            cwd=ROOT,
            check=True,
            stdout=subprocess.PIPE,
            timeout=QUICK,
        )
        archive.write_bytes(tarball.stdout)
        archives.append(archive)
    return tuple(archives)


def _planned_executables(workspace: Path) -> dict[str, str]:
    plan_path = workspace / "dist-newstyle/cache/plan.json"
    if not plan_path.is_file():
        return {}
    plan = json.loads(plan_path.read_text())
    return {
        item["component-name"]: item["bin-file"]
        for item in plan.get("install-plan", [])
        if isinstance(item.get("component-name"), str)
        and item["component-name"].startswith("exe:")
        and isinstance(item.get("bin-file"), str)
        and Path(item["bin-file"]).is_file()
    }


def _run_example_endpoint(
    entry: Entry,
    executable: str,
    expected: bytes,
    workspace: Path,
    label: str,
    env: dict[str, str] | None,
) -> None:
    result = bounded_run(
        [executable],
        cwd=workspace,
        capture_output=True,
        timeout=entry.get("timeout", DEFAULT_TIMEOUT),
        env=env,
    )
    if result.returncode or result.stdout != expected or result.stderr:
        raise ValueError(
            f"Installed example {entry['id']} produced unexpected output ({label}); "
            f"exit={result.returncode}; stdout={result.stdout!r}; stderr={result.stderr!r}"
        )


def check_example_consumers(
    examples: list[Entry],
    workspace: Path,
    libraries: tuple[str, ...],
    read_source: Callable[[str], bytes],
    *,
    extra_packages: tuple[str, ...] = (),
) -> None:
    """Build the separate packages together, then check every output."""
    workspace.mkdir(exist_ok=True)
    for entry in examples:
        consumer = workspace / entry["id"]
        consumer.mkdir()
        for field in ["source", "package"]:
            (consumer / Path(entry[field]).name).write_bytes(read_source(entry[field]))
    packages = " ".join([*(entry["id"] for entry in examples), *extra_packages])
    (workspace / "cabal.project").write_text(
        f"packages: {' '.join(libraries)} {packages}\n" + CONSUMER_PROJECT_SETTINGS
    )
    run(["cabal", "build", "all", "--offline"], workspace, BUILD)
    planned = _planned_executables(workspace)
    tasks: list[tuple[Entry, str, bytes, str, dict[str, str] | None]] = []
    floor_runs = 0
    for entry in examples:
        target = "exe:" + entry["executable"]
        executable = (
            planned.get(target)
            or output(
                ["cabal", "list-bin", target, "--offline"], cwd=workspace, timeout=QUICK
            ).strip()
        )
        expected = read_source(entry["stdout"])
        endpoints = example_endpoints(entry.get("minimum_tmux"))
        for label, env in endpoints:
            tasks.append((entry, executable, expected, label, env))
        floor_runs += len(endpoints) - 1
    with ThreadPoolExecutor(max_workers=WORKERS) as executor:
        futures = [
            executor.submit(
                _run_example_endpoint, entry, executable, expected, workspace, label, env
            )
            for entry, executable, expected, label, env in tasks
        ]
        for future in futures:
            future.result()
    if floor_runs:
        print(f"PASS: {floor_runs} installed examples on tmux 3.3a ({workspace.name})")


def prepare_public_commands_package(
    source: tarfile.TarFile, prefix: str, consumer: Path, version: str
) -> None:
    """Write the public mutation/creation consumer package without private imports."""
    consumer.mkdir(parents=True, exist_ok=True)
    for origin, name in [
        ("test/integration/PublicMutationTest.hs", "PublicMutationTest.hs"),
        ("test/integration/PublicCreationTest.hs", "PublicCreationTest.hs"),
        ("test-support/Fixture.hs", "Fixture.hs"),
        ("test-support/fixture-watch.c", "fixture-watch.c"),
    ]:
        (consumer / name).write_bytes(archived(source, prefix + origin))
    (consumer / "Main.hs").write_text(
        "module Main (main) where\n"
        "import Fixture (guardRetained, withSandbox)\n"
        "import PublicMutationTest qualified\n"
        "import PublicCreationTest qualified\n"
        "import Test.Tasty (defaultMain, testGroup)\n"
        "main :: IO ()\n"
        'main = withSandbox (guardRetained (defaultMain (testGroup "installed public commands"'
        " [PublicMutationTest.tests, PublicCreationTest.tests])))\n"
    )
    (consumer / "consumer.cabal").write_text(
        "cabal-version: 3.18\nname: public-mutations-consumer\nversion: 0.0.0\n"
        "build-type: Simple\n"
        "executable public-mutations-consumer\n"
        "  main-is: Main.hs\n"
        "  other-modules: Fixture PublicMutationTest PublicCreationTest\n"
        "  default-language: GHC2024\n"
        "  default-extensions: OverloadedRecordDot OverloadedStrings DuplicateRecordFields"
        " NoFieldSelectors\n"
        "  ghc-options: -Wall -Werror -threaded\n"
        "  c-sources: fixture-watch.c\n"
        "  cc-options: -std=c11 -Wall -Wextra\n"
        "  build-depends: base >=4.22 && <4.23, async, bytestring, directory, filepath,\n"
        f"    libtmux-haskell ^>={version}, os-string, tasty, tasty-hunit, text, unix\n"
    )


def run_public_commands(workspace: Path, cwd: Path) -> None:
    """Execute the already-built public mutation/creation consumer on both endpoints."""
    target = "exe:public-mutations-consumer"
    executable = (
        _planned_executables(workspace).get(target)
        or output(["cabal", "list-bin", target, "--offline"], cwd=workspace, timeout=QUICK).strip()
    )
    for label, env in example_endpoints("3.3a"):
        result = bounded_run(
            [executable, "--hide-successes"],
            cwd=cwd,
            capture_output=True,
            timeout=BUILD,
            env=env,
        )
        stderr = result.stderr.decode(errors="replace")
        if result.returncode:
            stdout = result.stdout.decode(errors="replace")[-2000:]
            raise ValueError(
                f"Installed public consumer ({label}) exited {result.returncode}: {stderr}\n{stdout}"
            )
        if result.stderr:
            raise ValueError(
                f"Installed public mutation consumer ({label}) emitted stderr: {stderr}"
            )
        print(f"PASS: installed public command behavior and recovery ({label})")


def check_public_commands(
    source: tarfile.TarFile, prefix: str, directory: Path, version: str
) -> None:
    """Run public command cases against the archive, without private imports.

    They must exit zero and emit no stderr. The consumer ends through the fixture's guard, which
    exits 3 and names the owners when a fixture daemon or client survived retirement, so a leak that
    retirement reports to nobody still fails here.
    """
    consumer = directory / "public-mutations"
    prepare_public_commands_package(source, prefix, consumer, version)
    (consumer / "cabal.project").write_text(
        f"packages: . ../archives/libtmux-haskell-{version}.tar.gz\n" + CONSUMER_PROJECT_SETTINGS
    )
    run(["cabal", "build", "exe:public-mutations-consumer", "--offline"], consumer, BUILD)
    run_public_commands(consumer, directory)


def haddock_command(plan: dict[str, Any], modules: list[str], examples: list[Example]) -> list[str]:
    """Build the ``ghc -e`` command that runs the examples against the archived library."""
    units = {
        name: [item["id"] for item in plan["install-plan"] if item["pkg-name"] == name]
        for name in ["base", "libtmux-haskell"]
    }
    if any(len(matches) != 1 for matches in units.values()):
        raise ValueError("Haddock consumer needs one exact base/library unit")
    command = [
        "cabal",
        "exec",
        "--offline",
        "-v0",
        "--",
        "ghc",
        "-v0",
        "-ignore-dot-ghci",
        "-XGHC2024",
        "-hide-all-packages",
        "-package-id",
        units["base"][0],
        "-package-id",
        units["libtmux-haskell"][0],
        "-e",
        ":module + " + " ".join(modules),
    ]
    for expression, _ in examples:
        if expression.startswith(":") and expression != ":set -XOverloadedStrings":
            raise ValueError("Unknown Haddock setup directive")
        command.extend(["-e", expression])
    return command


def check_haddock_examples(consumer: Path, modules: list[str], examples: list[Example]) -> None:
    """Execute every public Haddock example and compare its output."""
    if not examples or not any(not command.startswith(":") for command, _ in examples):
        raise ValueError("No executable Haddock examples")
    plan = json.loads((consumer / "dist-newstyle/cache/plan.json").read_text())
    command = haddock_command(plan, modules, examples)
    result = bounded_run(
        command, cwd=consumer, capture_output=True, text=True, check=False, timeout=BUILD
    )
    if result.returncode:
        raise ValueError(f"Haddock example execution failed: {result.stderr}")
    expected = "".join(output for _, output in examples)
    if result.stdout != expected or result.stderr:
        raise ValueError(f"Haddock example output differs: {result.stdout!r}; {result.stderr!r}")
    executed = sum(not expression.startswith(":") for expression, _ in examples)
    print(f"PASS: {executed} Haddock examples")


if __name__ == "__main__":
    main()
