"""Unit tests for CLI entrypoint scripts.

Tests invoke_ai_engine.main() and run_predictor.main() directly by
monkeypatching sys.argv and mocking heavy dependencies.  These tests
exist to drive code-coverage of the two CLI entry-point modules which
cannot be exercised through subprocess-based contract tests.
"""

import json
import os
import sys
import numpy as np
import pytest
from datetime import datetime
from unittest.mock import patch, MagicMock

# Ensure src/ is in sys.path (conftest.py does this too, but be explicit)
SRC_DIR = os.path.abspath(os.path.join(os.path.dirname(__file__), "../../src"))
if SRC_DIR not in sys.path:
    sys.path.insert(0, SRC_DIR)

# Real file paths used across tests
CONFIG_PATH = os.path.join(SRC_DIR, "config", "ai_config.json")

# Import modules under test — this also drives module-level coverage
import Python.invoke_ai_engine as invoke_module  # noqa: E402
import Python.run_predictor as predictor_module  # noqa: E402
import Python.common.resilience as resilience  # noqa: E402
from Python.predictive.ArcRemediationLearner import ArcRemediationLearner  # noqa: E402


# ---------------------------------------------------------------------------
# Shared mock factories
# ---------------------------------------------------------------------------

def _main_exit_code(module):
    """Run module.main() and return its exit code as the process would get it.

    That is SystemExit's code when main() raises it, else main()'s return value (a `sys.exit(main())`
    entry point), with None read as 0 in both cases.
    """
    try:
        returned = module.main()
    except SystemExit as exc:
        return 0 if exc.code is None else exc.code
    return 0 if returned is None else returned


def _write_model_artifacts(folder):
    """Write the files validate_model_directory requires, so the model-dir checks pass."""
    for name in resilience.REQUIRED_MODEL_ARTIFACTS:
        (folder / name).write_text("dummy")


def _mock_engine(risk_score: float = 0.25):
    """Minimal PredictiveAnalyticsEngine mock."""
    m = MagicMock()
    m.analyze_deployment_risk.return_value = {
        "overall_risk": {"score": risk_score, "level": "Low"},
        "recommendations": [],
    }
    m.record_remediation_outcome.return_value = {
        "status": "processed",
        "trainer_response": None,
        "pending_retrain_requests": [],
    }
    m.export_retrain_requests.return_value = {
        "status": "exported",
        "path": "/tmp/retrain.json",
        "count": 0,
    }
    return m


def _mock_predictor():
    """Minimal ArcPredictor mock with all predict methods."""
    m = MagicMock()
    m.models = {
        "health_prediction": True,
        "anomaly_detection": True,
        "failure_prediction": True,
    }
    m.predict_health.return_value = {
        "prediction": {
            "healthy_probability": 0.9,
            "unhealthy_probability": 0.1,
        },
        "feature_impacts": {},
        "timestamp": datetime.now().isoformat(),
    }
    m.detect_anomalies.return_value = {
        "is_anomaly": False,
        "anomaly_score": 0.05,
        "timestamp": datetime.now().isoformat(),
    }
    m.predict_failures.return_value = {
        "prediction": {
            "failure_probability": 0.03,
            "normal_probability": 0.97,
        },
        "feature_impacts": {},
        "risk_level": "Low",
        "timestamp": datetime.now().isoformat(),
    }
    return m


# ---------------------------------------------------------------------------
# invoke_ai_engine.main() tests
# ---------------------------------------------------------------------------

class TestInvokeAIEngineMain:
    """Tests for invoke_ai_engine.main() covering success and error paths."""

    def _base_argv(self, tmp_path):
        return [
            "invoke_ai_engine.py",
            "--servername", "TEST-SERVER-01",
            "--analysistype", "Full",
            "--configpath", CONFIG_PATH,
            "--modeldir", str(tmp_path),
        ]

    # ----- argument / validation errors -----

    def test_missing_servername_exits_nonzero(self, monkeypatch):
        """argparse exits non-zero when --servername is omitted."""
        monkeypatch.setattr(sys, "argv", ["invoke_ai_engine.py"])
        with pytest.raises(SystemExit) as exc:
            invoke_module.main()
        assert exc.value.code != 0

    def test_invalid_server_name_too_long_exits_2(self, monkeypatch, tmp_path):
        """Server name > 255 chars triggers VALIDATION_ERROR (exit 2)."""
        monkeypatch.setattr(sys, "argv", [
            "invoke_ai_engine.py",
            "--servername", "A" * 256,
            "--configpath", CONFIG_PATH,
            "--modeldir", str(tmp_path),
        ])
        with pytest.raises(SystemExit) as exc:
            invoke_module.main()
        assert exc.value.code == 2

    def test_invalid_server_name_path_traversal_exits_2(self, monkeypatch, tmp_path):
        """Server name with '..' triggers VALIDATION_ERROR (exit 2)."""
        monkeypatch.setattr(sys, "argv", [
            "invoke_ai_engine.py",
            "--servername", "../../../etc/passwd",
            "--configpath", CONFIG_PATH,
            "--modeldir", str(tmp_path),
        ])
        with pytest.raises(SystemExit) as exc:
            invoke_module.main()
        assert exc.value.code == 2

    def test_invalid_server_name_special_chars_exits_2(self, monkeypatch, tmp_path):
        """Server name with shell-injection chars triggers exit 2."""
        monkeypatch.setattr(sys, "argv", [
            "invoke_ai_engine.py",
            "--servername", "server; rm -rf /",
            "--configpath", CONFIG_PATH,
            "--modeldir", str(tmp_path),
        ])
        with pytest.raises(SystemExit) as exc:
            invoke_module.main()
        assert exc.value.code == 2

    def test_invalid_analysis_type_exits_2(self, monkeypatch, tmp_path):
        """Unknown analysis type triggers VALIDATION_ERROR (exit 2)."""
        monkeypatch.setattr(sys, "argv", [
            "invoke_ai_engine.py",
            "--servername", "TEST-SERVER-01",
            "--analysistype", "UNKNOWN_TYPE",
            "--configpath", CONFIG_PATH,
            "--modeldir", str(tmp_path),
        ])
        with pytest.raises(SystemExit) as exc:
            invoke_module.main()
        assert exc.value.code == 2

    def test_nonexistent_config_file_exits_2(self, monkeypatch, tmp_path):
        """Missing config file path triggers CONFIG_ERROR (exit 2)."""
        monkeypatch.setattr(sys, "argv", [
            "invoke_ai_engine.py",
            "--servername", "TEST-SERVER-01",
            "--configpath", "/nonexistent/path/ai_config.json",
            "--modeldir", str(tmp_path),
        ])
        with pytest.raises(SystemExit) as exc:
            invoke_module.main()
        assert exc.value.code == 2

    def test_empty_model_dir_exits_2(self, monkeypatch, tmp_path):
        """Empty model directory triggers CONFIG_ERROR (exit 2)."""
        monkeypatch.setattr(sys, "argv", self._base_argv(tmp_path))
        # tmp_path is empty — validate_model_directory should exit(2)
        with pytest.raises(SystemExit) as exc:
            invoke_module.main()
        assert exc.value.code == 2

    def test_nonexistent_model_dir_exits_2(self, monkeypatch, tmp_path):
        """Non-existent model directory triggers CONFIG_ERROR (exit 2)."""
        monkeypatch.setattr(sys, "argv", [
            "invoke_ai_engine.py",
            "--servername", "TEST-SERVER-01",
            "--configpath", CONFIG_PATH,
            "--modeldir", str(tmp_path / "does_not_exist"),
        ])
        with pytest.raises(SystemExit) as exc:
            invoke_module.main()
        assert exc.value.code == 2

    # ----- success path -----

    def test_success_exits_0(self, monkeypatch, tmp_path):
        """Valid args with mocked engine exits 0."""
        _write_model_artifacts(tmp_path)
        mock_eng = _mock_engine()
        monkeypatch.setattr(sys, "argv", self._base_argv(tmp_path))
        with patch("Python.invoke_ai_engine.PredictiveAnalyticsEngine",
                   return_value=mock_eng):
            with pytest.raises(SystemExit) as exc:
                invoke_module.main()
        assert exc.value.code == 0

    def test_success_stdout_is_valid_json(self, monkeypatch, tmp_path, capsys):
        """Success path prints well-formed JSON to stdout."""
        _write_model_artifacts(tmp_path)
        mock_eng = _mock_engine(0.3)
        monkeypatch.setattr(sys, "argv", self._base_argv(tmp_path))
        with patch("Python.invoke_ai_engine.PredictiveAnalyticsEngine",
                   return_value=mock_eng):
            with pytest.raises(SystemExit):
                invoke_module.main()
        output = json.loads(capsys.readouterr().out)
        assert "input_servername" in output
        assert output["input_servername"] == "TEST-SERVER-01"

    def test_output_includes_input_analysistype(self, monkeypatch, tmp_path, capsys):
        """Output JSON includes input_analysistype field."""
        _write_model_artifacts(tmp_path)
        monkeypatch.setattr(sys, "argv", self._base_argv(tmp_path))
        with patch("Python.invoke_ai_engine.PredictiveAnalyticsEngine",
                   return_value=_mock_engine()):
            with pytest.raises(SystemExit):
                invoke_module.main()
        output = json.loads(capsys.readouterr().out)
        assert output.get("input_analysistype") == "Full"

    def test_correlation_id_echoed_in_output(self, monkeypatch, tmp_path, capsys):
        """--correlation-id value is echoed in the output JSON."""
        _write_model_artifacts(tmp_path)
        monkeypatch.setattr(sys, "argv",
                            self._base_argv(tmp_path) + ["--correlation-id", "CORR-XYZ-99"])
        with patch("Python.invoke_ai_engine.PredictiveAnalyticsEngine",
                   return_value=_mock_engine()):
            with pytest.raises(SystemExit):
                invoke_module.main()
        output = json.loads(capsys.readouterr().out)
        assert output.get("correlation_id") == "CORR-XYZ-99"

    def test_no_correlation_id_absent_from_output(self, monkeypatch, tmp_path, capsys):
        """When --correlation-id is not supplied it should not appear in output."""
        _write_model_artifacts(tmp_path)
        monkeypatch.setattr(sys, "argv", self._base_argv(tmp_path))
        with patch("Python.invoke_ai_engine.PredictiveAnalyticsEngine",
                   return_value=_mock_engine()):
            with pytest.raises(SystemExit):
                invoke_module.main()
        output = json.loads(capsys.readouterr().out)
        assert "correlation_id" not in output

    # ----- analysis-type variants -----

    def test_health_analysis_type_succeeds(self, monkeypatch, tmp_path):
        """--analysistype=Health succeeds and exits 0."""
        _write_model_artifacts(tmp_path)
        monkeypatch.setattr(sys, "argv", [
            "invoke_ai_engine.py", "--servername", "TEST-SERVER-01",
            "--analysistype", "Health",
            "--configpath", CONFIG_PATH, "--modeldir", str(tmp_path),
        ])
        with patch("Python.invoke_ai_engine.PredictiveAnalyticsEngine",
                   return_value=_mock_engine()):
            with pytest.raises(SystemExit) as exc:
                invoke_module.main()
        assert exc.value.code == 0

    def test_failure_analysis_type_succeeds(self, monkeypatch, tmp_path):
        """--analysistype=Failure succeeds and exits 0."""
        _write_model_artifacts(tmp_path)
        monkeypatch.setattr(sys, "argv", [
            "invoke_ai_engine.py", "--servername", "TEST-SERVER-01",
            "--analysistype", "Failure",
            "--configpath", CONFIG_PATH, "--modeldir", str(tmp_path),
        ])
        with patch("Python.invoke_ai_engine.PredictiveAnalyticsEngine",
                   return_value=_mock_engine()):
            with pytest.raises(SystemExit) as exc:
                invoke_module.main()
        assert exc.value.code == 0

    def test_anomaly_analysis_type_succeeds(self, monkeypatch, tmp_path):
        """--analysistype=Anomaly succeeds and exits 0."""
        _write_model_artifacts(tmp_path)
        monkeypatch.setattr(sys, "argv", [
            "invoke_ai_engine.py", "--servername", "TEST-SERVER-01",
            "--analysistype", "Anomaly",
            "--configpath", CONFIG_PATH, "--modeldir", str(tmp_path),
        ])
        with patch("Python.invoke_ai_engine.PredictiveAnalyticsEngine",
                   return_value=_mock_engine()):
            with pytest.raises(SystemExit) as exc:
                invoke_module.main()
        assert exc.value.code == 0

    # ----- serverdatajson -----

    def test_invalid_serverdatajson_exits_2(self, monkeypatch, tmp_path):
        """Malformed --serverdatajson triggers VALIDATION_ERROR (exit 2)."""
        _write_model_artifacts(tmp_path)
        monkeypatch.setattr(sys, "argv",
                            self._base_argv(tmp_path) + ["--serverdatajson", "{bad json!"])
        with patch("Python.invoke_ai_engine.PredictiveAnalyticsEngine"):
            with pytest.raises(SystemExit) as exc:
                invoke_module.main()
        assert exc.value.code == 2

    def test_valid_serverdatajson_passed_to_engine(self, monkeypatch, tmp_path):
        """Valid --serverdatajson is parsed and engine receives it."""
        _write_model_artifacts(tmp_path)
        mock_eng = _mock_engine()
        server_data = json.dumps({
            "server_name_id": "TEST-SERVER-01",
            "timestamp": datetime.now().isoformat(),
            "cpu_usage": 0.65,
            "memory_usage": 0.50,
        })
        monkeypatch.setattr(sys, "argv",
                            self._base_argv(tmp_path) + ["--serverdatajson", server_data])
        with patch("Python.invoke_ai_engine.PredictiveAnalyticsEngine",
                   return_value=mock_eng):
            with pytest.raises(SystemExit) as exc:
                invoke_module.main()
        assert exc.value.code == 0
        mock_eng.analyze_deployment_risk.assert_called_once()

    def test_synthesized_server_data_when_no_serverdatajson(self, monkeypatch, tmp_path):
        """When --serverdatajson is omitted a minimal snapshot is synthesized."""
        _write_model_artifacts(tmp_path)
        mock_eng = _mock_engine()
        monkeypatch.setattr(sys, "argv", self._base_argv(tmp_path))
        with patch("Python.invoke_ai_engine.PredictiveAnalyticsEngine",
                   return_value=mock_eng):
            with pytest.raises(SystemExit) as exc:
                invoke_module.main()
        assert exc.value.code == 0
        call_args = mock_eng.analyze_deployment_risk.call_args[0][0]
        assert "server_name_id" in call_args
        assert call_args["server_name_id"] == "TEST-SERVER-01"

    # ----- error paths -----

    def test_engine_exception_exits_1(self, monkeypatch, tmp_path, capsys):
        """Unhandled engine exception exits GENERAL_ERROR (1) and writes JSON to stderr."""
        _write_model_artifacts(tmp_path)
        mock_eng = _mock_engine()
        mock_eng.analyze_deployment_risk.side_effect = RuntimeError("engine crash")
        monkeypatch.setattr(sys, "argv", self._base_argv(tmp_path))
        with patch("Python.invoke_ai_engine.PredictiveAnalyticsEngine",
                   return_value=mock_eng):
            with pytest.raises(SystemExit) as exc:
                invoke_module.main()
        assert exc.value.code == 1
        err = json.loads(capsys.readouterr().err)
        assert "error" in err

    def test_engine_exception_stderr_contains_exception_type(self, monkeypatch, tmp_path, capsys):
        """Stderr error JSON includes the exception_type context."""
        _write_model_artifacts(tmp_path)
        mock_eng = _mock_engine()
        mock_eng.analyze_deployment_risk.side_effect = ValueError("bad value")
        monkeypatch.setattr(sys, "argv", self._base_argv(tmp_path))
        with patch("Python.invoke_ai_engine.PredictiveAnalyticsEngine",
                   return_value=mock_eng):
            with pytest.raises(SystemExit) as exc:
                invoke_module.main()
        assert exc.value.code == 1
        err = json.loads(capsys.readouterr().err)
        assert err.get("details", {}).get("exception_type") == "ValueError"

    # ----- remediation outcome -----

    def test_remediation_outcome_recorded_in_output(self, monkeypatch, tmp_path, capsys):
        """--remediationoutcomejson triggers record_remediation_outcome."""
        _write_model_artifacts(tmp_path)
        mock_eng = _mock_engine()
        remediation = json.dumps({
            "action": "restart_service",
            "success": True,
            "error_type": "ServiceFailure",
        })
        monkeypatch.setattr(sys, "argv",
                            self._base_argv(tmp_path) + ["--remediationoutcomejson", remediation])
        with patch("Python.invoke_ai_engine.PredictiveAnalyticsEngine",
                   return_value=mock_eng):
            with pytest.raises(SystemExit) as exc:
                invoke_module.main()
        assert exc.value.code == 0
        output = json.loads(capsys.readouterr().out)
        assert "remediation_outcome" in output

    def test_invalid_remediationoutcomejson_exits_2(self, monkeypatch, tmp_path, capsys):
        """Malformed --remediationoutcomejson triggers VALIDATION_ERROR (exit 2)."""
        _write_model_artifacts(tmp_path)
        monkeypatch.setattr(sys, "argv",
                            self._base_argv(tmp_path) + ["--remediationoutcomejson", "{bad!"])
        with patch("Python.invoke_ai_engine.PredictiveAnalyticsEngine",
                   return_value=_mock_engine()):
            with pytest.raises(SystemExit) as exc:
                invoke_module.main()
        assert exc.value.code == 2

    # ----- export retrain path -----

    def test_exportretrainpath_triggers_export(self, monkeypatch, tmp_path, capsys):
        """--exportretrainpath calls export_retrain_requests and adds result to output."""
        _write_model_artifacts(tmp_path)
        export_path = str(tmp_path / "retrain_export.json")
        remediation = json.dumps({
            "action": "scale_out",
            "success": True,
            "error_type": "CpuSpike",
        })
        monkeypatch.setattr(sys, "argv",
                            self._base_argv(tmp_path) + [
                                "--remediationoutcomejson", remediation,
                                "--exportretrainpath", export_path,
                            ])
        with patch("Python.invoke_ai_engine.PredictiveAnalyticsEngine",
                   return_value=_mock_engine()):
            with pytest.raises(SystemExit) as exc:
                invoke_module.main()
        assert exc.value.code == 0
        output = json.loads(capsys.readouterr().out)
        assert "retrain_export" in output

    # ----- schema validation failure paths -----

    def test_serverdatajson_schema_fails_exits_2(self, monkeypatch, tmp_path):
        """A JSON array for --serverdatajson fails the object-type schema → exit 2."""
        _write_model_artifacts(tmp_path)
        monkeypatch.setattr(sys, "argv",
                            self._base_argv(tmp_path) + ["--serverdatajson", "[1,2,3]"])
        with patch("Python.invoke_ai_engine.PredictiveAnalyticsEngine"):
            with pytest.raises(SystemExit) as exc:
                invoke_module.main()
        assert exc.value.code == 2

    def test_remediationoutcomejson_schema_fails_exits_2(self, monkeypatch, tmp_path):
        """Remediation JSON missing required fields fails schema validation → exit 2."""
        _write_model_artifacts(tmp_path)
        bad_rem = json.dumps({"result": "ok"})  # missing error_type, action, success
        monkeypatch.setattr(sys, "argv",
                            self._base_argv(tmp_path) + [
                                "--remediationoutcomejson", bad_rem,
                            ])
        with patch("Python.invoke_ai_engine.PredictiveAnalyticsEngine",
                   return_value=_mock_engine()):
            with pytest.raises(SystemExit) as exc:
                invoke_module.main()
        assert exc.value.code == 2

    def test_engine_exception_with_correlation_id_exits_1(self, monkeypatch, tmp_path, capsys):
        """Engine exception with --correlation-id echoes cid in stderr error details."""
        _write_model_artifacts(tmp_path)
        mock_eng = _mock_engine()
        mock_eng.analyze_deployment_risk.side_effect = RuntimeError("unexpected")
        monkeypatch.setattr(sys, "argv",
                            self._base_argv(tmp_path) + ["--correlation-id", "cid-abc-123"])
        with patch("Python.invoke_ai_engine.PredictiveAnalyticsEngine",
                   return_value=mock_eng):
            with pytest.raises(SystemExit) as exc:
                invoke_module.main()
        assert exc.value.code == 1
        stderr = capsys.readouterr().err
        data = json.loads(stderr)
        assert data.get("details", {}).get("correlation_id") == "cid-abc-123"


# ---------------------------------------------------------------------------
# run_predictor.main() tests
# ---------------------------------------------------------------------------

class TestRunPredictorMain:
    """Tests for run_predictor.main() covering success and error paths."""

    def _base_argv(self, tmp_path):
        return [
            "run_predictor.py",
            "--server-name", "TEST-SERVER-01",
            "--analysis-type", "Full",
            "--model-dir", str(tmp_path),
            "--telemetrydatajson", json.dumps({
                "cpu_usage": 0.5, "memory_usage": 0.4,
                "disk_usage": 0.3, "network_latency": 20.0,
                "error_count": 0, "warning_count": 1,
            }),
        ]

    # ----- argparse errors -----

    def test_missing_server_name_exits_nonzero(self, monkeypatch):
        """argparse exits non-zero when --server-name is omitted."""
        monkeypatch.setattr(sys, "argv", [
            "run_predictor.py",
            "--telemetrydatajson", '{"cpu_usage": 0.5}',
        ])
        with pytest.raises(SystemExit) as exc:
            predictor_module.main()
        assert exc.value.code != 0

    def test_missing_telemetrydatajson_exits_nonzero(self, monkeypatch, tmp_path):
        """argparse exits non-zero when --telemetrydatajson is omitted."""
        monkeypatch.setattr(sys, "argv", [
            "run_predictor.py",
            "--server-name", "TEST-SERVER-01",
            "--model-dir", str(tmp_path),
        ])
        with pytest.raises(SystemExit) as exc:
            predictor_module.main()
        assert exc.value.code != 0

    @staticmethod
    def _error_output(capsys, predictor_error_envelope, expected_code):
        """Run main() as set up by the caller; assert the exit code and an empty stdout; return the error object.

        run_predictor's error emitter writes the error to stderr and exits 2 for a ValidationError or
        JSONParseError, 1 for any other category (AR-86).
        """
        code = _main_exit_code(predictor_module)
        captured = capsys.readouterr()
        assert code == expected_code, captured.err[-500:]
        assert captured.out == ""
        return predictor_error_envelope(code, captured.out, captured.err)

    # ----- validation errors (stderr, exit 2) -----

    def test_invalid_server_name_returns_error_json(self, monkeypatch, tmp_path, capsys, predictor_error_envelope):
        """Invalid server name: a ValidationError on stderr, exit 2."""
        monkeypatch.setattr(sys, "argv", [
            "run_predictor.py",
            "--server-name", "A" * 256,
            "--model-dir", str(tmp_path),
            "--telemetrydatajson", '{"cpu_usage": 0.5}',
        ])
        output = self._error_output(capsys, predictor_error_envelope, 2)
        assert output.get("error") == "ValidationError", output

    def test_invalid_server_name_path_traversal_returns_error(self, monkeypatch, tmp_path, capsys,
                                                              predictor_error_envelope):
        """Path traversal server name: a ValidationError on stderr, exit 2."""
        monkeypatch.setattr(sys, "argv", [
            "run_predictor.py",
            "--server-name", "../../etc",
            "--model-dir", str(tmp_path),
            "--telemetrydatajson", '{"cpu_usage": 0.5}',
        ])
        output = self._error_output(capsys, predictor_error_envelope, 2)
        assert output.get("error") == "ValidationError", output

    def test_invalid_analysis_type_exits_2(self, monkeypatch, tmp_path):
        """Invalid analysis type: argparse rejects the choice and exits 2."""
        monkeypatch.setattr(sys, "argv", [
            "run_predictor.py",
            "--server-name", "TEST-SERVER-01",
            "--analysis-type", "INVALID",
            "--model-dir", str(tmp_path),
            "--telemetrydatajson", '{"cpu_usage": 0.5}',
        ])
        with pytest.raises(SystemExit) as exc:
            predictor_module.main()
        assert exc.value.code == 2

    @staticmethod
    def _model_dir_case(case, tmp_path):
        """A model dir that does not exist, or one that exists and is empty."""
        if case == "nonexistent":
            return str(tmp_path / "nonexistent" / "models")
        return str(tmp_path)

    def _assert_model_error(self, case, monkeypatch, tmp_path, capsys, predictor_error_envelope):
        """The error object has category ModelError.

        predictor_error_envelope reads it from stderr when main() exits non-zero (AR-86) and from stdout
        on exit 0; test_model_dir_error_exit_code pins the code and the empty stdout.
        """
        monkeypatch.setattr(sys, "argv", [
            "run_predictor.py",
            "--server-name", "TEST-SERVER-01",
            "--model-dir", self._model_dir_case(case, tmp_path),
            "--telemetrydatajson", '{"cpu_usage": 0.5}',
        ])
        code = _main_exit_code(predictor_module)
        captured = capsys.readouterr()
        output = predictor_error_envelope(code, captured.out, captured.err)
        assert output.get("error") == "ModelError", output

    def test_nonexistent_model_dir_returns_error_json(self, monkeypatch, tmp_path, capsys,
                                                      predictor_error_envelope):
        """Non-existent model dir: an error object with category ModelError."""
        self._assert_model_error("nonexistent", monkeypatch, tmp_path, capsys, predictor_error_envelope)

    def test_empty_model_dir_returns_error_json(self, monkeypatch, tmp_path, capsys, predictor_error_envelope):
        """Empty model dir: an error object with category ModelError."""
        self._assert_model_error("empty", monkeypatch, tmp_path, capsys, predictor_error_envelope)

    @pytest.mark.parametrize("case", ["nonexistent", "empty"])
    def test_model_dir_error_exit_code(self, case, monkeypatch, tmp_path, capsys):
        """A model dir error exits 1 with nothing on stdout (AR-78, AR-86)."""
        monkeypatch.setattr(sys, "argv", [
            "run_predictor.py",
            "--server-name", "TEST-SERVER-01",
            "--model-dir", self._model_dir_case(case, tmp_path),
            "--telemetrydatajson", '{"cpu_usage": 0.5}',
        ])
        code = _main_exit_code(predictor_module)
        assert code == 1, f"exit code {code}"
        assert capsys.readouterr().out == ""

    def test_no_models_loaded_returns_error_json(self, monkeypatch, tmp_path, capsys, predictor_error_envelope):
        """ArcPredictor with empty models dict: a ModelError on stderr, exit 1."""
        (tmp_path / "placeholder.pkl").write_text("dummy")
        mock_pred = MagicMock()
        mock_pred.models = {}  # no models loaded
        monkeypatch.setattr(sys, "argv", [
            "run_predictor.py",
            "--server-name", "TEST-SERVER-01",
            "--model-dir", str(tmp_path),
            "--telemetrydatajson", '{"cpu_usage": 0.5}',
        ])
        # The real ArcPredictor on placeholder.pkl reports the same ModelError, so the row checks the patch applied.
        with patch("Python.run_predictor.ArcPredictor", return_value=mock_pred) as predictor_class:
            output = self._error_output(capsys, predictor_error_envelope, 1)
        predictor_class.assert_called_once()
        assert output.get("error") == "ModelError", output

    def test_invalid_telemetrydatajson_returns_error_json(self, monkeypatch, tmp_path, capsys,
                                                          predictor_error_envelope):
        """Malformed JSON in --telemetrydatajson: a ValidationError on stderr, exit 2."""
        (tmp_path / "model.pkl").write_text("dummy")
        monkeypatch.setattr(sys, "argv", [
            "run_predictor.py",
            "--server-name", "TEST-SERVER-01",
            "--model-dir", str(tmp_path),
            "--telemetrydatajson", "{invalid json!",
        ])
        with patch("Python.run_predictor.ArcPredictor", return_value=_mock_predictor()):
            output = self._error_output(capsys, predictor_error_envelope, 2)
        assert output.get("error") == "ValidationError", output

    def test_telemetry_json_decode_error_exits_2(self, monkeypatch, tmp_path, capsys, predictor_error_envelope):
        """A json.JSONDecodeError from the parser: a JSONParseError on stderr, exit 2.

        parse_json_safely reports invalid JSON as InputValidationError, so this row reaches the branch through
        the patch.
        """
        (tmp_path / "model.pkl").write_text("dummy")
        monkeypatch.setattr(sys, "argv", [
            "run_predictor.py",
            "--server-name", "TEST-SERVER-01",
            "--model-dir", str(tmp_path),
            "--telemetrydatajson", '{"cpu_usage": 0.5}',
        ])
        decode_error = json.JSONDecodeError("Expecting value", "x", 0)
        with patch("Python.run_predictor.ArcPredictor", return_value=_mock_predictor()), \
                patch("Python.run_predictor.parse_json_safely", side_effect=decode_error) as parser:
            output = self._error_output(capsys, predictor_error_envelope, 2)
        parser.assert_called_once()
        assert output.get("error") == "JSONParseError", output

    @pytest.mark.parametrize("payload", [
        json.dumps({f"k{i}": 0 for i in range(10001)}),
        json.dumps({"cpu_usage": 0.5, "pad": "x" * (10 * 1024 * 1024)}),
    ], ids=["keys", "size"])
    def test_telemetry_over_input_limit_exits_2(self, payload, monkeypatch, tmp_path, capsys, predictor_error_envelope):
        """A --telemetrydatajson over the key-count or size limit: a ValidationError on stderr, exit 2.

        In-process, so the payload is not bound by a command-line length limit.
        """
        (tmp_path / "model.pkl").write_text("dummy")
        monkeypatch.setattr(sys, "argv", [
            "run_predictor.py",
            "--server-name", "TEST-SERVER-01",
            "--model-dir", str(tmp_path),
            "--telemetrydatajson", payload,
        ])
        with patch("Python.run_predictor.ArcPredictor", return_value=_mock_predictor()):
            output = self._error_output(capsys, predictor_error_envelope, 2)
        assert output.get("error") == "ValidationError", output

    # ----- success paths -----

    def test_full_analysis_produces_all_three_fields(self, monkeypatch, tmp_path, capsys):
        """Full analysis type calls all three predictor methods."""
        (tmp_path / "model.pkl").write_text("dummy")
        monkeypatch.setattr(sys, "argv", self._base_argv(tmp_path))
        with patch("Python.run_predictor.ArcPredictor", return_value=_mock_predictor()):
            predictor_module.main()
        output = json.loads(capsys.readouterr().out)
        assert "health_prediction" in output
        assert "anomaly_detection" in output
        assert "failure_prediction" in output

    def test_health_analysis_only_calls_health(self, monkeypatch, tmp_path, capsys):
        """Health analysis type only produces health_prediction field."""
        (tmp_path / "model.pkl").write_text("dummy")
        monkeypatch.setattr(sys, "argv", [
            "run_predictor.py",
            "--server-name", "TEST-SERVER-01",
            "--analysis-type", "Health",
            "--model-dir", str(tmp_path),
            "--telemetrydatajson", '{"cpu_usage": 0.5}',
        ])
        with patch("Python.run_predictor.ArcPredictor", return_value=_mock_predictor()):
            predictor_module.main()
        output = json.loads(capsys.readouterr().out)
        assert "health_prediction" in output
        assert "anomaly_detection" not in output
        assert "failure_prediction" not in output

    def test_anomaly_analysis_only_calls_anomaly(self, monkeypatch, tmp_path, capsys):
        """Anomaly analysis type only produces anomaly_detection field."""
        (tmp_path / "model.pkl").write_text("dummy")
        monkeypatch.setattr(sys, "argv", [
            "run_predictor.py",
            "--server-name", "TEST-SERVER-01",
            "--analysis-type", "Anomaly",
            "--model-dir", str(tmp_path),
            "--telemetrydatajson", '{"cpu_usage": 0.5}',
        ])
        with patch("Python.run_predictor.ArcPredictor", return_value=_mock_predictor()):
            predictor_module.main()
        output = json.loads(capsys.readouterr().out)
        assert "anomaly_detection" in output
        assert "health_prediction" not in output
        assert "failure_prediction" not in output

    def test_failure_analysis_only_calls_failure(self, monkeypatch, tmp_path, capsys):
        """Failure analysis type only produces failure_prediction field."""
        (tmp_path / "model.pkl").write_text("dummy")
        monkeypatch.setattr(sys, "argv", [
            "run_predictor.py",
            "--server-name", "TEST-SERVER-01",
            "--analysis-type", "Failure",
            "--model-dir", str(tmp_path),
            "--telemetrydatajson", '{"cpu_usage": 0.5}',
        ])
        with patch("Python.run_predictor.ArcPredictor", return_value=_mock_predictor()):
            predictor_module.main()
        output = json.loads(capsys.readouterr().out)
        assert "failure_prediction" in output
        assert "health_prediction" not in output
        assert "anomaly_detection" not in output

    def test_output_contains_metadata(self, monkeypatch, tmp_path, capsys):
        """Output JSON always contains server_name, analysis_type, and timestamp."""
        (tmp_path / "model.pkl").write_text("dummy")
        monkeypatch.setattr(sys, "argv", self._base_argv(tmp_path))
        with patch("Python.run_predictor.ArcPredictor", return_value=_mock_predictor()):
            predictor_module.main()
        output = json.loads(capsys.readouterr().out)
        assert output.get("server_name") == "TEST-SERVER-01"
        assert output.get("analysis_type") == "Full"
        assert "timestamp" in output

    def test_predictor_exception_returns_error_json(self, monkeypatch, tmp_path, capsys, predictor_error_envelope):
        """Unexpected predictor exception: an InternalError on stderr, exit 1."""
        (tmp_path / "model.pkl").write_text("dummy")
        mock_pred = _mock_predictor()
        mock_pred.predict_health.side_effect = RuntimeError("predictor exploded")
        monkeypatch.setattr(sys, "argv", self._base_argv(tmp_path))
        with patch("Python.run_predictor.ArcPredictor", return_value=mock_pred):
            output = self._error_output(capsys, predictor_error_envelope, 1)
        assert output.get("error") == "InternalError", output
        assert output["details"]["exception_type"] == "RuntimeError"

    def test_detect_anomalies_exception_returns_error_json(self, monkeypatch, tmp_path, capsys,
                                                           predictor_error_envelope):
        """Exception in detect_anomalies: an InternalError on stderr, exit 1."""
        (tmp_path / "model.pkl").write_text("dummy")
        mock_pred = _mock_predictor()
        mock_pred.detect_anomalies.side_effect = ValueError("anomaly model error")
        monkeypatch.setattr(sys, "argv", [
            "run_predictor.py",
            "--server-name", "TEST-SERVER-01",
            "--analysis-type", "Anomaly",
            "--model-dir", str(tmp_path),
            "--telemetrydatajson", '{"cpu_usage": 0.5}',
        ])
        with patch("Python.run_predictor.ArcPredictor", return_value=mock_pred):
            output = self._error_output(capsys, predictor_error_envelope, 1)
        assert output.get("error") == "InternalError", output
        assert output["details"]["exception_type"] == "ValueError"

    def test_telemetrydatajson_schema_fails_returns_error(self, monkeypatch, tmp_path, capsys,
                                                          predictor_error_envelope):
        """A JSON array for --telemetrydatajson fails schema validation (type: object): a ValidationError on stderr, exit 2."""
        (tmp_path / "model.pkl").write_text("dummy")
        mock_pred = _mock_predictor()
        monkeypatch.setattr(sys, "argv", [
            "run_predictor.py",
            "--server-name", "TEST-SERVER-01",
            "--model-dir", str(tmp_path),
            "--telemetrydatajson", "[1, 2, 3]",
        ])
        with patch("Python.run_predictor.ArcPredictor", return_value=mock_pred):
            output = self._error_output(capsys, predictor_error_envelope, 2)
        assert output.get("error") == "ValidationError", output

    # ----- unmocked runs on models trained by the test helper -----

    def _run_trained(self, analysis_type, model_dir, monkeypatch, capsys):
        monkeypatch.setattr(sys, "argv", [
            "run_predictor.py",
            "--server-name", "TEST-SERVER-01",
            "--analysis-type", analysis_type,
            "--model-dir", str(model_dir),
            "--telemetrydatajson", json.dumps({
                "cpu_usage": 0.5, "memory_usage": 0.4,
                "disk_usage": 0.3, "network_latency": 20.0,
                "error_count": 0, "warning_count": 1,
            }),
        ])
        code = _main_exit_code(predictor_module)
        return code, json.loads(capsys.readouterr().out)

    @pytest.mark.parametrize("analysis_type, key, field", [
        ("Health", "health_prediction", "healthy_probability"),
        ("Failure", "failure_prediction", "failure_probability"),
    ])
    def test_run_predictor_unmocked_succeeds(self, analysis_type, key, field, monkeypatch, capsys,
                                             trained_model_dir):
        """Health and Failure on trained models succeed: the controls for the Full row below."""
        code, output = self._run_trained(analysis_type, trained_model_dir, monkeypatch, capsys)
        assert code == 0
        assert "error" not in output, output
        assert field in output[key]["prediction"]

    def test_run_predictor_full_serializes(self, monkeypatch, capsys, trained_model_dir):
        """Full on trained models writes every prediction as JSON (AR-78, AR-24)."""
        code, output = self._run_trained("Full", trained_model_dir, monkeypatch, capsys)
        assert code == 0
        assert "error" not in output, output
        assert isinstance(output["anomaly_detection"]["is_anomaly"], bool)
        assert "health_prediction" in output
        assert "failure_prediction" in output

    def test_detect_anomalies_is_anomaly_is_native_bool(self, trained_model_dir):
        """detect_anomalies returns is_anomaly as a Python bool, not a numpy bool (AR-24)."""
        from Python.predictive.predictor import ArcPredictor
        predictor = ArcPredictor(model_dir=str(trained_model_dir))
        # Telemetry holds the model's own ordered feature names, so the row does not depend on which features the helper drew.
        features = predictor.feature_info["anomaly_detection"]["ordered_features"]
        result = predictor.detect_anomalies({name: 0.5 for name in features})
        assert "error" not in result, result
        assert type(result["is_anomaly"]) is bool

    @pytest.mark.parametrize("method, field, value, expected", [
        ("detect_anomalies", "is_anomaly", np.bool_(True), True),
        ("predict_health", "healthy_probability", np.int64(1), 1),
        ("predict_health", "healthy_probability", np.float32(0.5), 0.5),
        ("predict_health", "healthy_probability", np.array([0.25, 0.75]), [0.25, 0.75]),
        ("predict_health", "healthy_probability", float("nan"), None),
        ("predict_health", "healthy_probability", float("inf"), None),
    ], ids=["np-bool", "np-int64", "np-float32", "ndarray", "nan", "inf"])
    def test_run_predictor_normalizes_numpy_values(self, method, field, value, expected,
                                                   monkeypatch, tmp_path, capsys):
        """run_predictor writes numpy values as native JSON types and non-finite floats as null (AR-24).

        Each expected value differs from the _mock_predictor default (is_anomaly False, healthy_probability
        0.9), and a patch that missed would load no models from tmp_path and print an error instead.
        """
        (tmp_path / "model.pkl").write_text("dummy")
        mock_pred = _mock_predictor()
        if method == "detect_anomalies":
            mock_pred.detect_anomalies.return_value[field] = value
            path = ("anomaly_detection", field)
        else:
            mock_pred.predict_health.return_value["prediction"][field] = value
            path = ("health_prediction", "prediction", field)
        monkeypatch.setattr(sys, "argv", self._base_argv(tmp_path))
        with patch("Python.run_predictor.ArcPredictor", return_value=mock_pred):
            code = _main_exit_code(predictor_module)
        output = json.loads(capsys.readouterr().out)
        assert code == 0
        assert "error" not in output, output
        got = output
        for key in path:
            got = got[key]
        assert type(got) is type(expected)
        assert got == expected


# ---------------------------------------------------------------------------
# The learner reads the schema's boolean `success` first (AR-35, PR-52)
# ---------------------------------------------------------------------------

class TestLearnerSuccessField:
    """--remediationoutcomejson must carry a boolean `success` (cli_contracts.schema.json).

    The learner used to read only `outcome`, so a schema-valid payload counted as a failure.
    Through the CLI the schema refuses a `success` that is not a boolean; the non-boolean rows
    cover callers of learn_from_remediation that bypass it.
    """

    @staticmethod
    def _learn(payload):
        learner = ArcRemediationLearner(config={})
        learner.learn_from_remediation(
            {"error_type": "ServiceFailure", "action": "restart_service", **payload})
        return learner, learner.success_patterns[("ServiceFailure", "restart_service")]

    def test_learner_counts_schema_success(self):
        learner, pattern = self._learn({"success": True})
        assert (pattern["success_count"], pattern["total_attempts"]) == (1, 1)
        assert learner.new_data_counter.get("failure_prediction_data") == 1

    def test_learner_success_false_wins_over_outcome(self):
        learner, pattern = self._learn({"success": False, "outcome": "Success"})
        assert (pattern["success_count"], pattern["total_attempts"]) == (0, 1)
        assert learner.new_data_counter.get("failure_prediction_data", 0) == 0

    def test_learner_falls_back_to_outcome_without_success(self):
        _, pattern = self._learn({"outcome": "Success"})
        assert (pattern["success_count"], pattern["total_attempts"]) == (1, 1)

    @pytest.mark.parametrize("success, outcome, expected", [
        ("true", "failure", 0),
        (1, "failure", 0),
        ("false", "Success", 1),
        (0, "Success", 1),
    ])
    def test_learner_reads_outcome_when_success_is_not_boolean(self, success, outcome, expected):
        _, pattern = self._learn({"success": success, "outcome": outcome})
        assert (pattern["success_count"], pattern["total_attempts"]) == (expected, 1)


# ---------------------------------------------------------------------------
# invoke_ai_engine retrain export with a real engine (nothing mocked)
# ---------------------------------------------------------------------------

def _apply_with_real_engine(tmp_path, batch_size, export_path, consume):
    """Parse the flags, record one outcome and apply the export; returns the results and the queue."""
    with open(CONFIG_PATH, encoding="utf-8-sig") as handle:
        config = json.load(handle)["aiComponents"]
    if batch_size is not None:
        config["model_config"]["remediation_update_batch_size"] = batch_size
    names = config["model_config"]["features"]["failure_prediction"]["required_features"]
    argv = ["--servername", "TEST-SERVER-01", "--remediationoutcomejson", json.dumps({
        "error_type": "ServiceFailure", "action": "restart_service", "success": True,
        "model_type": "failure_prediction", "features": dict.fromkeys(names, 1.0), "target": 1,
    })]
    if export_path is not None:
        argv += ["--exportretrainpath", export_path]
    if consume:
        argv.append("--consumeexportqueue")
    args = invoke_module.build_parser().parse_args(argv)
    engine = invoke_module.PredictiveAnalyticsEngine(config=config, model_dir=str(tmp_path))
    results = {}
    invoke_module.apply_remediation_options(
        engine, args, results, invoke_module.parse_remediation_payload(args))
    return results, engine.remediation_learner.pending_retrain_requests


@pytest.mark.parametrize("batch_size, export_name, consume, queued, left", [
    pytest.param(1, "export.json", True, 1, 0, id="path-and-consume"),
    pytest.param(1, "export.json", False, 1, 1, id="path-only"),
    pytest.param(1, None, True, 1, 0, id="consume-only"),
    pytest.param(1, None, False, 1, 1, id="neither"),
    pytest.param(1, "", True, 1, 0, id="empty-path-and-consume"),
    pytest.param(None, "export.json", True, 0, 0, id="default-batch-path-and-consume"),
])
def test_retrain_requests_by_flags(tmp_path, batch_size, export_name, consume, queued, left):
    """The requests one outcome queues: on stdout, in the export file, and left in the queue."""
    export_path = str(tmp_path / export_name) if export_name else export_name
    results, queue = _apply_with_real_engine(tmp_path, batch_size, export_path, consume)

    outcome = results["remediation_outcome"]
    assert outcome["trainer_response"]["threshold"] == (batch_size or 10)
    requests = outcome["pending_retrain_requests"]
    assert [request["model_type"] for request in requests] == ["failure_prediction"] * queued
    if export_path:
        with open(export_path, encoding="utf-8") as handle:
            assert json.load(handle)["pending_retrain_requests"] == requests
        assert results["retrain_export"]["count"] == queued
    else:
        assert "retrain_export" not in results
    assert queue == requests[:left]


def test_failed_export_returns_the_consumed_requests(tmp_path):
    """The export path is a directory, so the write fails; the error result holds the request."""
    results, queue = _apply_with_real_engine(tmp_path, 1, str(tmp_path), True)
    export = results["retrain_export"]
    assert export["status"] == "error"
    assert len(export["pending_retrain_requests"]) == 1
    assert export["pending_retrain_requests"] == results["remediation_outcome"]["pending_retrain_requests"]
    assert queue == []
