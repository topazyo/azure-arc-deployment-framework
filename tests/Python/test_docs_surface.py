"""Static checks that the docs only name commands, flags, paths and keys that exist.

Nothing in a doc is executed. The change that corrects a doc enrols it in ``CHECKED_DOCS``
with the rules it must satisfy from then on.

C1 PowerShell commands      C2 bash continuations in PowerShell   C3 Python CLI flags
C4 repository paths         C5 ValidateSet literals               C6 python fences, edit residue
C7 ai_config keys           C8 validation fixture keys

The last section checks src/config: loaded code names each file or the file is listed, and the
troubleshooting patterns name no command.
"""

from __future__ import annotations

import ast
import json
import re
import subprocess
import textwrap
from dataclasses import dataclass, field
from functools import lru_cache
from pathlib import Path, PurePosixPath
from typing import Any, Callable, Iterator

import pytest
from pyflakes import checker as pyflakes_checker
from pyflakes import messages as pyflakes_messages

REPO_ROOT = Path(__file__).resolve().parents[2]
ALLOWLIST = json.loads(
    (Path(__file__).parent / "data" / "docs_surface_allowlist.json").read_text(encoding="utf-8")
)

# Doc path -> rule ids it must satisfy, for example {"docs/Usage.md": ("C1",)}.
CHECKED_DOCS: dict[str, tuple[str, ...]] = {
    "docs/CLI-Reference.md": ("C1", "C2", "C3", "C4", "C5", "C6"),
    "docs/Usage.md": ("C1", "C2", "C3", "C4", "C5", "C6"),
    "README.md": ("C1", "C2", "C3", "C4", "C5", "C6"),
    "docs/runbooks/Operations-Runbook.md": ("C1", "C2", "C3", "C4", "C5", "C6"),
    "docs/Installation.md": ("C1", "C2", "C3", "C4", "C5", "C6"),
    "src/Python/README.md": ("C1", "C2", "C3", "C4", "C5", "C6"),
    "docs/Configuration.md": ("C7",),
    "docs/Model-Training.md": ("C7",),
    "docs/AI-Components.md": ("C1", "C5", "C6"),
}
RUNBOOK = "docs/runbooks/Operations-Runbook.md"

VERB_NOUN = r"[A-Z][A-Za-z]*-[A-Z]\w*"
CLI_SCRIPTS = ("invoke_ai_engine.py", "run_predictor.py")


@dataclass
class Fence:
    lang: str
    line: int  # line number of the first line of text
    text: str


@dataclass
class Doc:
    path: str
    text: str
    fences: list[Fence] = field(default_factory=list)
    prose: list[tuple[int, str]] = field(default_factory=list)

    def fences_in(self, *langs: str) -> list[Fence]:
        return [fence for fence in self.fences if fence.lang in langs]

    def spans(self) -> Iterator[tuple[int, str]]:
        """Inline code spans outside fences."""
        for number, line in self.prose:
            for match in re.finditer(r"(?<!`)`([^`]+)`(?!`)", line):
                yield number, match.group(1).strip()


def parse_doc(path: str, text: str) -> Doc:
    doc = Doc(path, text)
    if path.endswith(".ps1"):
        doc.fences.append(Fence("powershell", 1, text))
        return doc
    current: Fence | None = None
    for number, line in enumerate(text.splitlines(), 1):
        marker = re.match(r"\s*```\s*([\w-]*)", line)
        if marker and marker.group(1) and current is not None:
            raise ValueError(f"{path}:{number}: fence opened inside the fence from line {current.line - 1}")
        if marker and current is None:
            current = Fence(marker.group(1).lower(), number + 1, "")
            doc.fences.append(current)
        elif marker:
            current = None
        elif current is not None:
            current.text += line + "\n"
        else:
            doc.prose.append((number, line))
    if current is not None:
        raise ValueError(f"{path}:{current.line - 1}: fence never closed")
    return doc


# --- repository facts, read once -------------------------------------------------------


@lru_cache(maxsize=None)
def tracked_paths() -> frozenset[str]:
    """Tracked files and every directory that holds one, with exact case."""
    files = subprocess.run(
        ["git", "ls-files"], cwd=REPO_ROOT, check=True, capture_output=True, text=True
    ).stdout.splitlines()
    parents = {str(parent) for name in files for parent in PurePosixPath(name).parents}
    return frozenset(files) | parents - {"."}


@lru_cache(maxsize=None)
def powershell_sources() -> dict[str, str]:
    return {
        name: (REPO_ROOT / name).read_text(encoding="utf-8-sig")
        for name in sorted(tracked_paths())
        if name.startswith("src/Powershell/") and name.endswith(".ps1")
    }


@lru_cache(maxsize=None)
def exported_functions() -> frozenset[str]:
    manifest = (REPO_ROOT / "src/Powershell/AzureArcFramework.psd1").read_text(encoding="utf-8-sig")
    block = re.search(r"FunctionsToExport\s*=\s*@\((.*?)\)", manifest, re.DOTALL)
    assert block, "FunctionsToExport not found in the module manifest"
    return frozenset(name.lower() for name in re.findall(r"'([\w-]+)'", block.group(1)))


@lru_cache(maxsize=None)
def defined_functions() -> frozenset[str]:
    found: set[str] = set()
    for text in powershell_sources().values():
        found.update(name.lower() for name in re.findall(rf"(?im)^\s*function\s+({VERB_NOUN})", text))
    return frozenset(found)


@lru_cache(maxsize=None)
def cli_flags(script: str) -> frozenset[str]:
    tree = ast.parse((REPO_ROOT / "src/Python" / script).read_text(encoding="utf-8"))
    return frozenset({"--help"}) | {
        arg.value
        for node in ast.walk(tree)
        if isinstance(node, ast.Call) and getattr(node.func, "attr", "") == "add_argument"
        for arg in node.args
        if isinstance(arg, ast.Constant) and str(arg.value).startswith("--")
    }


@lru_cache(maxsize=None)
def validate_sets() -> dict[tuple[str, str], frozenset[str]]:
    """(function, parameter) -> allowed values, for exported functions."""
    sets: dict[tuple[str, str], frozenset[str]] = {}
    pattern = r"\[ValidateSet\(([^)]*)\)\]\s*(?:\[[^\]]*\]+\s*)*\$(\w+)"
    for text in powershell_sources().values():
        parts = re.split(rf"(?im)^\s*function\s+({VERB_NOUN})", text)
        for name, body in zip(parts[1::2], parts[2::2]):
            for values, parameter in re.findall(pattern, body):
                allowed = {value.lower() for value in re.findall(r"""['"]([^'"]*)['"]""", values)}
                key = (name.lower(), parameter.lower())
                if key[0] in exported_functions():
                    sets[key] = sets.get(key, frozenset()) | allowed
    return sets


# --- PowerShell text -------------------------------------------------------------------

_PS_OPAQUE = re.compile(
    r"<#.*?#>|@'\n.*?\n'@|@\"\n.*?\n\"@|'(?:[^']|'')*'|\"(?:`.|\"\"|[^\"`])*\"|(?<![^\s;{}()|])#[^\n]*",
    re.DOTALL,
)
_PS_COMMAND = re.compile(rf"(?m)(?:^|[|;{{}}(=&])[ \t]*({VERB_NOUN})(?![\w.\\/-])(?!\s*=)")


def mask_powershell(text: str) -> str:
    """Blank comments and strings and join backtick continuations, keeping every offset."""

    def blank(match: re.Match[str]) -> str:
        return re.sub(r"[^\n]", "_" if match.group()[0] in "'\"@" else " ", match.group())

    return _PS_OPAQUE.sub(blank, text).replace("`\n", "  ")


def powershell_commands(text: str) -> Iterator[tuple[int, str, int]]:
    """(line offset, command, end offset) for each statement-leading Verb-Noun."""
    for match in _PS_COMMAND.finditer(mask_powershell(text)):
        yield text.count("\n", 0, match.start(1)), match.group(1), match.end(1)


# --- checkers --------------------------------------------------------------------------


def check_c1(doc: Doc) -> list[str]:
    fences = doc.fences_in("powershell", "ps1", "pwsh")
    allowed = [*ALLOWLIST["commands"], *ALLOWLIST["doc_commands"].get(doc.path, {})]
    callable_names = exported_functions() | {name.lower() for name in allowed}
    for fence in fences:
        callable_names |= {
            name.lower() for name in re.findall(rf"(?i)\bfunction\s+({VERB_NOUN})", mask_powershell(fence.text))
        }
    found = [
        (fence.line + offset, name)
        for fence in fences
        for offset, name, _ in powershell_commands(fence.text)
        if name.lower() not in callable_names
    ]
    for line, span in doc.spans():
        match = re.match(rf"({VERB_NOUN})(?![\w.\\/-])(\s+\S)?", span)
        if match:
            known = callable_names if match.group(2) else callable_names | defined_functions()
            if match.group(1).lower() not in known:
                found.append((line, match.group(1)))
    return [f"{doc.path}:{line}: C1 {name} is not a callable command" for line, name in found]


def check_c2(doc: Doc) -> list[str]:
    return [
        f"{doc.path}:{fence.line + offset}: C2 bash-style continuation in PowerShell"
        for fence in doc.fences_in("powershell", "ps1", "pwsh")
        for offset, line in enumerate(fence.text.splitlines())
        if re.search(r"\s\\\s*$", line)
    ]


def check_c3(doc: Doc) -> list[str]:
    problems = []
    blocks = [(fence.line, fence.text, True) for fence in doc.fences]
    blocks += [(number, line, False) for number, line in doc.prose]
    scripts = "|".join(re.escape(script) for script in CLI_SCRIPTS)
    for first, text, is_code in blocks:
        joined = re.sub(r"[\\`]\n", "  ", text) if is_code else text
        for match in re.finditer(rf"({scripts})(.*?)(?={scripts}|\n|$)", joined):
            rest = re.split(r"&&|[;|]", match.group(2))[0] if is_code else match.group(2)
            for flag in re.finditer(r"(?<![\w-])--[A-Za-z][\w-]*", rest):
                if flag.group() not in cli_flags(match.group(1)):
                    line = first + text.count("\n", 0, match.start(2) + flag.start())
                    problems.append(f"{doc.path}:{line}: C3 {match.group(1)} has no {flag.group()}")
    return problems


def check_c4(doc: Doc) -> list[str]:
    top_level = {path.split("/")[0].lower() for path in tracked_paths()}
    candidates = [(line, span, True) for line, span in doc.spans()]
    for fence in doc.fences:
        candidates += [(fence.line + n, line, False) for n, line in enumerate(fence.text.splitlines())]
    problems = []
    for line, text, is_span in candidates:
        for token in re.findall(r"""[^\s'"`(),;=\[\]]+""", text):
            path = token.replace("\\", "/").rstrip("/.:")
            path = path[2:] if path.startswith("./") else path
            if re.search(r"[*?<>${}|:]|^[/~]|^\.\.|//", path) or "/" not in path:
                continue
            first, has_extension = path.split("/")[0].lower(), bool(PurePosixPath(path).suffix)
            if first not in top_level and not (is_span and has_extension):
                continue
            relative = str(PurePosixPath(doc.path).parent / path)
            if not {path, relative} & (tracked_paths() | set(ALLOWLIST["paths"])):
                problems.append(f"{doc.path}:{line}: C4 {path} is not tracked (exact case)")
    basenames = {PurePosixPath(path).name for path in tracked_paths()}
    for line, text in enumerate(doc.text.splitlines(), 1):
        for name in re.findall(r"(?<![\w./\\-])([\w-]+\.md|requirements[\w-]*\.txt)\b", text):
            if name not in basenames:
                problems.append(f"{doc.path}:{line}: C4 {name} is not tracked (exact case)")
    return problems


def call_text(text: str, end: int) -> str:
    """The rest of the call that starts before ``end``, with comments and nested (...) and {...} blanked."""
    rest = mask_powershell(text)[end:]
    while (blanked := re.sub(r"\([^()]*\)|\{[^{}]*\}", lambda m: " " * len(m.group()), rest)) != rest:
        rest = blanked
    rest = re.split(r"[\n|;})]", rest)[0]
    return "".join(" " if mask == " " else char for char, mask in zip(text[end:], rest))


# `-Parameter`: `A` or `B` in prose, and Parameter = 'A' in a splatted hashtable.
_DOCUMENTED_VALUES = re.compile(
    r"""(?:`-(\w+)`:\s*|(?:^|[;{])\s*(\w+)\s*=\s*)((?:(?:,|\s|or\b)*[`'"]\w[\w.-]*[`'"])+)"""
)


def check_c5(doc: Doc) -> list[str]:
    problems = []
    for fence in doc.fences_in("powershell", "ps1", "pwsh"):
        for offset, name, end in powershell_commands(fence.text):
            for parameter, value in re.findall(r"""-(\w+)[\s:]+['"]?(\w[\w.-]*)""", call_text(fence.text, end)):
                allowed = validate_sets().get((name.lower(), parameter.lower()))
                if allowed is not None and value.lower() not in allowed:
                    problems.append(f"{doc.path}:{fence.line + offset}: C5 {name} -{parameter} rejects {value}")
    by_parameter: dict[str, frozenset[str]] = {}
    for (_, parameter), allowed in validate_sets().items():
        by_parameter[parameter] = by_parameter.get(parameter, frozenset()) | allowed
    for line, text in enumerate(doc.text.splitlines(), 1):
        for match in _DOCUMENTED_VALUES.finditer(text):
            parameter = match.group(1) or match.group(2)
            allowed = by_parameter.get(parameter.lower())
            for value in re.findall(r"""[`'"]([\w.-]+)[`'"]""", match.group(3)):
                if allowed is not None and value.lower() not in allowed:
                    problems.append(f"{doc.path}:{line}: C5 -{parameter} rejects {value}")
    return problems


def check_c6(doc: Doc) -> list[str]:
    problems = [
        f"{doc.path}:{number}: C6 edit residue"
        for number, line in enumerate(doc.text.splitlines(), 1)
        if re.search(r"removed by the diff|removed by this replacement|section was replaced by|is also removed", line)
    ]
    for fence in doc.fences_in("python", "py"):
        try:
            tree = ast.parse(textwrap.dedent(fence.text))
        except SyntaxError as error:
            problems.append(f"{doc.path}:{fence.line + (error.lineno or 1) - 1}: C6 {error.msg}")
            continue
        found = [
            (message.lineno, message.message % message.message_args)
            for message in pyflakes_checker.Checker(tree).messages
            if not isinstance(message, pyflakes_messages.UnusedImport)
            and not set(map(str, message.message_args)) & set(ALLOWLIST["python_placeholders"].get(doc.path, {}))
        ]
        for node in ast.walk(tree):
            modules = [alias.name for alias in node.names] if isinstance(node, ast.Import) else []
            modules += [node.module or ""] if isinstance(node, ast.ImportFrom) else []
            for module in modules:
                path = "src/" + module.removeprefix("src.").replace(".", "/")
                if module.startswith(("Python.", "src.")) and not {path, path + ".py"} & tracked_paths():
                    found.append((node.lineno, f"no module {module}"))
        problems += [f"{doc.path}:{fence.line + line - 1}: C6 {text}" for line, text in found]
    return problems


def check_c7(doc: Doc) -> list[str]:
    keys = [
        (number, key)
        for number, line in doc.prose
        for key in re.findall(r"^\s*[*-]\s+(?:\*\*)?`([a-z]\w*)`", line)
    ]
    for fence in doc.fences_in("json", "python", "py"):
        is_json = fence.lang == "json"
        pattern = r'"([a-z]\w*)"\s*:' if is_json else r"'([a-z]+_\w+)'"
        for offset, line in enumerate(fence.text.splitlines()):
            searched = line if is_json else line.partition("#")[2]
            keys += [(fence.line + offset, key) for key in re.findall(pattern, searched)]
    source = "\n".join(
        (REPO_ROOT / name).read_text(encoding="utf-8")
        for name in sorted(tracked_paths())
        if name.startswith("src/Python/") and name.endswith(".py")
    )
    words = set(re.findall(r"\w+", source)) | set(ALLOWLIST["config_keys"])
    return [f"{doc.path}:{line}: C7 src/Python never reads {key}" for line, key in keys if key not in words]


def json_names(value: Any) -> Iterator[str]:
    if isinstance(value, dict):
        yield from value
        value = list(value.values())
    if isinstance(value, list):
        for item in value:
            yield from json_names(item)
    elif isinstance(value, str):
        yield value


def check_c8(doc: Doc) -> list[str]:
    finder = powershell_sources()["src/Powershell/remediation/Find-IssuePatterns.ps1"]
    operators = set(re.findall(r'(?m)^\s*"(\w+)"\s*\{', finder.split("switch ($operator)")[1]))
    problems, names = [], set()
    if not re.search(r"Location:\s*`?[\w./-]+\.json", doc.text):
        problems.append(f"{doc.path}:1: C8 no fixture Location to check against")
    for number, line in doc.prose:
        location = re.search(r"Location:\s*`?([\w./-]+\.json)", line)
        if line.startswith("## "):
            names = set()
        elif location:
            names = set(json_names(json.loads((REPO_ROOT / location.group(1)).read_text(encoding="utf-8"))))
        elif names:
            for key in re.findall(r"`(\w+)`", line):
                if key not in names | operators:
                    problems.append(f"{doc.path}:{number}: C8 {key} is not in the fixture")
    return problems


CHECKERS: dict[str, Callable[[Doc], list[str]]] = {
    "C1": check_c1, "C2": check_c2, "C3": check_c3, "C4": check_c4,
    "C5": check_c5, "C6": check_c6, "C7": check_c7, "C8": check_c8,
}


def problems_in(checked: dict[str, tuple[str, ...]]) -> list[str]:
    """Run each doc's rules. An unknown doc or rule id raises instead of passing."""
    return [
        problem
        for path, rules in checked.items()
        for doc in [parse_doc(path, (REPO_ROOT / path).read_text(encoding="utf-8-sig"))]
        for rule in rules
        for problem in CHECKERS[rule](doc)
    ]


# doc_commands keys of docs that C1 does not check, each with the reason it stays.
DOC_COMMANDS_WITHOUT_C1 = {
    "CONTRIBUTING.md": "not in CHECKED_DOCS; test_doc_commands_apply_to_that_doc_only uses its Test-Function entry",
}


def c1_docs(checked: dict[str, tuple[str, ...]]) -> list[str]:
    return [path for path, rules in checked.items() if "C1" in rules]


def dead_doc_commands(checked: dict[str, tuple[str, ...]]) -> list[str]:
    """doc_commands entries of C1 docs that C1 does not need: with the entry alone removed, no C1 problem names it."""
    dead = []
    for path in c1_docs(checked):
        entries = ALLOWLIST["doc_commands"].get(path, {})
        for name in entries:
            with pytest.MonkeyPatch.context() as patch:
                patch.setitem(
                    ALLOWLIST["doc_commands"], path, {key: value for key, value in entries.items() if key != name}
                )
                found = problems_in({path: ("C1",)})
            reported = {
                match.group(1).lower()
                for problem in found
                if (match := re.search(r": C1 (\S+) is not a callable command$", problem))
            }
            if name.lower() not in reported:
                dead.append(f"{path}: {name}")
    return dead


# --- tests -----------------------------------------------------------------------------


def fenced(lang: str, *lines: str) -> str:
    return "\n".join([f"```{lang}", *lines, "```"])


FIXTURE = "- Location: tests/Powershell/fixtures/issue_patterns_sample.json\n"

# (rule, doc text, [(line, word in the message), ...]); an empty list must stay silent.
CONTROLS: dict[str, tuple[str, str, list[tuple[int, str]]]] = {
    "c1-unknown": ("C1", fenced("powershell", "Get-Fake"), [(2, "Get-Fake")]),
    "c1-assigned": ("C1", fenced("powershell", "", "$x = Get-Fake"), [(3, "Get-Fake")]),
    "c1-piped": ("C1", fenced("powershell", "1 | Get-Fake"), [(2, "Get-Fake")]),
    "c1-known": ("C1", fenced("powershell", "New-ArcDeployment -ServerName Foo-Bar", "Write-HOST 'x'"), []),
    "c1-same-doc": ("C1", fenced("powershell", "function Get-Local { 1 }", "Get-Local"), []),
    "c1-opaque": (
        "C1",
        fenced(
            "powershell",
            "# $x = Get-Fake", "Write-Host '; Get-Fake'", "<#", "Get-Fake", "#>", '$x = @"', "Get-Fake", '"@',
        ),
        [],
    ),
    "c1-after-comment-quote": ("C1", fenced("powershell", "# don't", "Get-Fake", "# won't"), [(3, "Get-Fake")]),
    "c1-span-call": ("C1", "Run `Get-RemoteServiceStatus -Detailed`.", [(1, "Get-RemoteServiceStatus")]),
    "c1-span-name": ("C1", "`Get-RemoteServiceStatus` and `Get-Fake`", [(1, "Get-Fake")]),
    "c1-span-allowed": ("C1", "`Connect-AzAccount`, then `pytest-cov`", []),
    "c1-indented-fence": ("C1", "1. x\n   ```powershell\n   $a = 1 `\n     + 2\n   Get-Fake\n   ```", [(5, "Get-Fake")]),
    "c1-other-language": ("C1", fenced("bash", "Get-Fake"), []),
    "c2-continuation": ("C2", fenced("powershell", "New-ArcDeployment \\", "  -ServerName x"), [(2, "continuation")]),
    "c2-allowed": ("C2", fenced("bash", "python x.py \\", "  --y") + "\n" + fenced("powershell", "cd C:\\"), []),
    "c3-prose": ("C3", "`run_predictor.py` takes `--modeldir`.\nSet `--modeldir` first.", [(1, "--modeldir")]),
    "c3-continued": ("C3", fenced("bash", "python run_predictor.py \\", "  --modeldir x"), [(3, "--modeldir")]),
    "c3-backtick": ("C3", fenced("powershell", "python run_predictor.py `", "  --modeldir x"), [(3, "--modeldir")]),
    "c3-each-script": (
        "C3",
        "`invoke_ai_engine.py` has `--modeldir`, `run_predictor.py` has `--modeldir`",
        [(1, "run_predictor.py has no")],
    ),
    "c3-allowed": (
        "C3",
        fenced("bash", "python --x invoke_ai_engine.py --help --modeldir=x | tool --other", "pytest --cov"),
        [],
    ),
    "c4-case": (
        "C4",
        'Run `pwsh -Command "Invoke-Pester -Path ./tests/PowerShell -CI"`',
        [(1, "tests/PowerShell")],
    ),
    "c4-bare-name": ("C4", "Update CHANGELOG.md\n`requirements-dev.txt`", [(1, "CHANGELOG.md"), (2, "requirements-dev")]),
    "c4-fence": (
        "C4",
        fenced("powershell", "", r"Import-Module .\src\PowerShell\AzureArcFramework.psd1"),
        [(3, "src/PowerShell")],
    ),
    "c4-missing": ("C4", "`src/Nope.py` and `VIBE/audit/X.md`", [(1, "src/Nope.py"), (1, "VIBE/audit/X.md")]),
    "c4-allowed": (
        "C4",
        "`tests/Powershell/` `runbooks/Operations-Runbook.md` `/var/src/x.py` `https://a.b/src/x.py` "
        "`src/**/*.py` `src/<name>.py` `$root/src/x.py` `src/Python/models_placeholder/` `and/or` "
        "`feature/x` Usage.md requirements.txt servers.txt\n" + fenced("powershell", r"$log = '.\Logs\drift.log'"),
        [],
    ),
    "c5-rejected": ("C5", fenced("powershell", "", "Get-PredictiveInsights -AnalysisType Nope"), [(3, "Nope")]),
    "c5-continued": (
        "C5",
        fenced("powershell", "Get-PredictiveInsights -ServerName x `", "  -AnalysisType 'Nope'"),
        [(2, "Nope")],
    ),
    "c5-after-switch": (
        "C5",
        fenced("powershell", "Get-PredictiveInsights -Verbose -AnalysisType Nope"),
        [(2, "Nope")],
    ),
    "c5-after-group": (
        "C5",
        fenced("powershell", "Get-PredictiveInsights -ServerName (Get-Content x | Select -First 1) -AnalysisType Nope"),
        [(2, "Nope")],
    ),
    "c5-prose": ("C5", "* `-AnalysisType`: `Full` or `Nope`; runs.", [(1, "Nope")]),
    "c5-splat": ("C5", fenced("powershell", "$p = @{", "  AnalysisType = 'Nope'", "}"), [(3, "Nope")]),
    "c5-allowed": (
        "C5",
        fenced(
            "powershell",
            'Get-PredictiveInsights -AnalysisType "full"',
            "Get-PredictiveInsights -AnalysisType $x; Get-Other -AnalysisType Nope",
            "Get-PredictiveInsights -ServerName (Get-Other -AnalysisType Nope)",
            "$p = @{ AnalysisType = 'Health'; ServerName = 'Nope' }",
            "Get-PredictiveInsights -ServerName x # -AnalysisType defaults to Full",
        )
        + "\n`-AnalysisType`: `Full`, `Health` or `Failure`, `-ServerName`: `Nope`",
        [],
    ),
    "c6-indented-fence": ("C6", "1. x\n   ```python\n   import os\n   ```", []),
    "c6-undefined": ("C6", fenced("python", "import os", "x: Any = 1"), [(3, "Any")]),
    "c6-module": (
        "C6",
        fenced(
            "python",
            "import pandas",
            "from Python.common.ai_config_loader import x",
            "from Python.predictive.model_trainer import y",
        ),
        [(3, "Python.common.ai_config_loader")],
    ),
    "c6-syntax": ("C6", fenced("python", "", "def ("), [(3, "C6")]),
    "c6-residue": (
        "C6",
        "This section was replaced by x\nremoved by the diff.\nremoved by this replacement.\nJSON is also removed.",
        [(1, "residue"), (2, "residue"), (3, "residue"), (4, "residue")],
    ),
    "c7-bullet": (
        "C7",
        "*   **`no_such_key`**: x\n- `no_such_key`: x\n- `required_features`: y\n* `[model_type]_model.pkl`: z",
        [(1, "no_such_key"), (2, "no_such_key")],
    ),
    "c7-json": (
        "C7",
        fenced("json", '"health_prediction": {', '  "no_such_key": true, // note', '  "required_features": ["a", ...]'),
        [(3, "no_such_key")],
    ),
    "c7-comment": ("C7", fenced("python", "# If 'no_such_key' is true, 'is_healthy' is set"), [(2, "no_such_key")]),
    "c8-missing": (
        "C8",
        FIXTURE + "- `patterns`\n### Shape\n- `MatchAll` or `Equals`\n- `AppliesToId`",
        [(2, "patterns"), (4, "MatchAll"), (5, "AppliesToId")],
    ),
    "c8-no-location": ("C8", "- `issuePatterns`", [(1, "Location")]),
    "c8-allowed": (
        "C8",
        "`Before`\n" + FIXTURE + "- `issuePatterns` `High` `MatchesRegex` `Find-IssuePatterns`\n## Next\n`After`",
        [],
    ),
}


@pytest.mark.parametrize("name", CONTROLS)
def test_controls(name: str) -> None:
    rule, text, expected = CONTROLS[name]
    found = CHECKERS[rule](parse_doc("docs/control.md", text))
    assert len(found) == len(expected), found
    for message, (line, word) in zip(found, expected):
        assert message.startswith(f"docs/control.md:{line}: {rule} ") and word in message


def test_every_rule_has_a_failing_control() -> None:
    assert {rule for rule, _, expected in CONTROLS.values() if expected} == set(CHECKERS)


def test_doc_commands_apply_to_that_doc_only() -> None:
    text = fenced("powershell", "Test-Function")
    assert check_c1(parse_doc("CONTRIBUTING.md", text)) == []
    assert len(check_c1(parse_doc("README.md", text))) == 1


# (rules, doc_commands entries, doc text, entries reported dead)
LIVENESS_CONTROLS: dict[str, tuple[tuple[str, ...], list[str], str, list[str]]] = {
    "dead": (
        ("C1",),
        ["Get-Used", "Get-Fake", "New-ArcDeployment"],
        fenced("powershell", "Get-Used", "New-ArcDeployment"),
        ["Get-Fake", "New-ArcDeployment"],
    ),
    "case": (("C1",), ["Get-Used"], fenced("powershell", "Get-USED"), []),
    "substring": (("C1",), ["Get-Use"], fenced("powershell", "Get-Used"), ["Get-Use"]),
    "superstring": (("C1",), ["Get-UsedAll"], fenced("powershell", "Get-Used"), ["Get-UsedAll"]),
    "duplicate": (("C1",), ["Get-Used", "GET-USED"], fenced("powershell", "Get-Used"), ["Get-Used", "GET-USED"]),
    "span": (("C1",), ["Get-Used"], "Run `Get-Used -X`.", []),
    "not-c1": (("C2",), ["Get-Fake"], fenced("powershell", "Get-Used"), []),
}


@pytest.mark.parametrize("name", LIVENESS_CONTROLS)
def test_dead_doc_commands_controls(name: str, tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    rules, names, text, expected = LIVENESS_CONTROLS[name]
    doc = tmp_path / "doc.md"
    doc.write_text(text, encoding="utf-8")
    entries = {entry: "control" for entry in names}
    monkeypatch.setitem(ALLOWLIST["doc_commands"], str(doc), dict(entries))
    assert dead_doc_commands({str(doc): rules}) == [f"{doc}: {entry}" for entry in expected]
    assert ALLOWLIST["doc_commands"][str(doc)] == entries


def test_doc_commands_entries_are_live() -> None:
    dead = dead_doc_commands(CHECKED_DOCS)
    assert dead == [], f"C1 does not need these entries (remove one at a time, then re-run): {dead}"


def test_doc_commands_docs_are_checked_by_c1_or_listed() -> None:
    assert set(ALLOWLIST["doc_commands"]) - set(c1_docs(CHECKED_DOCS)) == set(DOC_COMMANDS_WITHOUT_C1)


def test_python_placeholders_apply_to_that_doc_only() -> None:
    text = fenced("python", "function_under_test()")
    assert check_c6(parse_doc("CONTRIBUTING.md", text)) == []
    assert len(check_c6(parse_doc("README.md", text))) == 1


def test_unbalanced_fences_raise() -> None:
    with pytest.raises(ValueError, match=r"^docs/control\.md:2: fence opened inside"):
        parse_doc("docs/control.md", "```\n```powershell\nGet-Fake\n```")
    with pytest.raises(ValueError, match=r"^docs/control\.md:1: fence never closed"):
        parse_doc("docs/control.md", "```powershell\nGet-Fake")


def test_script_is_one_powershell_fence() -> None:
    assert check_c1(parse_doc("examples/x.ps1", "\nGet-Fake")) == [
        "examples/x.ps1:2: C1 Get-Fake is not a callable command"
    ]


def test_enrolled_doc_is_checked_by_its_rules_only(tmp_path: Path) -> None:
    doc = tmp_path / "bad.md"
    doc.write_text(fenced("powershell", "Get-Fake \\"), encoding="utf-8")
    for rules in (("C2",), ("C1", "C2")):
        found = problems_in({str(doc): rules})
        assert tuple(problem.split(": ")[1][:2] for problem in found) == rules


def test_enrolment_mistakes_raise() -> None:
    with pytest.raises(KeyError):
        problems_in({"README.md": ("C99",)})
    with pytest.raises(FileNotFoundError):
        problems_in({"docs/Nope.md": ("C1",)})


def test_checked_docs() -> None:
    assert problems_in(CHECKED_DOCS) == []


def test_runbook_is_enrolled_with_its_rules() -> None:
    assert CHECKED_DOCS[RUNBOOK] == ("C1", "C2", "C3", "C4", "C5", "C6")


@pytest.mark.parametrize(
    "path", ["docs/Installation.md", "src/Python/README.md"], ids=["installation", "python-readme"]
)
def test_install_docs_are_enrolled_with_their_rules(path: str) -> None:
    assert CHECKED_DOCS[path] == ("C1", "C2", "C3", "C4", "C5", "C6")


@pytest.mark.parametrize(
    "path", ["docs/Configuration.md", "docs/Model-Training.md"], ids=["configuration", "model-training"]
)
def test_ai_config_docs_are_enrolled_with_c7(path: str) -> None:
    assert "C7" in CHECKED_DOCS[path]


def test_ai_components_is_enrolled_with_c1_c5_and_c6() -> None:
    assert {"C1", "C5", "C6"} <= set(CHECKED_DOCS["docs/AI-Components.md"])


def test_runbook_dry_run_passes_whatif() -> None:
    # No rule checks that a switch binds; the preview block operators copy must keep -WhatIf on the call.
    assert "\nInitialize-ArcDeployment @params -WhatIf\n" in (REPO_ROOT / RUNBOOK).read_text(encoding="utf-8")


# --- shipped configuration -------------------------------------------------------------

# Files in src/config that no loaded code names. Remove an entry when that changes.
UNREAD_CONFIGS = {
    # Decision D-3 of the remediation plan keeps this security baseline byte for byte (see also the
    # security baseline row of AGENTS.md section 4).
    "security-baseline.json",
}


def loaded_code() -> dict[str, str]:
    """Module and engine sources, without the Validation scripts that LoadSet.Tests.ps1 lists as not loaded."""
    return {
        name: (REPO_ROOT / name).read_text(encoding="utf-8-sig")
        for name in sorted(tracked_paths())
        if re.fullmatch(r"src/(Powershell/(?!Validation/).*\.psm?1|Python/.*\.py)", name)
    }


def unnamed_configs(names: list[str], code: str) -> set[str]:
    """The file names that no quoted string ends with. An unquoted mention does not count."""
    return {name for name in names if not re.search(rf"[\\/'\"]{re.escape(name)}['\"]", code)}


def suggested_commands(data: Any) -> list[str]:
    """Each "actions" key and each command name in the keys and strings, at any depth."""
    return [found for text in json_names(data) for found in re.findall(rf"^[Aa]ctions$|{VERB_NOUN}", text)]


def test_loaded_code_is_the_module_and_the_engine() -> None:
    names = loaded_code()
    assert {
        "src/Powershell/AzureArcFramework.psm1",
        "src/Powershell/core/Invoke-TroubleshootingAnalysis.ps1",
        "src/Python/invoke_ai_engine.py",
    } <= set(names)
    assert [name for name in names if name.startswith("src/Powershell/Validation/")] == []


@pytest.mark.parametrize(
    "code, unnamed",
    [
        ("Join-Path $root 'x.json'", set()),
        ('".\\config\\x.json"', set()),
        ('"config/x.json"', set()),
        ("# x.json holds the defaults", {"x.json"}),
        ("'my-x.json'", {"x.json"}),
        ("'x.json.bak'", {"x.json"}),
        ("'x-json'", {"x.json"}),
    ],
    ids=["quoted", "backslash", "slash", "prose", "longer-name", "longer-suffix", "dot"],
)
def test_unnamed_configs_controls(code: str, unnamed: set[str]) -> None:
    assert unnamed_configs(["x.json"], code) == unnamed


def test_every_config_is_read_or_listed() -> None:
    names = [path.name for path in (REPO_ROOT / "src/config").glob("*.json")]
    assert unnamed_configs(names, "\n".join(loaded_code().values())) == set(UNREAD_CONFIGS)


@pytest.mark.parametrize(
    "data, expected",
    [
        ({"patterns": [{"remediation": {"actions": []}}]}, ["actions"]),
        ({"patterns": [{"Actions": []}]}, ["Actions"]),
        ({"patterns": [{"impact": "Run Get-Fake -Name x"}]}, ["Get-Fake"]),
        ({"patterns": {"Get-Fake": 1}}, ["Get-Fake"]),
        ({"transactions": "Non-compliant re-Index"}, []),
    ],
    ids=["actions-key", "actions-key-case", "name-in-text", "name-as-key", "clean"],
)
def test_suggested_commands_controls(data: Any, expected: list[str]) -> None:
    assert suggested_commands(data) == expected


def test_analysis_patterns_name_no_command() -> None:
    text = (REPO_ROOT / "src/config/analysis-patterns.json").read_text(encoding="utf-8")
    assert suggested_commands(json.loads(text)) == []
