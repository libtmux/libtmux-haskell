# /// script
# requires-python = ">=3.12"
# dependencies = []
# ///
"""Check the example catalogue, displayed source/output and local guide links."""

import argparse
import functools
import json
import os
import re
import shlex
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parents[2]
sys.path.append(str(Path(__file__).resolve().parents[1] / "bounded"))

from bounded import run

MARKER = re.compile(
    r"<!-- example(?P<kind>-output|-project|-package)?: (?P<id>[^ ]+) -->\n"
    r"```(?P<language>[^\n]+)\n(?P<body>.*?)```",
    re.DOTALL,
)

# Seconds a documented command may run unless its catalogue entry sets "timeout".
DEFAULT_TIMEOUT = 120
MAX_TIMEOUT = 900
WORKERS = min(4, os.cpu_count() or 2)

type Entry = dict[str, Any]
type Endpoint = tuple[str, dict[str, str] | None]


def example_endpoints(minimum_tmux: str | None) -> tuple[Endpoint, ...]:
    """Add the configured 3.3a fixture for programs that support it."""

    def environment(binary: str) -> dict[str, str]:
        directory = str(Path(binary).absolute().parent)
        search = os.pathsep.join((directory, os.environ.get("PATH", os.defpath)))
        return dict(os.environ, LIBTMUX_TEST_TMUX=binary, PATH=search)

    binary = os.environ.get("LIBTMUX_TEST_TMUX")
    default: Endpoint = ("configured endpoint", environment(binary) if binary else None)
    floor = os.environ.get("LIBTMUX_TEST_FLOOR_TMUX")
    if floor and minimum_tmux == "3.3a":
        return (default, ("tmux 3.3a", environment(floor)))
    return (default,)


def check_workflow(proof: dict[str, Any], root: Path = ROOT) -> None:
    """Resolve a literal named job/step/command in the repository's CI layout."""
    source = (root / proof["workflow"]).read_text()
    jobs = list(re.finditer(r"^  ([\w-]+):\s*$", source, re.MULTILINE))
    job = next((match for match in jobs if match[1] == proof["job"]), None)
    if job is None:
        raise ValueError("Example workflow job does not exist")
    end = next((match.start() for match in jobs if match.start() > job.start()), len(source))
    body = source[job.end() : end]
    steps = list(re.finditer(r"^      - (.*)$", body, re.MULTILINE))
    step = next((match for match in steps if match[1] == "name: " + proof["step"]), None)
    if step is None:
        raise ValueError("Example workflow step does not exist in its job")
    end = next((match.start() for match in steps if match.start() > step.start()), len(body))
    command = re.search(r"^        run: (.+)$", body[step.end() : end], re.MULTILINE)
    if command is None or shlex.split(command[1]) != proof["command"]:
        raise ValueError("Example workflow command differs from its declaration")


def check_catalogue(root: Path) -> dict[str, Entry]:
    """Validate the catalogue entries and return them by identifier."""
    document = json.loads((root / "examples/catalogue.json").read_text())
    if set(document) != {"schema", "examples"} or document["schema"] != "libtmux.examples/1":
        raise ValueError("Unknown example catalogue schema")
    entries: list[Entry] = document["examples"]
    if not entries:
        raise ValueError("No declared examples")
    examples: dict[str, Entry] = {}
    paths = {"source", "package", "project", "vcs_project", "stdout"}
    fields = paths | {"id", "executable", "capability", "minimum_tmux", "command", "verification"}
    optional = {"timeout"}
    for entry in entries:
        keys = set(entry)
        if not fields <= keys <= fields | optional or entry["id"] in examples:
            raise ValueError("Invalid or duplicate example entry")
        minimum_tmux = entry["minimum_tmux"]
        if minimum_tmux not in (None, "3.3a", "3.8"):
            raise ValueError(f"Invalid minimum tmux version for {entry['id']}")
        timeout = entry.get("timeout", DEFAULT_TIMEOUT)
        if type(timeout) is not int or not 1 <= timeout <= MAX_TIMEOUT:
            raise ValueError(f"Invalid example timeout for {entry['id']}")
        for key in paths:
            path = Path(entry[key])
            if path.is_absolute() or ".." in path.parts or not (root / path).is_file():
                raise ValueError(f"Missing or invalid {key} for {entry['id']}")
        if Path(entry["source"]).parts != ("examples", entry["id"], "Main.hs"):
            raise ValueError("An example must have one Main.hs in its own directory")
        if entry["command"] != ["cabal", "run", "--verbose=0", entry["executable"]]:
            raise ValueError("An example command must run its declared Cabal executable")
        examples[entry["id"]] = entry
        proof = entry["verification"]
        if set(proof) != {"workflow", "job", "step", "command", "checks"}:
            raise ValueError("Missing example execution provenance")
        if not (root / proof["workflow"]).is_file() or not proof["job"] or not proof["step"]:
            raise ValueError("Invalid example workflow locator")
        if set(proof["checks"]) != {"exit-status", "stdout", "stderr-empty", "archive-consumer"}:
            raise ValueError("Incomplete example result checks")
        if not entry["command"] or not proof["command"] or not entry["executable"]:
            raise ValueError("Missing example execution command")
        check_workflow(proof, root)
    discovered = {
        str(path.relative_to(root))
        for path in (root / "examples").rglob("*")
        if path.suffix in {".hs", ".lhs"}
    }
    if discovered != {entry["source"] for entry in entries}:
        raise ValueError("Declared and discovered example programs differ")
    return examples


def check_documents(root: Path, examples: dict[str, Entry]) -> None:
    """Check displayed assets, unregistered Haskell fences and local links."""
    documents = [
        root / "README.md",
        *sorted((root / "assets").rglob("*.md")),
        # The pages of libtmux.org link by web address, which its own build checks.
        *sorted(
            path
            for path in (root / "docs").rglob("*.md")
            if not path.is_relative_to(root / "docs/pages")
        ),
        *sorted((root / ".github").rglob("*.md")),
        *sorted((root / "examples").rglob("*.md")),
        root / "AGENTS.md",
        root / "REVIEW.md",
    ]
    seen: set[tuple[str, str]] = set()
    required = {
        "": ("source", "haskell"),
        "-output": ("stdout", "text"),
        "-project": ("vcs_project", "cabal"),
        "-package": ("package", "cabal"),
    }
    for path in documents:
        text = path.read_text()
        markers = list(MARKER.finditer(text))
        if text.count("<!-- example") != len(markers):
            raise ValueError(f"Malformed example marker in {path.name}")
        for fence in re.finditer(
            r"^ {0,3}(?:`{3,}|~{3,})[ \t]*(?:haskell|hs)(?=[ \t\r\n])[^\n]*",
            text,
            re.MULTILINE | re.IGNORECASE,
        ):
            if not any(marker.start() <= fence.start() < marker.end() for marker in markers):
                raise ValueError(f"Unregistered Haskell example in {path.relative_to(root)}")
        for match in markers:
            kind, name = match["kind"] or "", match["id"]
            if name not in examples:
                raise ValueError(f"Unknown example {name} in {path.name}")
            field, language = required[kind]
            source = root / examples[name][field]
            if match["language"] != language or match["body"] != source.read_text():
                raise ValueError(f"{path.name}: {name} {field} differs from its source")
            seen.add((name, kind))
        targets = re.findall(r"\]\(([^)]+)\)", text)
        for attribute, value in re.findall(
            r"""\b(src|srcset|href)\s*=\s*["']([^"']+)["']""", text, re.IGNORECASE
        ):
            if attribute.lower() == "srcset":
                targets.extend(part.split()[0] for part in value.split(",") if part.strip())
            else:
                targets.append(value)
        for target in targets:
            if "://" in target or target.startswith("#"):
                continue
            if not (path.parent / target.split("#")[0]).is_file():
                raise ValueError(f"Broken local link in {path.name}: {target}")
    if not {(name, kind) for name in examples for kind in ["", "-output"]} <= seen:
        raise ValueError("An example has no displayed source or expected output")


def check(root: Path = ROOT) -> list[Entry]:
    """Validate the catalogue and documents under ``root``; return its entries."""
    examples = check_catalogue(root)
    check_documents(root, examples)
    return list(examples.values())


@functools.lru_cache(maxsize=4)
def _planned_executables(root: Path, mtime_ns: int) -> dict[str, str]:
    del mtime_ns
    plan_path = root / "dist-newstyle/cache/plan.json"
    plan = json.loads(plan_path.read_text())
    executables: dict[str, str] = {}
    for item in plan.get("install-plan", []):
        component = item.get("component-name") or ""
        bin_file = item.get("bin-file")
        if component.startswith("exe:") and isinstance(bin_file, str) and Path(bin_file).is_file():
            executables[component.removeprefix("exe:")] = bin_file
    return executables


def entry_command(entry: Entry, root: Path) -> list[str]:
    """Use a prebuilt executable from ``plan.json`` when present, else the declared command."""
    plan_path = root / "dist-newstyle/cache/plan.json"
    executable = entry.get("executable")
    if isinstance(executable, str) and plan_path.is_file():
        binary = _planned_executables(root, plan_path.stat().st_mtime_ns).get(executable)
        if binary is not None:
            return [binary]
    command = list(entry["command"])
    project_file = os.environ.get("LIBTMUX_CABAL_PROJECT_FILE")
    if project_file and len(command) >= 2 and command[:2] == ["cabal", "run"]:
        return ["cabal", "run", f"--project-file={project_file}", *command[2:]]
    return command


def run_entry(
    entry: Entry, root: Path = ROOT, endpoint: Endpoint = ("configured endpoint", None)
) -> None:
    """Check the command on one endpoint.

    The command is stopped after the entry's ``timeout`` seconds, or ``DEFAULT_TIMEOUT``.
    """
    timeout = entry.get("timeout", DEFAULT_TIMEOUT)
    expected = (root / entry["stdout"]).read_bytes()
    label, env = endpoint
    command = entry_command(entry, root)
    try:
        result = run(command, cwd=root, capture_output=True, timeout=timeout, env=env)
    except subprocess.TimeoutExpired as error:
        raise ValueError(
            f"Documented command timed out after {timeout} s: {entry['id']} ({label})"
        ) from error
    if result.returncode or result.stdout != expected or result.stderr:
        raise ValueError(
            f"Documented command failed: {entry['id']} ({label}); exit={result.returncode}; "
            f"stdout={result.stdout!r}; stderr={result.stderr!r}"
        )


def _run_release(entries: list[Entry], endpoint: Endpoint) -> None:
    with ThreadPoolExecutor(max_workers=WORKERS) as executor:
        futures = [executor.submit(run_entry, entry, endpoint=endpoint) for entry in entries]
        for future in futures:
            future.result()


def main() -> None:
    """Run the checks, and with ``--run`` execute each documented command."""
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--run", action="store_true", help="execute documented commands after provisioning"
    )
    args = parser.parse_args()
    entries = check()
    if args.run:
        primary, *floor = example_endpoints("3.3a")
        _run_release(entries, primary)
        for endpoint in floor:
            supported = [entry for entry in entries if entry["minimum_tmux"] == "3.3a"]
            _run_release(supported, endpoint)
            print(f"PASS: {len(supported)} documented commands on tmux 3.3a")
    print(f"PASS: {len(entries)} declared example, displayed assets and local guide links")


if __name__ == "__main__":
    main()
