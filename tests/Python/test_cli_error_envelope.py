"""PR-58 (AR-91, AR-92, AR-93): the CLI error envelope.

- AR-91: each error envelope the AI engine writes carries the caller's --correlation-id at the top level.
- AR-92: --remediationoutcomejson is parsed and validated before the engine is built; a bad payload exits
  ExitCode.VALIDATION_ERROR. An ai_config.json that is not valid JSON exits ExitCode.CONFIG_ERROR.
- AR-93: the timestamps the CLIs create carry a UTC offset, and payload "date-time" fields are checked
  with a local FormatChecker built on datetime.fromisoformat (no new package).

emit_error resolves sys.stderr when it is called, so these rows read its envelope with capsys.
"""

from __future__ import annotations

import ast
import json
import logging
import re
import sys
from collections import Counter
from datetime import datetime, timedelta
from io import StringIO
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import MagicMock, patch

import jsonschema
import pandas as pd
import pytest

REPO_ROOT = Path(__file__).resolve().parents[2]
SRC_DIR = REPO_ROOT / "src"
if str(SRC_DIR) not in sys.path:
    sys.path.insert(0, str(SRC_DIR))

import Python.common.resilience as resilience  # noqa: E402
import Python.common.security as security  # noqa: E402
import Python.invoke_ai_engine as engine_cli  # noqa: E402
import Python.run_predictor as predictor_cli  # noqa: E402
from Python.analysis.pattern_analyzer import PatternAnalyzer  # noqa: E402
from Python.common.resilience import ErrorCategory, ExitCode, validate_config  # noqa: E402

CONFIG_PATH = SRC_DIR / "config" / "ai_config.json"
AI_SCHEMA_PATH = SRC_DIR / "config" / "schemas" / "ai_config.schema.json"
CLI_SCHEMA_PATH = SRC_DIR / "config" / "schemas" / "cli_contracts.schema.json"
DOC = REPO_ROOT / "docs" / "CLI-Reference.md"
CID = "cid-58"
TOO_DEEP = "[" * 60 + "]" * 60  # past DEFAULT_MAX_JSON_DEPTH (50): InputValidationError
# (Get-Date).ToString("o") shapes: Start-AIRemediationWorkflow.ps1:521,596 and Get-PredictiveInsights.ps1:229.
DOTNET_O_OFFSET = "2026-12-08T08:40:12.1234567+02:00"
DOTNET_O_UTC = "2026-12-08T06:40:12.1234567Z"
DOTNET_O_UNSPECIFIED = "2026-12-08T10:15:30.1234567"
VALID_REMEDIATION = {"error_type": "ServiceFailure", "action": "restart_service", "success": True,
                     "timestamp": DOTNET_O_OFFSET}


def write(tmp_path: Path, name: str, data: bytes) -> Path:
    path = tmp_path / name
    path.write_bytes(data)
    return path


@pytest.fixture
def models(tmp_path):
    folder = tmp_path / "models"
    folder.mkdir()
    for name in resilience.REQUIRED_MODEL_ARTIFACTS:  # so the model-dir checks pass
        (folder / name).write_text("dummy")
    return folder


def new_engine():
    engine = MagicMock()
    engine.analyze_deployment_risk.return_value = {"overall_risk": {"score": 0.1, "level": "Low"}}
    engine.record_remediation_outcome.return_value = {"status": "queued"}
    return engine


def run_engine(monkeypatch, *, modeldir, config=CONFIG_PATH, servername="SRV01", extra=(), engine=None):
    """Run invoke_ai_engine.main() with PredictiveAnalyticsEngine patched; return (code, class mock, engine)."""
    engine = engine or new_engine()
    argv = ["invoke_ai_engine.py", "--servername", servername, "--configpath", str(config),
            "--modeldir", str(modeldir), *extra]
    monkeypatch.setattr(sys, "argv", argv)
    with patch("Python.invoke_ai_engine.PredictiveAnalyticsEngine", return_value=engine) as engine_class:
        with pytest.raises(SystemExit) as exc:
            engine_cli.main()
    return exc.value.code, engine_class, engine


def case(code, error, field, value, built=False, **run):
    """One engine error site: exit code, category, the details field naming the site, how to reach it."""
    return SimpleNamespace(code=code, error=error, field=field, value=value, built=built, run=run)


def engine_paths(monkeypatch, tmp_path, models):
    unparseable = write(tmp_path, "unparseable.json", b"{not json")
    failing = write(tmp_path, "failing.json", json.dumps({"aiComponents": {"x": 1}}).encode())
    empty_dir = tmp_path / "empty"
    empty_dir.mkdir()
    a_file = write(tmp_path, "a_file.txt", b"x")
    missing_dir = tmp_path / "nope"
    crashing = new_engine()
    crashing.analyze_deployment_risk.side_effect = RuntimeError("engine crash")

    def no_cli_schema():
        monkeypatch.setattr(security, "_CLI_CONTRACTS_SCHEMA_PATH", str(tmp_path / "missing.schema.json"))

    def real(path):
        return str(Path(path).resolve())

    V, C, cat = ExitCode.VALIDATION_ERROR, ExitCode.CONFIG_ERROR, ErrorCategory
    return {
        "servername": (None, case(V, cat.VALIDATION, "param_name", "--servername",
                                  modeldir=models, servername="SRV01;whoami")),
        "analysistype": (None, case(V, cat.VALIDATION, "param_name", "--analysistype",
                                    modeldir=models, extra=["--analysistype", "Bogus"])),
        "config-missing": (None, case(C, cat.FILE_NOT_FOUND, "config_path", real(tmp_path / "missing.json"),
                                      modeldir=models, config=tmp_path / "missing.json")),
        "config-unparseable": (None, case(C, cat.CONFIGURATION, "config_path", real(unparseable),
                                          modeldir=models, config=unparseable)),
        "config-schema": (None, case(C, cat.CONFIGURATION, "config_path", real(failing),
                                     modeldir=models, config=failing)),
        "server-too-deep": (None, case(V, cat.VALIDATION, "param_name", "--serverdatajson",
                                       modeldir=models, extra=["--serverdatajson", TOO_DEEP])),
        # Text that is not JSON fails parse_json_safely's own parse: InputValidationError, ValidationError.
        "server-badjson": (None, case(V, cat.VALIDATION, "param_name", "--serverdatajson",
                                      modeldir=models, extra=["--serverdatajson", "{bad"])),
        "server-schema": (None, case(V, cat.VALIDATION, "param_name", "--serverdatajson",
                                     modeldir=models, extra=["--serverdatajson", "[1, 2, 3]"])),
        "cli-schema-missing": (no_cli_schema, case(C, cat.CONFIGURATION, "definition", "serverDataInput",
                                                   modeldir=models,
                                                   extra=["--serverdatajson", '{"server_name_id": "SRV01"}'])),
        "modeldir-missing": (None, case(C, cat.MODEL_ERROR, "model_dir", real(missing_dir), modeldir=missing_dir)),
        "modeldir-file": (None, case(C, cat.MODEL_ERROR, "model_dir", real(a_file), modeldir=a_file)),
        "modeldir-empty": (None, case(C, cat.MODEL_ERROR, "model_dir", real(empty_dir), modeldir=empty_dir)),
        "rem-too-deep": (None, case(V, cat.VALIDATION, "param_name", "--remediationoutcomejson",
                                    modeldir=models, extra=["--remediationoutcomejson", TOO_DEEP])),
        "rem-badjson": (None, case(V, cat.VALIDATION, "param_name", "--remediationoutcomejson",
                                   modeldir=models, extra=["--remediationoutcomejson", "{bad"])),
        "rem-schema": (None, case(V, cat.VALIDATION, "param_name", "--remediationoutcomejson",
                                  modeldir=models, extra=["--remediationoutcomejson", '{"result": "ok"}'])),
        "catch-all": (None, case(ExitCode.GENERAL_ERROR, cat.INTERNAL, "exception_type", "RuntimeError",
                                 built=True, modeldir=models, engine=crashing)),
    }


PATH_IDS = ["servername", "analysistype", "config-missing", "config-unparseable", "config-schema",
            "server-too-deep", "server-badjson", "server-schema", "cli-schema-missing", "modeldir-missing",
            "modeldir-file", "modeldir-empty", "rem-too-deep", "rem-badjson", "rem-schema", "catch-all"]


def run_path(monkeypatch, tmp_path, models, path, correlation_id):
    setup, site = engine_paths(monkeypatch, tmp_path, models)[path]
    if setup:
        setup()
    run = dict(site.run)
    if correlation_id is not None:
        run["extra"] = [*run.get("extra", []), "--correlation-id", correlation_id]
    code, engine_class, engine = run_engine(monkeypatch, **run)
    return site, code, engine_class, engine


def assert_site(site, code, engine_class, engine, envelope):
    """The run stopped at the expected site, and the engine mock shows how far it got."""
    assert code == site.code
    assert envelope["error"] == site.error
    assert envelope["details"][site.field] == site.value
    if site.built:
        engine.analyze_deployment_risk.assert_called_once()
        assert envelope["message"] == "engine crash"
    else:
        engine_class.assert_not_called()


class TestCorrelationIdInErrors:
    """AR-91: the caller's --correlation-id reaches the error envelope written at each site in PATH_IDS."""

    @pytest.mark.parametrize("path", PATH_IDS)
    def test_error_includes_correlation_id(self, monkeypatch, tmp_path, models, capsys, path):
        site, code, engine_class, engine = run_path(monkeypatch, tmp_path, models, path, CID)
        captured = capsys.readouterr()
        envelope = json.loads(captured.err)
        assert_site(site, code, engine_class, engine, envelope)
        assert envelope["correlation_id"] == CID
        assert captured.out == ""

    def test_catch_all_keeps_details_copy(self, monkeypatch, tmp_path, models, capsys):
        run_path(monkeypatch, tmp_path, models, "catch-all", CID)
        assert json.loads(capsys.readouterr().err)["details"]["correlation_id"] == CID

    @pytest.mark.parametrize("path, correlation_id", [
        ("servername", None), ("modeldir-empty", None), ("catch-all", None), ("servername", ""),
    ], ids=["servername", "modeldir-empty", "catch-all", "empty-cid"])
    def test_error_omits_correlation_id_when_not_given(self, monkeypatch, tmp_path, models, capsys,
                                                       path, correlation_id):
        site, code, engine_class, engine = run_path(monkeypatch, tmp_path, models, path, correlation_id)
        envelope = json.loads(capsys.readouterr().err)
        assert_site(site, code, engine_class, engine, envelope)
        assert "correlation_id" not in envelope
        assert "correlation_id" not in envelope["details"]

    @pytest.mark.parametrize("value, present", [(CID, True), (None, False), ("", False)],
                             ids=["given", "none", "empty"])
    def test_create_error_response_correlation_id(self, value, present):
        response = resilience.create_error_response("ValidationError", "m", correlation_id=value)
        assert ("correlation_id" in response) is present
        if present:
            assert response["correlation_id"] == CID

    @pytest.mark.parametrize("site", ["schema-unloadable", "schema-validation", "schema-invalid",
                                      "missing-key", "empty-value"])
    def test_validate_config_sites_pass_correlation_id(self, tmp_path, capsys, site):
        bad_schema = write(tmp_path, "bad.schema.json", json.dumps({"type": 5}).encode())
        calls = {  # (validate_config arguments, the message fragment naming the site)
            "schema-unloadable": (dict(config={"aiComponents": {"x": 1}},
                                       schema_path=str(tmp_path / "missing.json")), "could not be loaded"),
            "schema-validation": (dict(config={"aiComponents": {"x": 1}}, schema_path=str(AI_SCHEMA_PATH)),
                                  "failed schema validation"),
            "schema-invalid": (dict(config={"aiComponents": {"x": 1}}, schema_path=str(bad_schema)),
                               "Schema file is invalid"),
            "missing-key": (dict(config={}, schema_path=None), "missing 'aiComponents' key"),
            "empty-value": (dict(config={"aiComponents": {}}, schema_path=None), "'aiComponents' is empty"),
        }
        arguments, fragment = calls[site]
        with pytest.raises(SystemExit) as exc:
            validate_config(**arguments, correlation_id=CID)
        envelope = json.loads(capsys.readouterr().err)
        assert exc.value.code == ExitCode.CONFIG_ERROR
        assert envelope["error"] == ErrorCategory.CONFIGURATION
        assert fragment in envelope["message"]
        assert envelope["correlation_id"] == CID

    def test_error_response_schema_declares_correlation_id(self):
        schema = json.loads(CLI_SCHEMA_PATH.read_text(encoding="utf-8"))
        assert schema["$defs"]["errorResponse"]["properties"]["correlation_id"]["type"] == "string"


class TestErrorSitesPassCorrelationId:
    """Static scan: each error site of the engine CLI, and of the resilience helpers it calls, passes correlation_id on.

    Population: calls named emit_error, create_error_response, validate_config or validate_model_directory in
    invoke_ai_engine.py, and emit_error calls inside resilience.validate_config and validate_model_directory.
    """

    WANTED = {"emit_error", "create_error_response", "validate_config", "validate_model_directory"}
    HELPERS = {"validate_config", "validate_model_directory"}

    @staticmethod
    def calls(path, scopes=None):
        tree = ast.parse(path.read_text(encoding="utf-8"))
        roots = [tree] if scopes is None else [
            node for node in ast.walk(tree) if isinstance(node, ast.FunctionDef) and node.name in scopes]
        for root in roots:
            for node in ast.walk(root):
                if isinstance(node, ast.Call):
                    func = node.func
                    yield (func.attr if isinstance(func, ast.Attribute) else getattr(func, "id", None)), node

    @staticmethod
    def value_of(node):
        values = [keyword.value for keyword in node.keywords if keyword.arg == "correlation_id"]
        return ast.unparse(values[0]) if values else None

    def test_error_sites_pass_correlation_id(self):
        engine = SRC_DIR / "Python" / "invoke_ai_engine.py"
        helpers = SRC_DIR / "Python" / "common" / "resilience.py"
        engine_sites = [(f"invoke_ai_engine.py:{node.lineno}", name, node)
                        for name, node in self.calls(engine) if name in self.WANTED]
        helper_sites = [(f"resilience.py:{node.lineno}", name, node)
                        for name, node in self.calls(helpers, self.HELPERS) if name == "emit_error"]
        counts = Counter(name for _, name, _ in engine_sites + helper_sites)
        # Floor = the sites at PR-59's head: 11 engine + 9 helper emit_error calls, one of each other call.
        assert counts["emit_error"] >= 20
        assert counts["create_error_response"] >= 1
        assert counts["validate_config"] >= 1
        assert counts["validate_model_directory"] >= 1
        expected = {"invoke_ai_engine.py": {"args.correlation_id", "correlation_id_for_error"},
                    "resilience.py": {"correlation_id"}}
        offenders = [f"{where} {self.value_of(node)}" for where, _, node in engine_sites + helper_sites
                     if self.value_of(node) not in expected[where.split(":")[0]]]
        assert offenders == []


class TestRemediationPayloadBeforeAnalysis:
    """AR-92: a bad --remediationoutcomejson stops with exit 2 before the engine is built or run."""

    @pytest.mark.parametrize("shape, payload, error", [
        ("too-deep", TOO_DEEP, ErrorCategory.VALIDATION),
        ("badjson", "{bad", ErrorCategory.VALIDATION),
        ("whitespace", "  ", ErrorCategory.VALIDATION),
        ("schema", json.dumps({"result": "ok"}), ErrorCategory.VALIDATION),
        ("bad-timestamp", json.dumps({**VALID_REMEDIATION, "timestamp": "not-a-date"}), ErrorCategory.VALIDATION),
    ], ids=["too-deep", "badjson", "whitespace", "schema", "bad-timestamp"])
    def test_bad_remediation_payload_rc2_before_analysis(self, monkeypatch, models, capsys, shape, payload, error):
        code, engine_class, engine = run_engine(monkeypatch, modeldir=models,
                                                extra=["--remediationoutcomejson", payload])
        captured = capsys.readouterr()
        envelope = json.loads(captured.err)
        assert code == ExitCode.VALIDATION_ERROR
        assert envelope["error"] == error
        assert envelope["details"]["param_name"] == "--remediationoutcomejson"
        if shape == "bad-timestamp":
            assert "date-time" in envelope["message"]
        engine_class.assert_not_called()
        engine.analyze_deployment_risk.assert_not_called()
        engine.record_remediation_outcome.assert_not_called()
        assert captured.out == ""

    def test_valid_remediation_payload_recorded(self, monkeypatch, models, capsys):
        code, engine_class, engine = run_engine(monkeypatch, modeldir=models,
                                                extra=["--remediationoutcomejson", json.dumps(VALID_REMEDIATION)])
        assert code == ExitCode.SUCCESS
        engine_class.assert_called_once()
        engine.analyze_deployment_risk.assert_called_once()
        engine.record_remediation_outcome.assert_called_once()
        assert engine.record_remediation_outcome.call_args.kwargs["remediation_payload"] == VALID_REMEDIATION
        assert json.loads(capsys.readouterr().out)["remediation_outcome"] == {"status": "queued"}

    def test_empty_remediation_payload_is_absent(self, monkeypatch, models, capsys):
        code, engine_class, engine = run_engine(monkeypatch, modeldir=models, extra=["--remediationoutcomejson", ""])
        assert code == ExitCode.SUCCESS
        engine_class.assert_called_once()
        engine.analyze_deployment_risk.assert_called_once()
        engine.record_remediation_outcome.assert_not_called()
        assert "remediation_outcome" not in json.loads(capsys.readouterr().out)


class TestUnparseableConfig:
    """AR-92: an ai_config.json that is not valid JSON exits ExitCode.CONFIG_ERROR before the engine is built."""

    @pytest.mark.parametrize("shape, data, exception", [
        ("invalid", b"{not json", "JSONDecodeError"),
        ("empty", b"", "JSONDecodeError"),
        ("blank", b"  \n", "JSONDecodeError"),
        ("undecodable", b"\x81{}", "UnicodeDecodeError"),  # 0x81: undefined in cp1252, invalid UTF-8
        ("bom", b"\xef\xbb\xbf" + CONFIG_PATH.read_bytes(), "JSONDecodeError"),  # PS 5.1 Set-Content -Encoding UTF8
    ], ids=["invalid", "empty", "blank", "undecodable", "bom"])
    def test_unparseable_config_exits_config_error(self, monkeypatch, tmp_path, models, capsys,
                                                   shape, data, exception):
        config = write(tmp_path, "ai_config.json", data)
        code, engine_class, _ = run_engine(monkeypatch, modeldir=models, config=config)
        envelope = json.loads(capsys.readouterr().err)
        assert code == ExitCode.CONFIG_ERROR
        assert envelope["error"] == ErrorCategory.CONFIGURATION
        assert exception in envelope["message"]
        assert envelope["details"]["config_path"] == str(config.resolve())
        engine_class.assert_not_called()

    def test_valid_config_still_loads(self, monkeypatch, models):
        code, engine_class, engine = run_engine(monkeypatch, modeldir=models)
        assert code == ExitCode.SUCCESS
        engine_class.assert_called_once()
        engine.analyze_deployment_risk.assert_called_once()


class TestTimestampsHaveOffset:
    """AR-93: the timestamps the CLIs create are UTC-aware (top-level fields; nested model output is out of scope)."""

    @pytest.mark.parametrize("site", ["error-envelope", "default-server-data", "predictor-output"])
    def test_timestamps_have_offset(self, site):
        timestamp = {
            "error-envelope": lambda: resilience.create_error_response("ValidationError", "m")["timestamp"],
            "default-server-data": lambda: engine_cli.build_default_server_data("SRV01")["timestamp"],
            "predictor-output": lambda: predictor_cli.build_output_results(
                SimpleNamespace(server_name="SRV01", analysis_type="Full"))["timestamp"],
        }[site]()
        assert datetime.fromisoformat(timestamp).utcoffset() == timedelta(0)

    @staticmethod
    def analyze(timestamp, caplog):
        config = json.loads(CONFIG_PATH.read_text(encoding="utf-8"))["aiComponents"].get("pattern_analyzer_config", {})
        data = {"server_name_id": "SRV01", "timestamp": timestamp}
        caplog.clear()
        with caplog.at_level(logging.ERROR):
            result = PatternAnalyzer(config=config).analyze_patterns(pd.DataFrame([data]))
        return result, [record.getMessage() for record in caplog.records if record.levelno >= logging.ERROR]

    def test_default_server_data_runs_through_real_pattern_analyzer(self, caplog):
        aware = engine_cli.build_default_server_data("SRV01")["timestamp"]
        naive = datetime.fromisoformat(aware).replace(tzinfo=None).isoformat()
        aware_result, aware_errors = self.analyze(aware, caplog)
        naive_result, naive_errors = self.analyze(naive, caplog)
        _, control_errors = self.analyze("not-a-date", caplog)
        assert control_errors != []  # positive control: the analyzer's swallowed errors reach caplog
        assert aware_errors == [] and naive_errors == []
        assert aware_result == naive_result


class TestDateTimeFormatChecker:
    """AR-93: payload "date-time" fields are checked with datetime.fromisoformat; nothing else becomes a refusal."""

    @staticmethod
    def check(timestamp, definition="serverDataInput"):
        schema = security.load_cli_contracts_schema_definition(definition)
        payload = ({"server_name_id": "SRV01", "timestamp": timestamp} if definition == "serverDataInput"
                   else {**VALID_REMEDIATION, "timestamp": timestamp})
        return security.validate_json_against_schema(payload, schema, param_name="--payload")

    @pytest.mark.parametrize("shape, value", [
        ("garbage", "not-a-date"), ("empty", ""), ("month-13", "2026-13-01T00:00:00"),
        ("trailing-space", "2026-12-08T06:40:12 "), ("culture-string", "12/8/2026 10:15:30 AM"),
        ("non-ascii-digit", "2026-12-08T06:40:12.123456" + chr(0x0663)),  # ARABIC-INDIC DIGIT THREE
    ], ids=["garbage", "empty", "month-13", "trailing-space", "culture-string", "non-ascii-digit"])
    def test_date_time_rejected(self, shape, value):
        is_valid, message = self.check(value)
        assert is_valid is False
        assert "date-time" in message

    @pytest.mark.parametrize("shape, value", [
        ("dotnet-o-offset", DOTNET_O_OFFSET), ("dotnet-o-utc-Z", DOTNET_O_UTC),
        ("dotnet-o-unspecified", DOTNET_O_UNSPECIFIED), ("naive", "2026-12-08T06:40:12.123456"),
        ("aware", "2026-12-08T06:40:12.123456+00:00"), ("date-only", "2026-12-08"),
        ("space-separator", "2026-12-08 06:40:12"), ("engine-default", None),
    ], ids=["dotnet-o-offset", "dotnet-o-utc-Z", "dotnet-o-unspecified", "naive", "aware", "date-only",
            "space-separator", "engine-default"])
    def test_date_time_accepted(self, shape, value):
        if value is None:
            value = engine_cli.build_default_server_data("SRV01")["timestamp"]
        assert self.check(value) == (True, None)

    def test_remediation_date_time_accepted(self):
        assert self.check(DOTNET_O_OFFSET, definition="remediationOutcomeInput") == (True, None)

    @pytest.mark.parametrize("value, expected", [
        (DOTNET_O_UTC, "2026-12-08T06:40:12.123456+00:00"),
        ("2026-12-08T06:40:12.1234567z", "2026-12-08T06:40:12.123456+00:00"),
        (DOTNET_O_OFFSET, "2026-12-08T08:40:12.123456+02:00"),
        ("2026-12-08T06:40:12.123Z", "2026-12-08T06:40:12.123+00:00"),
        ("2026-12-08T06:40:12", "2026-12-08T06:40:12"),
    ], ids=["utc-Z-7-digits", "utc-z-7-digits", "offset-7-digits", "Z-3-digits", "unchanged"])
    def test_normalise_date_time(self, value, expected):
        # Direct rows, so the result does not depend on the interpreter's fromisoformat (Python < 3.11
        # accepts neither 'Z' nor more than 6 fractional digits).
        assert security.normalize_iso_datetime(value) == expected

    def test_date_time_non_string_reports_type(self):
        schema = security.load_cli_contracts_schema_definition("serverDataInput")
        validator = jsonschema.Draft7Validator(schema, format_checker=security.FORMAT_CHECKER)
        errors = list(validator.iter_errors({"server_name_id": "SRV01", "timestamp": 123}))
        assert [error.validator for error in errors] == ["type"]
        is_valid, message = security.validate_json_against_schema(
            {"server_name_id": "SRV01", "timestamp": 123}, schema, param_name="--serverdatajson")
        assert is_valid is False
        assert "is not of type 'string'" in message

    def test_only_date_time_format_is_checked(self):
        assert set(security.FORMAT_CHECKER.checkers) == {"date-time"}
        # Not registered on the class: jsonschema's own registry (which another package may extend) is untouched.
        registered = [func for func, _ in jsonschema.FormatChecker.checkers.values()]
        assert security.is_iso_datetime not in registered
        assert security.validate_json_against_schema(
            "not-an-email", {"type": "string", "format": "email"}) == (True, None)

    def test_invalid_server_timestamp_exits_2(self, monkeypatch, models, capsys):
        payload = json.dumps({"server_name_id": "SRV01", "timestamp": "not-a-date"})
        code, engine_class, _ = run_engine(monkeypatch, modeldir=models, extra=["--serverdatajson", payload])
        envelope = json.loads(capsys.readouterr().err)
        assert code == ExitCode.VALIDATION_ERROR
        assert envelope["error"] == ErrorCategory.VALIDATION
        assert envelope["details"]["param_name"] == "--serverdatajson"
        assert "date-time" in envelope["message"]
        engine_class.assert_not_called()


class TestEmitErrorStream:
    """emit_error writes to the sys.stderr current at the call, or to the file it is given."""

    def test_emit_error_writes_to_current_stderr(self, capsys):
        with pytest.raises(SystemExit) as exc:
            resilience.emit_error(ErrorCategory.VALIDATION, "to stderr", exit_code=ExitCode.VALIDATION_ERROR)
        assert exc.value.code == ExitCode.VALIDATION_ERROR
        assert json.loads(capsys.readouterr().err)["message"] == "to stderr"

    def test_emit_error_honours_explicit_file(self, capsys):
        buffer = StringIO()
        with pytest.raises(SystemExit):
            resilience.emit_error(ErrorCategory.VALIDATION, "to buffer", exit_code=ExitCode.VALIDATION_ERROR,
                                  file=buffer)
        assert json.loads(buffer.getvalue())["message"] == "to buffer"
        assert capsys.readouterr().err == ""


class TestDocumentedExitCodes:
    """docs/CLI-Reference.md names the exit-2 causes this card adds to invoke_ai_engine.py."""

    def test_exit_code_2_row_names_payload_and_config_causes(self):
        section = DOC.read_text(encoding="utf-8").split("\n## invoke_ai_engine.py\n")[1].split("\n## ")[0]
        rows = dict(re.findall(r"(?m)^\| (\d) \| (.+) \|$", section))
        assert "--remediationoutcomejson (over the size, nesting or key-count limit" in rows["2"]
        assert "fromisoformat" in rows["2"]
        assert "configuration file that is not valid JSON or cannot be decoded" in rows["2"]
