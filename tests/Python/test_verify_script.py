"""Which Python verify.sh uses in a linked worktree, and what it reports when versions differ from the pins.

Each test runs a copy of the script in a temporary repository that has a linked worktree. The virtual environments
hold stubs: a stub records its calls and runs the real interpreter only for `python -`, the version comparison.
"""
import os
import shlex
import subprocess
import sys
from importlib.metadata import version
from pathlib import Path

import pytest

pytestmark = pytest.mark.skipif(sys.platform == "win32", reason="on Windows `bash` can be WSL")

SCRIPT = Path(".claude/skills/verify/verify.sh")
REPO = Path(__file__).resolve().parents[2]
FLAKE8 = "-m flake8 src/Python"
PYTEST = "-m pytest tests/Python -q"
STUB = """#!/bin/sh
printf '%s|%s|%s\\n' {name} "$PWD" "$*" >> {calls}
case "$1" in
  -) exec {python} "$@" ;;
  --version) echo "Python of {name}" ;;
esac
"""


class Sandbox:
    """A repository `main` with a linked worktree `linked`, and a path that stands in for the cloud environment."""

    def __init__(self, folder: Path, pins: dict[str, str]) -> None:
        folder = folder.resolve()  # the script reports resolved paths
        self.main = folder / "main"
        self.linked = folder / "linked"
        self.cloud = folder / "cloud-venv"
        self.calls_file = folder / "calls.txt"
        # A git hook sets GIT_DIR and others, which would point these commands at the real repository.
        self.env = {name: value for name, value in os.environ.items()
                    if not name.startswith("GIT_") and name != "CLAUDE_CODE_REMOTE"}
        self.env |= {"GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}

        # The copy must not reach the shared environment of a cloud session: it would run pip there.
        lines = (REPO / SCRIPT).read_text(encoding="utf-8").splitlines()
        assert lines.count("VENV=/opt/arc-venv") == 1
        lines[lines.index("VENV=/opt/arc-venv")] = f"VENV={shlex.quote(str(self.cloud))}"
        text = "\n".join(lines) + "\n"
        assert "/opt/arc-venv" not in text

        (self.main / SCRIPT).parent.mkdir(parents=True)
        (self.main / SCRIPT).write_text(text, encoding="utf-8")
        (self.main / "requirements.txt").write_text(
            "".join(f"{name}=={pin}\n" for name, pin in pins.items()), encoding="utf-8")
        self.git("init", "-q")
        self.git("add", "-A")
        self.git("-c", "user.name=t", "-c", "user.email=t@example.invalid", "commit", "-q", "-m", "first")
        self.git("update-ref", "refs/remotes/origin/main", "HEAD")
        self.git("worktree", "add", "-q", "--detach", str(self.linked))

    def git(self, *args: str) -> None:
        subprocess.run(["git", *args], cwd=self.main, env=self.env, check=True)

    def add_stub(self, name: str, venv: Path, python: str = "bin/python") -> Path:
        path = venv / python
        path.parent.mkdir(parents=True)
        path.write_text(STUB.format(name=name, calls=shlex.quote(str(self.calls_file)),
                                    python=shlex.quote(sys.executable)), encoding="utf-8")
        path.chmod(0o755)
        return path

    def verify(self, checkout: Path) -> tuple[int, list[str]]:
        """Run `verify.sh python` in a checkout: its exit code and its summary lines."""
        done = subprocess.run(["bash", str(checkout / SCRIPT), "python"], cwd=checkout, env=self.env,
                              capture_output=True, text=True, timeout=60)
        summary = done.stdout.partition("Summary for ")[2].splitlines()[1:]
        return done.returncode, [line.strip() for line in summary if "CI ONLY" not in line]

    def calls(self) -> list[tuple[str, Path, str]]:
        """Each recorded call as (stub, working directory, arguments), without the --version and `-` calls."""
        if not self.calls_file.exists():
            return []
        rows = [line.split("|", 2) for line in self.calls_file.read_text(encoding="utf-8").splitlines()]
        return [(name, Path(cwd), args) for name, cwd, args in rows if args not in ("-", "--version")]


def matching_pins() -> dict[str, str]:
    return {name: version(name) for name in ("pytest", "flake8")}


def passed(name: str) -> list[str]:
    return ["PASS     flake8", f"PASS     pytest (Python of {name})"]


@pytest.mark.parametrize("python", ["bin/python", "Scripts/python.exe"])
def test_worktree_without_venv_uses_the_one_of_the_main_checkout(tmp_path: Path, python: str) -> None:
    box = Sandbox(tmp_path, matching_pins())
    box.add_stub("main", box.main / ".venv", python)

    assert box.verify(box.linked) == (0, passed("main"))
    assert box.calls() == [("main", box.linked, FLAKE8), ("main", box.linked, PYTEST)]


def test_worktree_with_its_own_venv_uses_that(tmp_path: Path) -> None:
    box = Sandbox(tmp_path, matching_pins())
    box.add_stub("main", box.main / ".venv")
    box.add_stub("linked", box.linked / ".venv")

    assert box.verify(box.linked) == (0, passed("linked"))
    assert {name for name, _, _ in box.calls()} == {"linked"}


def test_cloud_environment_comes_first(tmp_path: Path) -> None:
    box = Sandbox(tmp_path, matching_pins())
    box.add_stub("main", box.main / ".venv")
    box.add_stub("linked", box.linked / ".venv")
    box.add_stub("cloud", box.cloud)

    assert box.verify(box.linked) == (0, passed("cloud"))
    assert {name for name, _, _ in box.calls()} == {"cloud"}


def test_no_venv_in_either_checkout_is_not_run(tmp_path: Path) -> None:
    box = Sandbox(tmp_path, matching_pins())

    assert box.verify(box.linked) == (3, ["NOT RUN  flake8: no virtual environment found",
                                          "NOT RUN  pytest: no virtual environment found"])


@pytest.mark.parametrize("owner", ["main", "linked"])
def test_versions_that_differ_from_the_pins_are_noted(tmp_path: Path, owner: str) -> None:
    box = Sandbox(tmp_path, {"arc-missing-a": "1.0", "pytest": "0.0.1", "arc-missing-b": "2.0"})
    stub = box.add_stub(owner, getattr(box, owner) / ".venv")
    shown = stub if owner == "main" else stub.relative_to(box.linked)

    note = (f"NOTE     {shown} does not match requirements.txt: arc-missing-a not installed (pin 1.0), "
            f"pytest {version('pytest')} (pin 0.0.1), arc-missing-b not installed (pin 2.0)")
    assert box.verify(box.linked) == (0, [note, *passed(owner)])


def test_cloud_environment_that_differs_is_installed_not_noted(tmp_path: Path) -> None:
    box = Sandbox(tmp_path, {"arc-missing-a": "1.0"})
    box.add_stub("cloud", box.cloud)  # its pip does nothing, so the difference stays

    reason = "the packages in requirements.txt could not be installed"
    assert box.verify(box.linked) == (3, [f"NOT RUN  flake8: {reason}", f"NOT RUN  pytest: {reason}"])
    assert [args.split()[:3] for _, _, args in box.calls()] == [["-m", "pip", "install"]]
