"""AR-62 / N-1: a validation schema that cannot be loaded stops the CLI instead of skipping validation.

`validate_config` and `load_cli_contracts_schema_definition` used to skip validation when their
schema file was missing or unreadable, so the engine ran on unvalidated input. These rows pin the
fail-closed behaviour: ExitCode.CONFIG_ERROR from the CLIs, SchemaUnavailableError from the loader.

emit_error binds `file=sys.stderr` when resilience.py is imported, so capsys and capfd do not see
its output in a normal pytest run. Rows replace emit_error at the caller's binding with a recorder
that runs the real emit_error (and its sys.exit) into a buffer.
"""

from __future__ import annotations

import ast
import json
import re
import sys
from io import StringIO
from pathlib import Path
from unittest.mock import MagicMock, patch

import pytest

REPO_ROOT = Path(__file__).resolve().parents[2]
SRC_DIR = REPO_ROOT / "src"
if str(SRC_DIR) not in sys.path:
    sys.path.insert(0, str(SRC_DIR))

import Python.common.resilience as resilience  # noqa: E402
import Python.common.security as security  # noqa: E402
import Python.invoke_ai_engine as engine_cli  # noqa: E402
import Python.run_predictor as predictor_cli  # noqa: E402
from Python.common.resilience import ErrorCategory, ExitCode, validate_config  # noqa: E402

REAL_EMIT_ERROR = resilience.emit_error
CONFIG_PATH = SRC_DIR / "config" / "ai_config.json"
AI_SCHEMA_PATH = SRC_DIR / "config" / "schemas" / "ai_config.schema.json"
DOC = REPO_ROOT / "docs" / "CLI-Reference.md"
DEFINITIONS = ("serverDataInput", "telemetryDataInput", "remediationOutcomeInput")
UNPARSEABLE = {"empty": b"", "blank": b"  \n", "invalid": b"{not json", "undecodable": b"\xff\xfe{}"}


class EmitRecorder:
    """Runs the real emit_error with its output sent to a buffer, and counts the calls."""

    def __init__(self):
        self.calls = 0
        self.buffer = StringIO()

    def __call__(self, *args, **kwargs):
        self.calls += 1
        kwargs["file"] = self.buffer
        return REAL_EMIT_ERROR(*args, **kwargs)

    def envelope(self):
        return json.loads(self.buffer.getvalue())


def write(tmp_path: Path, name: str, data: bytes) -> Path:
    path = tmp_path / name
    path.write_bytes(data)
    return path


def assert_config_error(recorder: EmitRecorder, exc: pytest.ExceptionInfo) -> None:
    assert exc.value.code == ExitCode.CONFIG_ERROR
    assert recorder.calls == 1
    envelope = recorder.envelope()
    assert envelope["error"] == ErrorCategory.CONFIGURATION
    assert "schema" in envelope["message"].lower()


def assert_schema_unavailable(exc: pytest.ExceptionInfo) -> None:
    # By name, so that base src (no such class) fails this row with DID NOT RAISE, not an ImportError.
    assert type(exc.value).__name__ == "SchemaUnavailableError"


class TestValidateConfigFailClosed:
    """validate_config: schema_path=None skips the schema; a schema path that cannot be loaded stops."""

    CONFIG = {"aiComponents": {"x": 1}}  # passes the required-key stage, fails the real ai_config schema

    def run(self, monkeypatch, schema_path):
        recorder = EmitRecorder()
        monkeypatch.setattr(resilience, "emit_error", recorder)
        with pytest.raises(SystemExit) as exc:
            validate_config(self.CONFIG, schema_path=schema_path)
        return recorder, exc

    @pytest.mark.parametrize("shape", ["missing", "empty-str"])
    def test_validate_config_rejects_missing_schema(self, monkeypatch, tmp_path, shape):
        path = str(tmp_path / "missing.schema.json") if shape == "missing" else ""
        assert_config_error(*self.run(monkeypatch, path))

    def test_validate_config_rejects_schema_directory(self, monkeypatch, tmp_path):
        assert_config_error(*self.run(monkeypatch, str(tmp_path)))

    @pytest.mark.parametrize("shape", sorted(UNPARSEABLE))
    def test_validate_config_rejects_unparseable_schema(self, monkeypatch, tmp_path, shape):
        assert_config_error(*self.run(monkeypatch, str(write(tmp_path, "s.json", UNPARSEABLE[shape]))))

    def test_validate_config_none_schema_path_skips_schema(self):
        assert validate_config(self.CONFIG, schema_path=None) == {"x": 1}

    def test_validate_config_real_schema_accepts_real_config(self):
        config = json.loads(CONFIG_PATH.read_text(encoding="utf-8"))
        assert validate_config(config, schema_path=str(AI_SCHEMA_PATH)) == config["aiComponents"]

    def test_validate_config_real_schema_still_rejects_invalid_config(self, monkeypatch):
        recorder, exc = self.run(monkeypatch, str(AI_SCHEMA_PATH))
        assert exc.value.code == ExitCode.CONFIG_ERROR
        assert "failed schema validation" in recorder.envelope()["message"]


class TestCliContractsLoaderFailClosed:
    """load_cli_contracts_schema_definition raises instead of returning None."""

    def load(self, monkeypatch, path, name="serverDataInput"):
        monkeypatch.setattr(security, "_CLI_CONTRACTS_SCHEMA_PATH", str(path))
        with pytest.raises(Exception) as exc:
            security.load_cli_contracts_schema_definition(name)
        assert_schema_unavailable(exc)

    def test_cli_contract_loader_raises_when_schema_missing(self, monkeypatch, tmp_path):
        self.load(monkeypatch, tmp_path / "missing.schema.json")

    def test_cli_contract_loader_raises_when_schema_is_directory(self, monkeypatch, tmp_path):
        self.load(monkeypatch, tmp_path)

    @pytest.mark.parametrize("shape", sorted(UNPARSEABLE))
    def test_cli_contract_loader_raises_when_schema_unparseable(self, monkeypatch, tmp_path, shape):
        self.load(monkeypatch, write(tmp_path, "s.json", UNPARSEABLE[shape]))

    @pytest.mark.parametrize("shape, document", [
        ("no-defs", {}),
        ("defs-without-definition", {"$defs": {"other": {"type": "object"}}}),
        ("top-level-null", None),
        ("top-level-list", []),
        ("defs-list", {"$defs": [{"type": "object"}]}),
    ])
    def test_cli_contract_loader_raises_when_definition_absent(self, monkeypatch, tmp_path, shape, document):
        self.load(monkeypatch, write(tmp_path, "s.json", json.dumps(document).encode()))

    @pytest.mark.parametrize("shape, definition", [
        ("empty", {}),
        ("id-only", {"$id": "#serverDataInput"}),
    ])
    def test_cli_contract_loader_raises_when_definition_empty(self, monkeypatch, tmp_path, shape, definition):
        document = {"$defs": {"serverDataInput": definition}}
        self.load(monkeypatch, write(tmp_path, "s.json", json.dumps(document).encode()))

    @pytest.mark.parametrize("name", DEFINITIONS)
    def test_cli_contract_loader_returns_definition_without_legacy_id(self, name):
        definition = security.load_cli_contracts_schema_definition(name)
        assert isinstance(definition, dict)
        assert "$id" not in definition
        assert definition.get("type") == "object"


class TestCallersFailClosed:
    """The schema-missing rows stop with ExitCode.CONFIG_ERROR before the payload reaches the engine or predictor."""

    @pytest.fixture
    def models(self, tmp_path):
        folder = tmp_path / "models"
        folder.mkdir()
        (folder / "model.pkl").write_text("dummy")  # so the model-dir checks (also exit 2) pass
        return folder

    @pytest.fixture
    def no_cli_schema(self, monkeypatch, tmp_path):
        monkeypatch.setattr(security, "_CLI_CONTRACTS_SCHEMA_PATH", str(tmp_path / "missing.schema.json"))

    def run_engine(self, monkeypatch, models, extra, config=CONFIG_PATH):
        engine = MagicMock()
        engine.analyze_deployment_risk.return_value = {"overall_risk": {"score": 0.1, "level": "Low"}}
        engine.record_remediation_outcome.return_value = {"status": "processed"}
        argv = ["invoke_ai_engine.py", "--servername", "SRV01", "--configpath", str(config),
                "--modeldir", str(models), *extra]
        recorder = EmitRecorder()
        monkeypatch.setattr(sys, "argv", argv)
        monkeypatch.setattr(engine_cli, "emit_error", recorder)
        with patch("Python.invoke_ai_engine.PredictiveAnalyticsEngine", return_value=engine) as engine_class:
            with pytest.raises(SystemExit) as exc:
                engine_cli.main()
        return engine_class, engine, recorder, exc

    def test_engine_server_payload_exits_config_error_when_schema_missing(
            self, monkeypatch, capsys, models, no_cli_schema):
        engine_class, engine, recorder, exc = self.run_engine(monkeypatch, models, ["--serverdatajson", "[1, 2, 3]"])
        assert_config_error(recorder, exc)
        engine_class.assert_not_called()
        assert capsys.readouterr().out == ""

    def test_engine_remediation_payload_exits_config_error_when_schema_missing(
            self, monkeypatch, capsys, models, no_cli_schema):
        payload = json.dumps({"result": "ok"})  # fails remediationOutcomeInput
        engine_class, engine, recorder, exc = self.run_engine(
            monkeypatch, models, ["--remediationoutcomejson", payload])
        assert_config_error(recorder, exc)
        engine.analyze_deployment_risk.assert_called_once()  # analysis runs before the payload is read
        engine.record_remediation_outcome.assert_not_called()
        assert capsys.readouterr().out == ""  # no partial results

    def test_engine_without_serverdatajson_does_not_load_cli_schema(self, monkeypatch, models, no_cli_schema):
        loader = MagicMock(wraps=security.load_cli_contracts_schema_definition)
        monkeypatch.setattr(engine_cli, "load_cli_contracts_schema_definition", loader)
        engine_class, engine, recorder, exc = self.run_engine(monkeypatch, models, [])
        assert exc.value.code == ExitCode.SUCCESS
        assert loader.call_count == 0
        assert recorder.calls == 0
        engine.analyze_deployment_risk.assert_called_once()
        with pytest.raises(Exception) as control:  # the patched path is live: a direct load fails
            security.load_cli_contracts_schema_definition("serverDataInput")
        assert_schema_unavailable(control)

    def test_engine_rejects_config_failing_ai_config_schema(self, monkeypatch, capsys, models, tmp_path):
        config = write(tmp_path, "ai_config.json", json.dumps({"aiComponents": {"x": 1}}).encode())
        recorder = EmitRecorder()
        monkeypatch.setattr(resilience, "emit_error", recorder)
        engine_class, engine, _, exc = self.run_engine(monkeypatch, models, [], config=config)
        assert exc.value.code == ExitCode.CONFIG_ERROR
        assert recorder.calls == 1
        assert "failed schema validation" in recorder.envelope()["message"]
        engine_class.assert_not_called()
        assert capsys.readouterr().out == ""

    def test_predictor_exits_config_error_when_schema_missing(self, monkeypatch, capsys, models, no_cli_schema):
        predictor = MagicMock()
        predictor.models = {"health_prediction": True, "anomaly_detection": True, "failure_prediction": True}
        argv = ["run_predictor.py", "--server-name", "SRV01", "--model-dir", str(models),
                "--telemetrydatajson", "[1, 2, 3]"]
        recorder = EmitRecorder()
        monkeypatch.setattr(sys, "argv", argv)
        monkeypatch.setattr(predictor_cli, "emit_error", recorder, raising=False)
        with patch("Python.run_predictor.ArcPredictor", return_value=predictor) as predictor_class:
            with pytest.raises(SystemExit) as exc:
                predictor_cli.main()
        assert_config_error(recorder, exc)
        predictor_class.assert_called_once()  # the predictor is built before the payload is read
        predictor.predict_health.assert_not_called()
        predictor.detect_anomalies.assert_not_called()
        predictor.predict_failures.assert_not_called()
        assert capsys.readouterr().out == ""


class TestDocumentedExitCode:
    """docs/CLI-Reference.md names a schema that cannot be loaded among each CLI's exit-2 causes."""

    @pytest.mark.parametrize("script", ["invoke_ai_engine.py", "run_predictor.py"])
    def test_exit_code_2_row_names_the_schema(self, script):
        section = DOC.read_text(encoding="utf-8").split(f"\n## {script}\n")[1].split("\n## ")[0]
        rows = dict(re.findall(r"(?m)^\| (\d) \| (.+) \|$", section))
        assert "cli_contracts.schema.json" in rows["2"]
        if script == "invoke_ai_engine.py":
            assert "ai_config.schema.json" in rows["2"]


class TestExitSitesUseConstants:
    """The exit arguments this scan finds in src/Python name an ExitCode member (card: 'no literals')."""

    EXIT_CALLS = {"exit", "_exit", "quit"}
    PASS_THROUGH = {("Python/common/resilience.py", "exit_code")}  # emit_error's own sys.exit(exit_code)

    def exit_arguments(self):
        for path in sorted((SRC_DIR / "Python").rglob("*.py")):
            rel = path.relative_to(SRC_DIR).as_posix()
            for node in ast.walk(ast.parse(path.read_text(encoding="utf-8"), filename=rel)):
                if isinstance(node, ast.Raise) and isinstance(node.exc, ast.Call):
                    if getattr(node.exc.func, "id", None) == "SystemExit":
                        yield "raise", rel, node.lineno, (node.exc.args or [None])[0]
                if not isinstance(node, ast.Call):
                    continue
                func = node.func
                name = func.attr if isinstance(func, ast.Attribute) else getattr(func, "id", None)
                if name in self.EXIT_CALLS:
                    yield "exit", rel, node.lineno, (node.args or [None])[0]
                elif name == "emit_error":
                    keyword = [k.value for k in node.keywords if k.arg == "exit_code"]
                    yield "emit", rel, node.lineno, (node.args[2:3] + keyword or [None])[0]

    def test_exit_sites_use_exitcode_constants(self):
        sites = list(self.exit_arguments())
        kinds = [kind for kind, *_ in sites]
        assert kinds.count("exit") >= 3 and kinds.count("emit") >= 16  # base e9ca17c had 3 and 16
        offenders = []
        for kind, rel, line, arg in sites:
            if arg is None and kind == "emit":
                continue  # emit_error's default is ExitCode.GENERAL_ERROR
            if isinstance(arg, ast.Attribute) and getattr(arg.value, "id", None) == "ExitCode":
                continue
            if isinstance(arg, ast.Name) and (rel, arg.id) in self.PASS_THROUGH:
                continue
            offenders.append(f"{rel}:{line}")
        assert offenders == []
