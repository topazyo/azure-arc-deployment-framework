"""requirements.txt pins the ML stack exactly, and src/ imports only declared distributions (AR-66).

AGENTS.md section 3 asks for exact pins of scikit-learn, joblib, scipy, numpy and pandas; the PR-72
card adds jsonschema, the sixth third-party module that src/ imports. setup.py declares ranges, not
exact pins; its pandas, scipy, joblib and jsonschema floors are checked here.
"""

from __future__ import annotations

import sys
from pathlib import Path

import pytest

# packaging is installed with pytest (a dev extra); it is not declared on its own.
from packaging.requirements import InvalidRequirement, Requirement
from packaging.utils import canonicalize_name
from packaging.version import Version

# A sibling test module: this import relies on pytest's default (prepend) import mode, which puts
# tests/Python on sys.path; setup.cfg sets no other mode.
from test_dependency_declarations import IMPORT_NAMES, _extras_requirements, _imported_modules, _setup_kwargs

REPO_ROOT = Path(__file__).resolve().parents[2]
REQUIREMENTS = REPO_ROOT / "requirements.txt"
SRC = REPO_ROOT / "src"

PINNED = ("numpy", "pandas", "scikit-learn", "scipy", "joblib", "jsonschema")

# The one requirements.txt line that is not a pin: the local package with its CI/dev extras.
EDITABLE_ENTRY = "-e .[dev,optional]"

# Lowest version setup.py may admit. pandas: format='ISO8601' in pd.to_datetime (pattern_analyzer.py)
# needs pandas 2.0. The others: the version CI tests (the requirements.txt pin's major.minor).
FLOORS = {
    "pandas": Version("2.0"),
    "scipy": Version("1.17"),
    "joblib": Version("1.6"),
    "jsonschema": Version("4.23"),
}


def _requirement_lines(text: str) -> list:
    """Return the requirement lines of a requirements file: comments and blank lines removed."""
    lines = []
    for raw in text.splitlines():
        line = raw.split("#", 1)[0].strip()
        if line:
            lines.append(line)
    return lines


def _exact_pin(line: str):
    """Return (canonical name, version) when line is a bare `name==version` pin, else None."""
    try:
        req = Requirement(line)
    except InvalidRequirement:
        return None
    if req.marker is not None or req.extras:
        return None
    specs = list(req.specifier)
    if len(specs) != 1 or specs[0].operator != "==" or specs[0].version.endswith(".*"):
        return None
    return canonicalize_name(req.name), specs[0].version


def _loose(lines) -> list:
    """Return the lines that are neither an exact pin nor the editable entry."""
    return [line for line in lines if line != EDITABLE_ENTRY and _exact_pin(line) is None]


def _pins(lines) -> dict:
    """Map canonical name -> list of pinned versions, for every exact-pin line."""
    pins: dict = {}
    for line in lines:
        pin = _exact_pin(line)
        if pin is not None:
            pins.setdefault(pin[0], []).append(pin[1])
    return pins


def _has_exact(spec: str) -> bool:
    """True when any specifier of the requirement pins one version ('==' or '===', not a '.*' wildcard)."""
    return any(
        s.operator in ("==", "===") and not s.version.endswith(".*") for s in Requirement(spec).specifier
    )


def _has_floor(spec: str, floor: Version) -> bool:
    """True when the requirement's highest '>=', '~=' or '==' bound is at or above floor.

    Other operators ('>', '<', '!=') set no floor here, so a requirement with only those returns False.
    """
    floors = [Version(s.version) for s in Requirement(spec).specifier if s.operator in (">=", "~=", "==")]
    return bool(floors) and max(floors) >= floor


def _local_modules(root: Path = SRC) -> set:
    """Top-level import names the repository provides under src/: packages with an __init__.py."""
    return {p.name for p in root.iterdir() if p.is_dir() and (p / "__init__.py").is_file()}


def _undeclared(modules, requirements, local) -> list:
    """Return imported top-level modules that are neither stdlib, local nor declared."""
    declared = set()
    for spec in requirements:
        name = canonicalize_name(Requirement(spec).name)
        declared.add(IMPORT_NAMES.get(name, name))
    return sorted(
        m for m in modules
        if m not in sys.stdlib_module_names and m not in local and m not in declared
    )


def _install_requires_for(package: str) -> list:
    return [
        s for s in _setup_kwargs()["install_requires"]
        if canonicalize_name(Requirement(s).name) == canonicalize_name(package)
    ]


@pytest.mark.parametrize("package", PINNED)
def test_ml_stack_exactly_pinned(package: str) -> None:
    pins = _pins(_requirement_lines(REQUIREMENTS.read_text(encoding="utf-8")))
    versions = pins.get(canonicalize_name(package), [])
    assert len(versions) == 1, (
        f"requirements.txt must pin {package} exactly once with '=='; found {versions or 'no pin'}"
    )


def test_requirements_lines_are_pins_or_the_editable_entry() -> None:
    lines = _requirement_lines(REQUIREMENTS.read_text(encoding="utf-8"))
    loose = _loose(lines)
    assert not loose, f"requirements.txt lines that are not exact '==' pins: {loose}"
    assert lines and lines[-1] == EDITABLE_ENTRY, (
        f"requirements.txt must end with {EDITABLE_ENTRY!r} after the pins; lines: {lines}"
    )


def test_setup_py_declares_ranges_not_exact_pins() -> None:
    # Exact pins belong in requirements.txt, not setup.py (plan D-10: pins in setup.py break
    # library consumers).
    kwargs = _setup_kwargs()
    declared = kwargs["install_requires"] + _extras_requirements(kwargs.get("extras_require", {}))
    exact = [s for s in declared if _has_exact(s)]
    assert not exact, f"setup.py pins exactly; move the pin to requirements.txt: {exact}"


@pytest.mark.parametrize("package", sorted(FLOORS))
def test_setup_py_floors(package: str) -> None:
    specs = _install_requires_for(package)
    assert len(specs) == 1, f"setup.py must declare {package} once; found {specs}"
    assert _has_floor(specs[0], FLOORS[package]), (
        f"setup.py requirement {specs[0]!r} must not admit {package} older than {FLOORS[package]}"
    )


def test_imported_third_party_modules_are_declared() -> None:
    modules = _imported_modules(SRC)
    expected = {IMPORT_NAMES.get(p, p) for p in PINNED}
    assert expected <= modules, f"the import scan missed {sorted(expected - modules)} under src/"
    undeclared = _undeclared(modules, _setup_kwargs()["install_requires"], _local_modules())
    assert not undeclared, f"src/ imports modules setup.py install_requires does not declare: {undeclared}"


def test_local_modules_are_the_python_package() -> None:
    assert _local_modules() == {"Python"}


@pytest.mark.parametrize(
    ("line", "expected"),
    [
        pytest.param("numpy==2.4.6", ("numpy", "2.4.6"), id="exact"),
        pytest.param("scikit_learn==1.9.1", ("scikit-learn", "1.9.1"), id="underscore-name"),
        pytest.param("numpy>=2.4.6", None, id="ge"),
        pytest.param("numpy==2.*", None, id="wildcard"),
        pytest.param("numpy==2.4.6,<3", None, id="two-specifiers"),
        pytest.param("numpy==2.4.6 ; python_version < '3.12'", None, id="marker"),
        pytest.param("pandas[performance]==3.1.2", None, id="extras"),
        pytest.param("numpy", None, id="bare"),
        pytest.param("-e .[dev,optional]", None, id="editable"),
    ],
)
def test_exact_pin_controls(line: str, expected) -> None:
    assert _exact_pin(line) == expected


@pytest.mark.parametrize(
    ("line", "loose"),
    [
        pytest.param("numpy==2.4.6", False, id="pin"),
        pytest.param("-e .[dev,optional]", False, id="editable"),
        pytest.param("numpy>=2.4.6", True, id="ge"),
        pytest.param("-r requirements-dev.txt", True, id="dash-r"),
        pytest.param("-c constraints.txt", True, id="dash-c"),
        pytest.param("--index-url https://example.invalid/simple", True, id="index-url"),
        pytest.param("--extra-index-url https://example.invalid/simple", True, id="extra-index-url"),
        pytest.param("-e .[dev]", True, id="other-editable"),
    ],
)
def test_loose_controls(line: str, loose: bool) -> None:
    assert (_loose([line]) == [line]) is loose


@pytest.mark.parametrize(
    ("spec", "expected"),
    [
        pytest.param("jsonschema==4.23.0", True, id="eq"),
        pytest.param("jsonschema===4.23.0", True, id="arbitrary-eq"),
        pytest.param("jsonschema==4.23.0; python_version >= '3.11'", True, id="marker"),
        pytest.param("jsonschema[format]==4.23.0", True, id="extras"),
        pytest.param("jsonschema==4.23.0,<5", True, id="two-specifiers"),
        pytest.param("jsonschema>=4.23", False, id="ge"),
        pytest.param("jsonschema==4.*", False, id="wildcard"),
        pytest.param("jsonschema", False, id="bare"),
    ],
)
def test_has_exact_controls(spec: str, expected: bool) -> None:
    assert _has_exact(spec) is expected


@pytest.mark.parametrize(
    ("spec", "expected"),
    [
        pytest.param("pandas>=2.0", True, id="ge-floor"),
        pytest.param("pandas>=3.1", True, id="ge-above"),
        pytest.param("pandas~=2.2", True, id="compatible"),
        pytest.param("pandas==2.2", True, id="eq"),
        pytest.param("pandas>=2.0,<4", True, id="bounded"),
        pytest.param("pandas>=1.0,>=2.0", True, id="two-floors"),
        pytest.param("pandas>=1.3.0", False, id="ge-below"),
        pytest.param("pandas", False, id="bare"),
        pytest.param("pandas<4", False, id="upper-only"),
        pytest.param("pandas!=1.5", False, id="ne-only"),
    ],
)
def test_has_floor_controls(spec: str, expected: bool) -> None:
    assert _has_floor(spec, Version("2.0")) is expected


def test_requirement_lines_strip_comments_and_blanks() -> None:
    text = "# header\n\nnumpy==2.4.6  # resolved on 3.11\n   \n-e .[dev,optional]\n"
    assert _requirement_lines(text) == ["numpy==2.4.6", "-e .[dev,optional]"]


def test_duplicate_pins_are_counted() -> None:
    assert _pins(["numpy==2.4.6", "NumPy==2.4.5"]) == {"numpy": ["2.4.6", "2.4.5"]}


def test_undeclared_controls() -> None:
    modules = {"numpy", "sklearn", "os", "Python", "yaml"}
    assert _undeclared(modules, ["numpy>=2", "scikit-learn>=1"], {"Python"}) == ["yaml"]
