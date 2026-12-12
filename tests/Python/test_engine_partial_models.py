"""PR-59 (AR-44): fail cleanly when the model directory is incomplete.

- validate_model_directory requires nine files: <type>_model.pkl, <type>_scaler.pkl and
  <type>_feature_importance.pkl for health_prediction, anomaly_detection and failure_prediction,
  the names ArcModelTrainer.save_models writes and ArcPredictor.load_models reads.
- PredictiveAnalyticsEngine.analyze_deployment_risk raises ModelPredictionError when a predictor
  returns a dict with an 'error' key, before it reads any prediction key.
- invoke_ai_engine.py writes that error to stderr as a ModelError envelope and exits
  ExitCode.CONFIG_ERROR.

The expected file names are written out here rather than read from resilience, so a change to the
source list fails these rows. The engine module is imported whole and ModelPredictionError is read
from it inside the rows, so this file collects at base and its rows fail one by one instead of the
whole module erroring at import.
"""

from __future__ import annotations

import contextlib
import importlib.util
import io
import json
import shutil
import sys
from pathlib import Path
from unittest.mock import MagicMock, patch

import joblib
import pytest

REPO_ROOT = Path(__file__).resolve().parents[2]
SRC_DIR = REPO_ROOT / "src"
if str(SRC_DIR) not in sys.path:
    sys.path.insert(0, str(SRC_DIR))

import Python.invoke_ai_engine as engine_cli  # noqa: E402
import Python.predictive.predictive_analytics_engine as engine_module  # noqa: E402
from Python.common.resilience import ErrorCategory, ExitCode, validate_model_directory  # noqa: E402

CONFIG_PATH = SRC_DIR / "config" / "ai_config.json"
HELPER = REPO_ROOT / "tests" / "Python" / "helpers" / "setup_dummy_models_for_ps_integration.py"
CID = "cid-59"
TYPES = ("health_prediction", "anomaly_detection", "failure_prediction")
ARTIFACTS = [f"{model_type}_{suffix}.pkl"
             for model_type in TYPES for suffix in ("model", "scaler", "feature_importance")]
SERVER_DATA = {"server_name_id": "SRV59", "cpu_usage": 0.5, "memory_usage": 0.4}
# Every key the predictor's success paths return (predictor.py predict_health, detect_anomalies,
# predict_failures).
GOOD = {
    "health_prediction": {"prediction": {"healthy_probability": 0.9, "unhealthy_probability": 0.1},
                          "feature_impacts": {}, "timestamp": "2026-12-08T10:00:00"},
    "failure_prediction": {"prediction": {"failure_probability": 0.1, "normal_probability": 0.9},
                           "feature_impacts": {}, "risk_level": "Low", "timestamp": "2026-12-08T10:00:00"},
    "anomaly_detection": {"is_anomaly": False, "anomaly_score": 0.2, "timestamp": "2026-12-08T10:00:00"},
}


def write_artifacts(folder: Path, skip=()) -> Path:
    folder.mkdir(parents=True, exist_ok=True)
    for name in ARTIFACTS:
        if name not in skip:
            (folder / name).write_text("dummy")
    return folder


def envelope(err: str) -> dict:
    """The JSON object starting at the last line that is exactly '{' (emit_error writes indent=4).

    The real engine may also log to stderr, so the whole stream is not parsed.
    """
    lines = err.splitlines(keepends=True)
    starts = [index for index, line in enumerate(lines) if line.rstrip("\r\n") == "{"]
    assert starts, err
    body, _ = json.JSONDecoder().raw_decode("".join(lines[starts[-1]:]))
    return body


class TestModelDirectoryTriplet:
    """validate_model_directory accepts a directory only when it holds all nine files."""

    def test_complete_directory_accepted(self, tmp_path):
        assert validate_model_directory(str(write_artifacts(tmp_path / "m")), exit_on_error=False) is True

    def test_extra_files_accepted(self, tmp_path):
        folder = write_artifacts(tmp_path / "m")
        (folder / "notes.txt").write_text("x")
        assert validate_model_directory(str(folder), exit_on_error=False) is True

    @pytest.mark.parametrize("missing", ARTIFACTS)
    def test_missing_artifact_returns_false(self, tmp_path, missing):
        folder = write_artifacts(tmp_path / "m", skip={missing})
        assert validate_model_directory(str(folder), exit_on_error=False) is False

    @pytest.mark.parametrize("missing", ARTIFACTS)
    def test_missing_artifact_exits_model_error(self, tmp_path, capsys, missing):
        folder = write_artifacts(tmp_path / "m", skip={missing})
        with pytest.raises(SystemExit) as exc:
            validate_model_directory(str(folder), exit_on_error=True, correlation_id=CID)
        body = envelope(capsys.readouterr().err)
        assert exc.value.code == ExitCode.CONFIG_ERROR
        assert body["error"] == ErrorCategory.MODEL_ERROR
        assert body["details"]["missing_artifacts"] == [missing]
        assert body["details"]["model_dir"] == str(folder)
        assert body["correlation_id"] == CID

    def test_every_missing_artifact_listed(self, tmp_path, capsys):
        skip = {"health_prediction_scaler.pkl", "failure_prediction_feature_importance.pkl"}
        folder = write_artifacts(tmp_path / "m", skip=skip)
        with pytest.raises(SystemExit):
            validate_model_directory(str(folder), exit_on_error=True, correlation_id=CID)
        listed = envelope(capsys.readouterr().err)["details"]["missing_artifacts"]
        assert len(listed) == 2
        assert set(listed) == skip

    def test_old_single_file_shape_refused(self, tmp_path, capsys):
        # The shape older tests used as a valid directory: one model.pkl.
        folder = tmp_path / "m"
        folder.mkdir()
        (folder / "model.pkl").write_text("dummy")
        with pytest.raises(SystemExit) as exc:
            validate_model_directory(str(folder), exit_on_error=True, correlation_id=CID)
        listed = envelope(capsys.readouterr().err)["details"]["missing_artifacts"]
        assert exc.value.code == ExitCode.CONFIG_ERROR
        assert len(listed) == 9
        assert set(listed) == set(ARTIFACTS)

    def test_empty_directory_keeps_empty_message(self, tmp_path, capsys):
        folder = tmp_path / "m"
        folder.mkdir()
        with pytest.raises(SystemExit) as exc:
            validate_model_directory(str(folder), exit_on_error=True, correlation_id=CID)
        body = envelope(capsys.readouterr().err)
        assert exc.value.code == ExitCode.CONFIG_ERROR
        assert "empty" in body["message"]
        assert "missing_artifacts" not in body["details"]

    def test_directory_named_like_artifact_refused(self, tmp_path):
        folder = write_artifacts(tmp_path / "m", skip={"health_prediction_model.pkl"})
        (folder / "health_prediction_model.pkl").mkdir()
        assert validate_model_directory(str(folder), exit_on_error=False) is False


def engine_with(results):
    """An engine built without loading anything; its predictor returns the given dicts."""
    engine = engine_module.PredictiveAnalyticsEngine.__new__(engine_module.PredictiveAnalyticsEngine)
    engine.config = {}
    engine.logger = MagicMock()
    engine.predictor = MagicMock()
    engine.predictor.predict_health.return_value = results["health_prediction"]
    engine.predictor.predict_failures.return_value = results["failure_prediction"]
    engine.predictor.detect_anomalies.return_value = results["anomaly_detection"]
    engine.pattern_analyzer = MagicMock()
    engine.pattern_analyzer.analyze_patterns.return_value = {}
    return engine


class TestEngineChecksPredictorErrors:
    """analyze_deployment_risk stops on a predictor error dict instead of indexing it."""

    def test_successful_predictions_analyzed(self):
        result = engine_with(dict(GOOD)).analyze_deployment_risk(dict(SERVER_DATA))
        assert result["health_status"] == GOOD["health_prediction"]
        assert result["failure_risk"] == GOOD["failure_prediction"]
        assert result["anomalies"] == GOOD["anomaly_detection"]
        assert "overall_risk" in result

    @pytest.mark.parametrize("model_type", TYPES)
    def test_predictor_error_raises_model_prediction_error(self, model_type):
        results = dict(GOOD)
        results[model_type] = {"error": "ModelNotLoaded", "model_type": model_type, "message": "m"}
        with pytest.raises(engine_module.ModelPredictionError) as exc:
            engine_with(results).analyze_deployment_risk(dict(SERVER_DATA))
        assert exc.value.model_type == model_type
        assert exc.value.predictor_error == "ModelNotLoaded"

    def test_error_label_comes_from_engine(self):
        # A predictor error dict that names another model type is labelled by the slot it filled.
        results = dict(GOOD)
        results["failure_prediction"] = {"error": "Feature preparation failed", "model_type": "other"}
        with pytest.raises(engine_module.ModelPredictionError) as exc:
            engine_with(results).analyze_deployment_risk(dict(SERVER_DATA))
        assert exc.value.model_type == "failure_prediction"


@pytest.fixture(scope="module")
def trained_models(tmp_path_factory):
    """A model directory written by the helper the Pester integration tests use (ArcModelTrainer).

    Built once per module, before any row's capsys, with the helper's prints kept
    off stdout; each row copies it.
    """
    spec = importlib.util.spec_from_file_location("pr59_dummy_models", HELPER)
    helper = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(helper)
    folder = tmp_path_factory.mktemp("pr59") / "trained"
    with contextlib.redirect_stdout(io.StringIO()):
        helper.create_dummy_models(str(folder), str(CONFIG_PATH))
    return folder


@pytest.fixture(scope="module")
def untyped_feature_models(tmp_path_factory):
    """Like trained_models, but the health model also trains on 'hour', a field serverDataInput does not type.

    The helper trains on the configured required_features (PR-78), which in the shipped config are all typed
    serverDataInput fields, so it is given a copy of the config with 'hour' added to health_prediction's list.
    """
    spec = importlib.util.spec_from_file_location("pr59_dummy_models_untyped", HELPER)
    helper = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(helper)
    root = tmp_path_factory.mktemp("pr59-untyped")
    config = json.loads(CONFIG_PATH.read_text())
    config["aiComponents"]["model_config"]["features"]["health_prediction"]["required_features"].append("hour")
    config_path = root / "ai_config.json"
    config_path.write_text(json.dumps(config))
    folder = root / "trained"
    with contextlib.redirect_stdout(io.StringIO()):
        helper.create_dummy_models(str(folder), str(config_path))
    return folder


def copy_of(trained: Path, tmp_path: Path) -> Path:
    """Each row damages its own copy, so ArcPredictor's cache (keyed by realpath) never serves it."""
    folder = tmp_path / "models"
    shutil.copytree(trained, folder)
    return folder


def run_cli(monkeypatch, folder: Path, server_data=None):
    argv = ["invoke_ai_engine.py", "--servername", "SRV59", "--configpath", str(CONFIG_PATH),
            "--modeldir", str(folder), "--serverdatajson", json.dumps(server_data or SERVER_DATA),
            "--correlation-id", CID]
    monkeypatch.setattr(sys, "argv", argv)
    with pytest.raises(SystemExit) as exc:
        engine_cli.main()
    return exc.value.code


class TestPartialModelDirectoryCli:
    """invoke_ai_engine.py on a trained directory and on damaged copies of it (real engine)."""

    def test_trained_directory_accepted(self, trained_models):
        assert validate_model_directory(str(trained_models), exit_on_error=False) is True

    def test_trained_directory_succeeds(self, monkeypatch, tmp_path, trained_models, capsys):
        code = run_cli(monkeypatch, copy_of(trained_models, tmp_path))
        assert code == ExitCode.SUCCESS
        assert "overall_risk" in json.loads(capsys.readouterr().out)

    def test_partial_model_dir_structured_error(self, monkeypatch, tmp_path, trained_models, capsys):
        folder = copy_of(trained_models, tmp_path)
        (folder / "anomaly_detection_model.pkl").unlink()
        code = run_cli(monkeypatch, folder)
        captured = capsys.readouterr()
        body = envelope(captured.err)
        assert code == ExitCode.CONFIG_ERROR
        assert body["error"] == ErrorCategory.MODEL_ERROR
        assert body["details"]["missing_artifacts"] == ["anomaly_detection_model.pkl"]
        assert body["correlation_id"] == CID
        assert captured.out == ""

    @pytest.mark.parametrize("model_type", TYPES)
    def test_predictor_error_exits_model_error(self, monkeypatch, tmp_path, trained_models, capsys, model_type):
        # All nine files are present; an empty saved feature list makes the predictor return an error dict.
        folder = copy_of(trained_models, tmp_path)
        joblib.dump({"names": [], "importances": None}, folder / f"{model_type}_feature_importance.pkl")
        code = run_cli(monkeypatch, folder)
        captured = capsys.readouterr()
        body = envelope(captured.err)
        assert code == ExitCode.CONFIG_ERROR
        assert body["error"] == ErrorCategory.MODEL_ERROR
        assert body["details"]["model_type"] == model_type
        assert "Feature preparation failed" in body["details"]["predictor_error"]
        assert body["correlation_id"] == CID
        assert captured.out == ""

    @pytest.mark.parametrize("value", [{"a": 1}, [1, 2]], ids=["object", "array"])
    def test_unconvertible_feature_value_exits_model_error(self, monkeypatch, tmp_path, untyped_feature_models,
                                                           capsys, value):
        # 'hour' is a trained feature that serverDataInput does not type (additionalProperties: true).
        code = run_cli(monkeypatch, copy_of(untyped_feature_models, tmp_path),
                       {"server_name_id": "SRV59", "hour": value})
        captured = capsys.readouterr()
        body = envelope(captured.err)
        assert code == ExitCode.CONFIG_ERROR
        assert body["error"] == ErrorCategory.MODEL_ERROR
        assert body["details"]["model_type"] in TYPES
        assert captured.out == ""

    def test_unconvertible_string_value_uses_zero(self, monkeypatch, tmp_path, untyped_feature_models, capsys):
        # A string the predictor cannot convert becomes 0.0 (predictor.py prepare_features), not an error.
        folder = copy_of(untyped_feature_models, tmp_path)
        assert "hour" in joblib.load(folder / "health_prediction_feature_importance.pkl")["names"]
        code = run_cli(monkeypatch, folder, {"server_name_id": "SRV59", "hour": "abc"})
        assert code == ExitCode.SUCCESS
        assert "overall_risk" in json.loads(capsys.readouterr().out)


class TestModelPredictionErrorCli:
    """The CLI's except clause, with the engine mocked to raise (no training involved)."""

    def test_mocked_model_prediction_error_exits_model_error(self, monkeypatch, tmp_path, capsys):
        engine = MagicMock()
        engine.analyze_deployment_risk.side_effect = engine_module.ModelPredictionError(
            "anomaly_detection", "ModelNotLoaded")
        monkeypatch.setattr(sys, "argv", [
            "invoke_ai_engine.py", "--servername", "SRV59", "--configpath", str(CONFIG_PATH),
            "--modeldir", str(write_artifacts(tmp_path / "m")), "--correlation-id", CID])
        with patch("Python.invoke_ai_engine.PredictiveAnalyticsEngine", return_value=engine):
            with pytest.raises(SystemExit) as exc:
                engine_cli.main()
        captured = capsys.readouterr()
        body = envelope(captured.err)
        assert exc.value.code == ExitCode.CONFIG_ERROR
        assert body["error"] == ErrorCategory.MODEL_ERROR
        assert body["details"]["model_type"] == "anomaly_detection"
        assert body["details"]["predictor_error"] == "ModelNotLoaded"
        assert body["correlation_id"] == CID
        assert captured.out == ""
