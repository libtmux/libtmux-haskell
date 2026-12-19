# /// script
# requires-python = ">=3.12"
# dependencies = []
# ///
"""Check the public API's type contracts with ``ghc -fno-code``.

Each positive case under ``test/compile-pass`` must compile against the built
library. Each negative case under ``test/compile-fail`` must fail with one
specific GHC diagnostic, not merely fail.
"""

import json
import os
import subprocess
import sys
import tempfile
from collections.abc import Mapping
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parents[2]
sys.path.append(str(Path(__file__).resolve().parents[1] / "bounded"))

from bounded import BUILD, QUICK, output, run

PLAN = Path("dist-newstyle/cache/plan.json")
PACKAGES = ("base", "text", "libtmux-haskell")
WORKERS = min(4, os.cpu_count() or 2)


def project_args() -> list[str]:
    """Return Cabal project-file arguments when an explicit CI project is selected."""
    project_file = os.environ.get("LIBTMUX_CABAL_PROJECT_FILE")
    return [f"--project-file={project_file}"] if project_file else []


@dataclass(frozen=True)
class Rejection:
    """A source that must fail with a GHC error of ``code`` mentioning ``expected``."""

    source: str
    code: int | tuple[int, ...]
    expected: str


ACCEPTED = (
    "test/compile-pass/ValueApi.hs",
    "test/compile-pass/ObservationApi.hs",
    "test/compile-pass/QueryApi.hs",
    "test/compile-pass/AllQueryFields.hs",
    "test/compile-pass/MutationApi.hs",
    "test/compile-pass/CreationApi.hs",
    "test/compile-pass/ErrorApi.hs",
    "test/compile-pass/OptionsApi.hs",
    "test/compile-pass/ServerApi.hs",
    "test/compile-pass/ErgonomicsApi.hs",
    "test/compile-pass/ControlAndFetchApi.hs",
)
REJECTED = (
    Rejection("test/compile-fail/QueryFieldConstructor.hs", 76037, "PaneActive"),
    Rejection("test/compile-fail/QueryRetiredModule.hs", (61948, 87110), "LibTmux.Query.Pane"),
    Rejection("test/compile-fail/DimensionLiteral.hs", 39999, "Num Dimension"),
    Rejection("test/compile-fail/MixedIndices.hs", 83865, "Expected: PaneIndex -> WindowIndex"),
    Rejection("test/compile-fail/MixedIds.hs", 83865, "Expected: PaneId -> WindowId"),
    Rejection(
        "test/compile-fail/FixtureOriginCoercion.hs",
        18872,
        "LibTmux.Snapshot.Fixture.FixtureOrigin",
    ),
    Rejection("test/compile-fail/QueryMixedRows.hs", 83865, "Expected: Q.Field Pane Integer"),
    Rejection("test/compile-fail/QueryWrongOperand.hs", 83865, "Bool"),
    Rejection("test/compile-fail/QueryBooleanNumber.hs", 83865, "Expected: Q.Field Pane Integer"),
    Rejection(
        "test/compile-fail/QueryNumericText.hs",
        83865,
        "Actual: Q.Field Pane LibTmux.Value.Dimension",
    ),
    Rejection("test/compile-fail/QueryExprCoercion.hs", 18872, "coerce"),
    Rejection("test/compile-fail/QuerySourceCoercion.hs", 18872, "coerce"),
    Rejection("test/compile-fail/MutationWrongEntity.hs", 83865, "WindowRef"),
    Rejection("test/compile-fail/ResizeWrongEntity.hs", 83865, "WindowRef"),
    Rejection("test/compile-fail/RecoveryFromUmbrella.hs", 76037, "inspectCleanup"),
    Rejection("test/compile-fail/CreationEmptyArgv.hs", 83865, "NonEmpty"),
    Rejection("test/compile-fail/CreationConstructor.hs", 1928, "CreatedSession"),
    Rejection("test/compile-fail/CreationEmptyPane.hs", 76037, "EmptyPane"),
    Rejection(
        "test/compile-fail/OptionWrongScope.hs",
        39999,
        "OptionTargetFor",
    ),
    Rejection("test/compile-fail/OptionWrongValue.hs", 83865, "Bool"),
    Rejection("test/compile-fail/OptionKeyCoercion.hs", 18872, "coerce"),
    Rejection("test/compile-fail/DomainErrorRaw.hs", 39999, "ToDomainError"),
)


class TypeCheckError(Exception):
    """A type-contract case did not behave as declared."""


def library_units(plan: Mapping[str, Any]) -> list[str]:
    """Pick the one library unit of each package GHC is allowed to see.

    >>> plan = {"install-plan": [
    ...     {"id": "base-4.22", "pkg-name": "base"},
    ...     {"id": "text-2.1", "pkg-name": "text", "component-name": "lib"},
    ...     {"id": "text-2.1-test", "pkg-name": "text", "component-name": "test:unit"},
    ...     {"id": "libtmux-haskell-0.1-inplace", "pkg-name": "libtmux-haskell"},
    ... ]}
    >>> library_units(plan)
    ['base-4.22', 'text-2.1', 'libtmux-haskell-0.1-inplace']
    """
    units = []
    for name in PACKAGES:
        matches = {
            item["id"]
            for item in plan["install-plan"]
            if item.get("pkg-name") == name and (item.get("component-name") or "lib") == "lib"
        }
        if len(matches) != 1:
            raise TypeCheckError(f"Expected one library unit for {name}")
        units.append(matches.pop())
    return units


def reports_error(output: str, code: int | tuple[int, ...], expected: str) -> bool:
    """Whether GHC's JSON diagnostics hold an error with ``code`` that contains ``expected``.

    Lines that are not JSON diagnostics are ignored.

    >>> line = '{"severity": "Error", "code": 83865, "message": ["Expected: A", "Actual: B"]}'
    >>> reports_error("noise\\n" + line, 83865, "Expected: A Actual: B")
    True
    >>> reports_error(line, 39999, "Expected: A")
    False
    >>> reports_error(line.replace("Error", "Warning"), 83865, "Expected: A")
    False
    """
    codes = (code,) if isinstance(code, int) else code
    for line in output.splitlines():
        try:
            diagnostic = json.loads(line)
        except json.JSONDecodeError:
            continue
        if not isinstance(diagnostic, dict):
            continue
        message = diagnostic.get("message")
        text = " ".join(map(str, message)) if isinstance(message, list) else ""
        if (
            diagnostic.get("severity") == "Error"
            and diagnostic.get("code") in codes
            and expected in text
        ):
            return True
    return False


def ghc_environment(root: Path, scratch: Path) -> tuple[str, dict[str, str]]:
    """Resolve the Cabal-configured GHC executable and environment file once."""
    probe = (
        "import json, os, pathlib, shutil; "
        "env_file = os.environ.get('GHC_ENVIRONMENT'); "
        "content = pathlib.Path(env_file).read_text() if env_file and pathlib.Path(env_file).is_file() else ''; "
        "print(json.dumps({'ghc': shutil.which('ghc') or 'ghc', 'ghc_env': content, "
        "'env': {k: v for k, v in os.environ.items() "
        "if k in ('PATH', 'GHC_PACKAGE_PATH') or k.startswith('CABAL_')}}))"
    )
    raw = output(
        ["cabal", "exec", *project_args(), "--offline", "-v0", "--", sys.executable, "-c", probe],
        cwd=root,
        timeout=QUICK,
    )
    payload = json.loads(raw)
    env = dict(os.environ)
    env.update(payload["env"])
    if payload["ghc_env"]:
        saved_env = scratch / "ghc.env"
        saved_env.write_text(payload["ghc_env"])
        env["GHC_ENVIRONMENT"] = str(saved_env)
    return payload["ghc"], env


def compile_sources(
    root: Path,
    ghc: str,
    env: Mapping[str, str],
    units: list[str],
    scratch: Path,
    sources: tuple[str, ...] | list[str],
    *,
    capture: bool,
) -> subprocess.CompletedProcess[str]:
    """Typecheck ``sources`` against the exact library units, without generating code."""
    scratch.mkdir(parents=True, exist_ok=True)
    jobs = ["-j4"] if len(sources) > 1 else []
    command = [
        ghc,
        "-v0",
        "-fno-code",
        "-fforce-recomp",
        *jobs,
        "-XGHC2024",
        "-Wall",
        "-Werror",
        "-fdiagnostics-as-json",
        "-outputdir",
        str(scratch),
        "-hide-all-packages",
        *(argument for unit in units for argument in ("-package-id", unit)),
        *sources,
    ]
    if capture:
        return run(
            command,
            cwd=root,
            env=dict(env),
            check=False,
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            timeout=QUICK,
        )
    return run(command, cwd=root, env=dict(env), check=False, text=True, timeout=QUICK)


def _failing_sources(output_text: str, sources: tuple[str, ...] | list[str]) -> str:
    failed: list[str] = []
    for line in output_text.splitlines():
        try:
            diagnostic = json.loads(line)
        except json.JSONDecodeError:
            continue
        if isinstance(diagnostic, dict) and diagnostic.get("severity") == "Error":
            span = diagnostic.get("span")
            if isinstance(span, dict) and isinstance(span.get("file"), str):
                failed.append(span["file"])
    return ", ".join(dict.fromkeys(failed)) if failed else ", ".join(sources)


def check_accepted(
    root: Path,
    ghc: str,
    env: Mapping[str, str],
    units: list[str],
    scratch: Path,
    sources: tuple[str, ...] | list[str],
) -> None:
    """Require every positive ``sources`` case to compile."""
    result = compile_sources(root, ghc, env, units, scratch, sources, capture=True)
    if result.returncode:
        if result.stdout:
            print(result.stdout, file=sys.stderr, end="")
        raise TypeCheckError(f"Compilation failed: {_failing_sources(result.stdout, sources)}")


def check_rejected(
    root: Path,
    ghc: str,
    env: Mapping[str, str],
    units: list[str],
    scratch: Path,
    case: Rejection,
) -> None:
    """Require ``case.source`` to fail with its declared diagnostic."""
    result = compile_sources(root, ghc, env, units, scratch, [case.source], capture=True)
    if result.returncode == 0:
        raise TypeCheckError(f"Unexpected compilation success: {case.source}")
    if not reports_error(result.stdout, case.code, case.expected):
        print(result.stdout, file=sys.stderr, end="")
        raise TypeCheckError(f"Missing intended type error: {case.source}")


def check(root: Path = ROOT) -> str:
    """Build the library, run every case and return the pass summary."""
    if os.environ.get("LIBTMUX_CHECK_TYPES_NO_BUILD") != "1":
        run(
            ["cabal", "build", "lib:libtmux-haskell", *project_args(), "--offline", "-v0"],
            cwd=root,
            check=True,
            timeout=BUILD,
        )
    units = library_units(json.loads((root / PLAN).read_text()))
    with tempfile.TemporaryDirectory(prefix="libtmux-haskell-types-") as directory:
        scratch = Path(directory)
        ghc, env = ghc_environment(root, scratch)
        check_accepted(root, ghc, env, units, scratch / "accepted", ACCEPTED)
        with ThreadPoolExecutor(max_workers=WORKERS) as executor:
            futures = [
                executor.submit(
                    check_rejected,
                    root,
                    ghc,
                    env,
                    units,
                    scratch / f"reject-{index}",
                    case,
                )
                for index, case in enumerate(REJECTED)
            ]
            for future in futures:
                future.result()
    return (
        f"PASS: public API ({len(ACCEPTED)} positive and "
        f"{len(REJECTED)} intended negative compilation cases)"
    )


def main() -> None:
    """Run the checks and exit nonzero on the first failed case."""
    try:
        print(check())
    except (
        TypeCheckError,
        subprocess.CalledProcessError,
        subprocess.TimeoutExpired,
        OSError,
        ValueError,
    ) as error:
        sys.exit(f"Type check failed: {error}")


if __name__ == "__main__":
    main()
