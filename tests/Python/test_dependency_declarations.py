"""Every distribution setup.py declares must be imported by the shipped code under src/.

Extras entries may instead be listed developer tools (AR-66).
"""

from __future__ import annotations

import ast
import re
from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).resolve().parents[2]
SETUP_PY = REPO_ROOT / "setup.py"
SRC = REPO_ROOT / "src"

# Distribution name -> import name, only where they differ.
IMPORT_NAMES = {"scikit-learn": "sklearn"}

# Developer tools that extras_require may list without src/ importing them.
DEV_TOOLS = frozenset({"pytest", "pytest-cov", "black", "flake8", "mypy"})

_NAME = re.compile(r"[A-Za-z0-9._-]+")


def _requirement_name(spec: str) -> str:
    """Return the PEP 508 distribution name at the start of a requirement."""
    match = _NAME.match(spec)
    if match is None:
        raise AssertionError(f"cannot read a distribution name from {spec!r}")
    return match.group(0)


def _setup_kwargs() -> dict:
    """Read install_requires and extras_require from setup.py without running it."""
    tree = ast.parse(SETUP_PY.read_bytes(), filename=str(SETUP_PY))
    for node in ast.walk(tree):
        if isinstance(node, ast.Call) and isinstance(node.func, ast.Name) and node.func.id == "setup":
            return {
                kw.arg: ast.literal_eval(kw.value)
                for kw in node.keywords
                if kw.arg in ("install_requires", "extras_require")
            }
    raise AssertionError("setup() call not found in setup.py")


def _imported_modules(root: Path = SRC) -> set:
    """Return the top-level absolute module names imported anywhere under root."""
    modules: set = set()
    for path in sorted(root.rglob("*.py")):
        tree = ast.parse(path.read_bytes(), filename=str(path))
        for node in ast.walk(tree):
            if isinstance(node, ast.Import):
                for alias in node.names:
                    modules.add(alias.name.split(".")[0])
            elif isinstance(node, ast.ImportFrom) and node.level == 0 and node.module:
                modules.add(node.module.split(".")[0])
    return modules


def _import_name(spec: str) -> str:
    name = _requirement_name(spec)
    return IMPORT_NAMES.get(name, name)


def _unused(requirements, modules, allowed=frozenset()) -> list:
    """Return the requirements that are neither allowed nor imported."""
    unused = []
    for spec in requirements:
        if _requirement_name(spec) in allowed:
            continue
        if _import_name(spec) not in modules:
            unused.append(spec)
    return unused


def _extras_requirements(extras: dict) -> list:
    return [spec for group in extras.values() for spec in group]


def test_declared_runtime_deps_are_imported() -> None:
    requirements = _setup_kwargs()["install_requires"]
    assert requirements, "setup.py declares no install_requires"
    unused = _unused(requirements, _imported_modules())
    assert unused == [], (
        f"install_requires names distributions that nothing under src/ imports: {unused}. "
        "Remove them, or add the import name to IMPORT_NAMES if it differs from the distribution name."
    )


def test_extras_are_imported_or_dev_tools() -> None:
    extras = _setup_kwargs()["extras_require"]
    assert extras and "dev" in extras, "setup.py extras_require is missing or has no 'dev' group"
    unused = _unused(_extras_requirements(extras), _imported_modules(), DEV_TOOLS)
    assert unused == [], (
        f"extras_require names distributions that nothing under src/ imports and that are not "
        f"listed developer tools {sorted(DEV_TOOLS)}: {unused}"
    )


def test_import_scan_reads_shipped_code() -> None:
    modules = _imported_modules()
    for name in ("numpy", "pandas", "sklearn", "jsonschema"):
        assert name in modules
    # Absent as top-level names: pytest (a test dependency) and the first-party modules
    # logging_config and model_trainer, which src/ imports relatively or as Python.common.logging_config.
    for name in ("pytest", "logging_config", "model_trainer"):
        assert name not in modules


@pytest.mark.parametrize(
    ("spec", "expected"),
    [
        pytest.param("numpy>=1.19.0", "numpy", id="pin"),
        pytest.param("pkg[extra]>=1", "pkg", id="extra"),
        pytest.param('pkg; python_version < "3.9"', "pkg", id="marker"),
        pytest.param("pkg @ https://example.invalid/pkg.whl", "pkg", id="url"),
        pytest.param("pkg~=1.0", "pkg", id="compat"),
        pytest.param("pkg!=1.0", "pkg", id="exclude"),
    ],
)
def test_requirement_name(spec: str, expected: str) -> None:
    assert _requirement_name(spec) == expected


@pytest.mark.parametrize(
    ("requirements", "allowed", "expected"),
    [
        pytest.param(["not-a-real-dist>=1.0"], None, ["not-a-real-dist>=1.0"], id="unused"),
        pytest.param(["scikit-learn>=0.24.0"], None, [], id="mapped"),
        pytest.param(["pytest>=6.0.0"], DEV_TOOLS, [], id="tool"),
        pytest.param(["pytest>=6.0.0"], None, ["pytest>=6.0.0"], id="tool-not-runtime"),
        pytest.param(["not-a-real-dist>=1.0"], DEV_TOOLS, ["not-a-real-dist>=1.0"], id="extra-unused"),
        pytest.param(["numpy>=1.19.0"], DEV_TOOLS, [], id="extra-imported"),
    ],
)
def test_unused_requirements_controls(requirements, allowed, expected) -> None:
    modules = _imported_modules()
    if allowed is None:
        # Runtime rows call _unused as test_declared_runtime_deps_are_imported does: no allowance.
        result = _unused(requirements, modules)
    else:
        result = _unused(requirements, modules, allowed)
    assert result == expected


def test_extras_requirements_reads_every_group() -> None:
    extras = {"dev": ["pytest"], "optional": ["not-a-real-dist>=1.0"]}
    assert _extras_requirements(extras) == ["pytest", "not-a-real-dist>=1.0"]
