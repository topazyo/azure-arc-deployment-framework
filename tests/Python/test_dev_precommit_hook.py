"""The pre-commit hook that scripts/Initialize-DevEnvironment.ps1 installs, compared with CI (AR-70)."""

from __future__ import annotations

import re
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
# An assignment at the start of a line, so a commented-out call does not count.
ANALYZER_CALL = re.compile(r"^\s*\$\w+ = Invoke-ScriptAnalyzer (.+)$", re.MULTILINE)


def _setup_script() -> str:
    return (REPO_ROOT / "scripts" / "Initialize-DevEnvironment.ps1").read_text(encoding="utf-8")


def _hook_text(variable: str = "preCommitPowerShellPath") -> str:
    """Return the body of the here-string written or assigned to $variable, by default the pre-commit.ps1 file."""
    bodies = re.findall(r"(?:\$(\w+) = )?@'\n((?:(?!'@).*\n)*)'@(?: \| Set-Content \$(\w+))?", _setup_script())
    found = [body for assigned, body, written in bodies if variable in (assigned, written)]
    assert len(found) == 1
    return found[0]


def _analyzer_arguments(text: str) -> list[str]:
    """Return the arguments of the one Invoke-ScriptAnalyzer call in text, without quotes."""
    calls = ANALYZER_CALL.findall(text)
    assert len(calls) == 1
    return calls[0].replace("'", "").split()


def test_hook_runs_the_analyzer_with_the_arguments_ci_uses() -> None:
    ci = (REPO_ROOT / ".github" / "workflows" / "ci.yml").read_text(encoding="utf-8")
    expected = _analyzer_arguments(ci)
    assert expected[-2:] == ["-Severity", "Error"]
    assert _analyzer_arguments(_hook_text()) == expected


def test_hook_throws_when_the_analyzer_returns_findings() -> None:
    pattern = r"^\$findings = Invoke-ScriptAnalyzer .+\nif \(\$findings\) \{\n.+\n    throw .+\n\}$"
    assert re.search(pattern, _hook_text(), re.MULTILINE)


def test_setup_script_does_not_run_the_pester_suite() -> None:
    assert "invoke-pester" not in _setup_script().lower()


def test_shell_hook_starts_the_script_next_to_it() -> None:
    hook = _hook_text("shellHook")
    assert ".git/hooks" not in hook
    script = '-File "$(dirname "$0")/pre-commit.ps1" -RepositoryRoot "$repo_root"'
    assert hook.splitlines()[-5:] == [
        "if command -v pwsh >/dev/null 2>&1; then",
        f"    pwsh -NoProfile {script}",
        "else",
        f"    powershell.exe -NoProfile -ExecutionPolicy Bypass {script}",
        "fi",
    ]


def test_hook_runs_both_python_tools_with_the_python_it_selected() -> None:
    calls = re.findall(r"^(.+) -m (\w+)", _hook_text(), re.MULTILINE)
    assert calls == [("& $python", "pytest"), ("& $python", "flake8")]
