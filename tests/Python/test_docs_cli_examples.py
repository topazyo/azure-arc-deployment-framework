"""Check docs/CLI-Reference.md against the two Python CLIs.

Only the documented error cases are run, so no model is needed or loaded.
"""

from __future__ import annotations

import json
import os
import re
import shlex
import subprocess
import sys
from functools import lru_cache
from pathlib import Path

import pytest

import Python.invoke_ai_engine as engine
import Python.run_predictor as predictor
from Python.common.security import load_cli_contracts_schema_definition, validate_json_against_schema

REPO_ROOT = Path(__file__).resolve().parents[2]
DOC = REPO_ROOT / "docs" / "CLI-Reference.md"
PARSERS = {"invoke_ai_engine.py": engine.build_parser, "run_predictor.py": predictor.build_parser}


def section(script: str) -> str:
    return DOC.read_text(encoding="utf-8").split(f"\n## {script}\n")[1].split("\n## ")[0]


def exit_codes(script: str) -> list[tuple[int, str]]:
    return [(int(code), text) for code, text in re.findall(r"(?m)^\| (\d) \| (.+) \|$", section(script))]


@lru_cache(maxsize=None)
def run(script: str, *args: str) -> subprocess.CompletedProcess[str]:
    command = [sys.executable, str(REPO_ROOT / "src" / "Python" / script), *args]
    return subprocess.run(command, cwd=DOC.parent, capture_output=True, text=True, timeout=120)


def documented_error(script: str) -> tuple[str, dict, subprocess.CompletedProcess[str]]:
    """The stream and JSON the doc shows for its error command, and that command's real run."""
    stream, command, sample = re.search(
        r"#### Error Response \((\w+)\)\n\n```bash\n([^`]+)```\n\n```json\n([^`]+)```", section(script)
    ).groups()
    _, name, *args = shlex.split(command.replace("\\\n", " "), comments=True)
    return stream, json.loads(sample), run(name, *args)


@pytest.mark.parametrize("script", PARSERS)
def test_argument_error_code(script: str) -> None:
    done = run(script)
    assert "usage:" in done.stderr
    assert {code for code, text in exit_codes(script) if "argument" in text.lower()} == {done.returncode}


@pytest.mark.parametrize("script", PARSERS)
def test_error_example(script: str) -> None:
    stream, sample, done = documented_error(script)
    folder = json.dumps(os.path.realpath(DOC.parent) + os.sep)[1:-1]
    actual = json.loads(getattr(done, stream).replace(folder, "/path/to/"))
    del actual["timestamp"], sample["timestamp"]  # both must have one, but it differs per run
    assert actual == sample


@pytest.mark.parametrize("script", PARSERS)
def test_error_exit_code_is_documented(script: str) -> None:
    done = documented_error(script)[2]
    assert done.returncode in dict(exit_codes(script))


def test_config_error_code_is_documented_as_a_configuration_error() -> None:
    """AR-88: the engine's documented error example is a missing config file; its code's row names configuration errors."""
    done = documented_error("invoke_ai_engine.py")[2]
    assert "configuration" in dict(exit_codes("invoke_ai_engine.py"))[done.returncode].lower()


@pytest.mark.parametrize("flag, definition", [
    ("--serverdatajson", "serverDataInput"),
    ("--telemetrydatajson", "telemetryDataInput"),
])
def test_example_payloads(flag: str, definition: str) -> None:
    payloads = re.findall(rf"{flag} '(.+?)'", DOC.read_text(encoding="utf-8"))
    schema = load_cli_contracts_schema_definition(definition)
    assert payloads
    for payload in payloads:
        assert validate_json_against_schema(json.loads(payload), schema) == (True, None)


def test_required_fields_are_documented() -> None:
    for name in load_cli_contracts_schema_definition("serverDataInput")["required"]:
        assert f"`{name}` is required" in section("invoke_ai_engine.py")


@pytest.mark.parametrize("script", PARSERS)
def test_none_defaults_are_documented(script: str) -> None:
    options = PARSERS[script]()._option_string_actions  # get_default() returns None for unknown options
    rows = re.findall(r"(?m)^\| `(--[\w-]+)` \| [^|]+ \| ([^|]+) \| ", section(script))
    assert rows
    for option, default in rows:
        assert (default == "None") == (options[option].default is None), option


def remediation_subsection() -> str:
    """The text under '#### --remediationoutcomejson', up to the next heading."""
    return section("invoke_ai_engine.py").split("\n#### --remediationoutcomejson\n")[1].split("\n#")[0]


def test_remediation_example_payload_matches_schema() -> None:
    """AR-17 (PR-52): the documented payload is one the engine accepts, and the required fields are named."""
    text = remediation_subsection()
    example = json.loads(re.search(r"```json\n([^`]+)```", text).group(1))
    schema = load_cli_contracts_schema_definition("remediationOutcomeInput")
    assert validate_json_against_schema(example, schema) == (True, None)
    for name in schema["required"]:
        assert f"`{name}`" in text, name


@pytest.mark.parametrize("change, valid", [
    ({"success": None}, False),          # None marks a removed key
    ({"success": "true"}, False),
    ({"context": "not an object"}, False),
    ({"extra_field": 1}, True),
])
def test_remediation_schema_rows_behind_the_documented_rules(change: dict, valid: bool) -> None:
    payload = {"error_type": "ServiceRestartLoop", "action": "REM_RestartService_Generic", "success": True}
    payload.update(change)
    payload = {key: value for key, value in payload.items() if value is not None}
    schema = load_cli_contracts_schema_definition("remediationOutcomeInput")
    assert validate_json_against_schema(payload, schema)[0] is valid
