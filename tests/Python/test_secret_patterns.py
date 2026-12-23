"""PR-130: the error JSON of both CLIs hides text that looks like a secret, and the log filter hides whole keys.

The secrets below are made up and are joined at run time, so that the repository's secret scan does not report them.
"""
import copy
import io
import json
import logging
import subprocess
import sys
import time
from pathlib import Path
from types import SimpleNamespace

import jsonschema
import pytest

REPO = Path(__file__).resolve().parents[2]
SRC_DIR = REPO / "src"
if str(SRC_DIR) not in sys.path:
    sys.path.insert(0, str(SRC_DIR))

import Python.invoke_ai_engine as engine_cli  # noqa: E402
import Python.run_predictor as predictor_cli  # noqa: E402
from Python.common.logging_config import get_logger  # noqa: E402
from Python.common.resilience import create_error_response  # noqa: E402
from Python.common.security import (  # noqa: E402
    REDACTED_VALUE, load_cli_contracts_schema_definition, redact_sensitive_data)

ENGINE = SRC_DIR / "Python" / "invoke_ai_engine.py"
PREDICTOR = SRC_DIR / "Python" / "run_predictor.py"
CONFIG = SRC_DIR / "config" / "ai_config.json"

VALUE = "not-a-real-key"  # short, so only its label gives it away
LABELLED = f"AccountKey={VALUE};Suffix=x"
# The shape of a 64-byte key: 86 base64 characters and two padding signs, with two long runs of letters and digits.
KEY_64 = "aB3dE5fG" * 4 + "+hJ7kL9mN/" + "pQ2rS4tU" * 5 + "+wX6" + "=="
KEY_32 = "aB3dE5fG" * 5 + "hJ7" + "="
SIGNS = "dE5fG7hJ-kL9mN_pQ2rS.tU4vW~xY6zA8bC"  # a client secret can hold these signs too


def client_secret(length):
    """The shape of a Microsoft Entra client secret with this many characters after the marker."""
    return "aB3" + "8" + "Q~" + ("dE5fG7hJ" * 6)[:length]


SECRETS = {
    "64-byte key": KEY_64,
    "32-byte key": KEY_32,
    "40 characters and a padding sign": "aB3dE5fG" * 5 + "=",
    "client secret 31": client_secret(31),
    "client secret 34": client_secret(34),
    "client secret 45": client_secret(45),
    "client secret with signs": "aB3" + "8" + "Q~" + SIGNS,
    "client secret with signs first": "_.~" + "8" + "Q~" + SIGNS,
    "client secret after letters": ("aB3dE5fG" * 4)[:29] + client_secret(34),
    "client secret after base64": "aB3dE5f/" * 4 + "hJ7/" + client_secret(34),
    "client secret before base64": client_secret(34) + "/hJ7kL9mN==",
}


def error_with(text):
    """One error response that holds the text in each field a caller fills."""
    return create_error_response(
        "ValidationError", text, details={"value": text, "nested": [{"list": [text]}]},
        server_name=text, analysis_type=text, include_timestamp=False)


def expected_error(text):
    return {"error": "ValidationError", "message": text, "details": {"value": text, "nested": [{"list": [text]}]},
            "input_servername": text, "input_analysistype": text}


@pytest.mark.parametrize("text, expected", [
    (f"open {LABELLED} failed", f"open {REDACTED_VALUE};Suffix=x failed"),
    ("open AccessKey=x;y failed", f"open {REDACTED_VALUE};y failed"),
    ("open SharedAccessSignature=sv=1&x=2; failed", f"open {REDACTED_VALUE}; failed"),
    ("header Bearer aB3.dE5 refused", f"header {REDACTED_VALUE} refused"),
    *[(f"key '{secret}' refused", f"key '{REDACTED_VALUE}' refused") for secret in SECRETS.values()],
    (f"{KEY_64} and {KEY_32}", f"{REDACTED_VALUE} and {REDACTED_VALUE}"),
], ids=["account key", "access key", "shared access signature", "bearer token", *SECRETS, "two keys"])
def test_error_response_hides_only_the_secret(text, expected):
    assert error_with(text) == expected_error(expected)


def test_error_details_hide_a_value_by_its_name():
    details = {"password": "x", "param_name": "--serverdatajson"}
    response = create_error_response("ValidationError", "m", details=details)
    assert response["details"] == {"password": REDACTED_VALUE, "param_name": "--serverdatajson"}
    assert details["password"] == "x"  # the caller's dictionary is not changed


@pytest.mark.parametrize("text", [
    "/opt/arc/" + "models/telemetry/" * 4 + "latest",
    "0123456789abcdef" * 4,
    "/data/date=2026-12-23",
    "01234567-89ab-cdef-0123-456789abcdef",
    ("aB3dE5fG" * 5)[:39] + "=",
    client_secret(30),
], ids=["long path", "file hash", "short path with equals sign", "dashed guid", "39 characters and an equals sign",
        "30 characters after the marker"])
def test_ordinary_error_text_is_unchanged(text):
    assert error_with(text) == expected_error(text)


def test_other_error_fields_are_unchanged():
    correlation_id = "0123456789abcdef" * 2
    details = {"count": 3, "ratio": 0.5, "flag": True, "none": None, "correlation_id": correlation_id}
    response = create_error_response("ValidationError", "m", details=details, correlation_id=correlation_id)
    assert response["details"] == details
    assert response["correlation_id"] == correlation_id
    assert response["error"] == "ValidationError"


@pytest.mark.parametrize("text", ["a" * 40000, "a/" * 20000], ids=["letters", "letters and slashes"])
def test_long_text_without_a_key_is_fast(text):
    """An error message can quote a payload of up to 10 MB, so the search must not be quadratic."""
    start = time.perf_counter()
    result = redact_sensitive_data(text, match_only=True)
    assert time.perf_counter() - start < 1
    assert result == text


@pytest.mark.parametrize("data, expected", [
    (LABELLED, REDACTED_VALUE),
    ([LABELLED], [REDACTED_VALUE]),
    ("header Bearer aB3.dE5 refused", REDACTED_VALUE),
    (client_secret(34), client_secret(34)),
    ({"a": KEY_64}, {"a": KEY_64}),
], ids=["string", "list", "bearer token", "client secret", "unlabelled key"])
def test_redact_sensitive_data_default_is_unchanged(data, expected):
    assert redact_sensitive_data(data) == expected


def exit_code_and_error(main, arguments, monkeypatch, capsys):
    monkeypatch.setattr(sys, "argv", ["cli", *arguments])
    with pytest.raises(SystemExit) as stop:
        main()
    captured = capsys.readouterr()
    assert captured.out == ""
    return stop.value.code, json.loads(captured.err)


@pytest.mark.parametrize("cli", ["engine", "predictor"])
def test_unexpected_exception_text_is_hidden(cli, monkeypatch, capsys, tmp_path):
    def fail(*args, **kwargs):
        raise RuntimeError(f"open {LABELLED} failed")

    (tmp_path / "file").write_text("x")
    if cli == "engine":
        monkeypatch.setattr(engine_cli, "validate_model_directory", lambda **kwargs: True)
        monkeypatch.setattr(engine_cli, "PredictiveAnalyticsEngine", lambda **kwargs: SimpleNamespace(
            analyze_deployment_risk=fail))
        code, error = exit_code_and_error(
            engine_cli.main, ["--servername", "srv1", "--configpath", str(CONFIG)], monkeypatch, capsys)
    else:
        monkeypatch.setattr(predictor_cli, "load_predictor", fail)
        code, error = exit_code_and_error(
            predictor_cli.main,
            ["--server-name", "srv1", "--model-dir", str(tmp_path), "--telemetrydatajson", "{}"], monkeypatch, capsys)
    assert code == 1
    assert error["message"] == f"open {REDACTED_VALUE};Suffix=x failed"
    assert error["details"]["exception_type"] == "RuntimeError"


def wrong_config(folder):
    config = copy.deepcopy(json.loads(CONFIG.read_text(encoding="utf-8")))
    config["aiComponents"]["model_config"] = LABELLED
    path = folder / "config.json"
    path.write_text(json.dumps(config), encoding="utf-8")
    return str(path)


PROGRAM_CASES = {
    "engine config value": (ENGINE, 2, "ConfigurationError", lambda folder, models: [
        "--servername", "srv1", "--configpath", wrong_config(folder)]),
    "engine payload": (ENGINE, 2, "ValidationError", lambda folder, models: [
        "--servername", "srv1", "--serverdatajson", json.dumps([LABELLED])]),
    "engine server name": (ENGINE, 2, "ValidationError", lambda folder, models: ["--servername", LABELLED]),
    "engine analysis type": (ENGINE, 2, "ValidationError", lambda folder, models: [
        "--servername", "srv1", "--analysistype", LABELLED]),
    "engine model directory": (ENGINE, 2, "ModelError", lambda folder, models: [
        "--servername", "srv1", "--modeldir", str(folder / LABELLED)]),
    "predictor model directory": (PREDICTOR, 1, "ModelError", lambda folder, models: [
        "--server-name", "srv1", "--model-dir", str(folder / LABELLED), "--telemetrydatajson", "{}"]),
    "predictor payload": (PREDICTOR, 2, "ValidationError", lambda folder, models: [
        "--server-name", "srv1", "--model-dir", str(models), "--telemetrydatajson", json.dumps([LABELLED])]),
}


@pytest.mark.parametrize("name", PROGRAM_CASES)
def test_program_error_output_hides_the_secret(name, tmp_path, trained_model_dir, predictor_error_envelope):
    program, code, category, arguments = PROGRAM_CASES[name]
    result = subprocess.run([sys.executable, str(program), *arguments(tmp_path, trained_model_dir)],
                            capture_output=True, text=True, timeout=120)
    assert result.returncode == code, result.stderr[-500:]
    assert result.stdout == ""
    error = predictor_error_envelope(result.returncode, result.stdout, result.stderr)
    assert error["error"] == category
    jsonschema.validate(error, load_cli_contracts_schema_definition("errorResponse"))
    assert REDACTED_VALUE in json.dumps(error)
    assert VALUE not in result.stderr


@pytest.mark.parametrize("secret", [*SECRETS.values(), "0123456789abcdef" * 2], ids=[*SECRETS, "32 hex digits"])
def test_log_message_hides_the_whole_key(secret):
    logger = get_logger("secret-patterns")
    handler = logging.StreamHandler(io.StringIO())
    handler.setFormatter(logging.Formatter("%(message)s"))
    logger.addHandler(handler)
    try:
        logger.warning("key '%s' refused", secret)
    finally:
        logger.removeHandler(handler)
    assert handler.stream.getvalue() == f"key '{REDACTED_VALUE}' refused\n"
