"""PR-60 (AR-25): --analysistype selects the predictors the engine runs.

- PredictiveAnalyticsEngine.analyze_deployment_risk(server_data, analysis_type='Full') runs the health, failure and
  anomaly predictors for Full, and only the named one for Health, Failure or Anomaly. Any other value raises
  ValueError before a predictor runs.
- A skipped predictor's key (health_status, failure_risk, anomalies) stays in the result as None.
- overall_risk is kept for every type and computed from the predictors that ran: the score divides the weighted risk by
  the weights of those predictors, confidence averages the certainty of the probability models that ran (None when
  none ran), and analysis_scope lists the predictors that ran.
- invoke_ai_engine.main passes --analysistype to the engine.

Engine rows build the engine with __new__ (as test_engine_partial_models.py does) and check which predictor methods
ran. CLI rows run main() in-process on the trained models from conftest's trained_model_dir, or on a copy of them.
Values are written out here; no name this card adds to src/ is imported.
"""

from __future__ import annotations

import copy
import json
import shutil
import sys
from pathlib import Path
from unittest.mock import ANY, MagicMock, patch

import joblib
import pytest

REPO_ROOT = Path(__file__).resolve().parents[2]
SRC_DIR = REPO_ROOT / "src"
if str(SRC_DIR) not in sys.path:
    sys.path.insert(0, str(SRC_DIR))

import Python.invoke_ai_engine as engine_cli  # noqa: E402
import Python.predictive.predictive_analytics_engine as engine_module  # noqa: E402

CONFIG_PATH = SRC_DIR / "config" / "ai_config.json"
SERVER_DATA = {"server_name_id": "SRV60", "cpu_usage": 0.5, "memory_usage": 0.4}
ARTIFACTS = [f"{model_type}_{suffix}.pkl"
             for model_type in ("health_prediction", "anomaly_detection", "failure_prediction")
             for suffix in ("model", "scaler", "feature_importance")]
METHODS = {"health_prediction": "predict_health", "failure_prediction": "predict_failures",
           "anomaly_detection": "detect_anomalies"}
SCOPE = {
    "Full": ["health_prediction", "failure_prediction", "anomaly_detection"],
    "Health": ["health_prediction"],
    "Failure": ["failure_prediction"],
    "Anomaly": ["anomaly_detection"],
}
RESULT_KEY = {"health_prediction": "health_status", "failure_prediction": "failure_risk",
              "anomaly_detection": "anomalies"}
TYPES = list(SCOPE)

HEALTH = {"prediction": {"healthy_probability": 0.65, "unhealthy_probability": 0.35},
          "feature_impacts": {"h_feat": 0.5}, "timestamp": "2026-12-12T10:00:00"}
FAILURE = {"prediction": {"failure_probability": 0.45, "normal_probability": 0.55},
           "feature_impacts": {"f_feat": 0.4}, "risk_level": "Medium", "timestamp": "2026-12-12T10:00:00"}
ANOMALY = {"is_anomaly": True, "anomaly_score": -0.6, "timestamp": "2026-12-12T10:00:00"}
ANOMALY_NORMAL = {"is_anomaly": False, "anomaly_score": 0.1, "timestamp": "2026-12-12T10:00:00"}
PATTERN_REC = {"action": "Review pattern", "details": "Pattern detail", "priority": 0.5}
ERROR = {"error": "ModelNotLoaded", "message": "m"}


def build_engine(anomaly=None, overrides=None):
    """An engine whose __init__ did not run; its predictor returns the dicts above, or the overrides by model type."""
    engine = engine_module.PredictiveAnalyticsEngine.__new__(engine_module.PredictiveAnalyticsEngine)
    engine.config = {}
    engine.logger = MagicMock()
    engine.predictor = MagicMock()
    results = {"health_prediction": copy.deepcopy(HEALTH), "failure_prediction": copy.deepcopy(FAILURE),
               "anomaly_detection": copy.deepcopy(ANOMALY if anomaly is None else anomaly)}
    results.update(overrides or {})
    for model_type, method in METHODS.items():
        getattr(engine.predictor, method).return_value = results[model_type]
    engine.pattern_analyzer = MagicMock()
    engine.pattern_analyzer.analyze_patterns.return_value = {"recommendations": [dict(PATTERN_REC)]}
    return engine, results


def analyze(engine, analysis_type):
    return engine.analyze_deployment_risk(dict(SERVER_DATA), analysis_type=analysis_type)


def assert_ran(engine, analysis_type):
    """The predictors in SCOPE[analysis_type] ran once on the server data; the others did not run."""
    for model_type, method in METHODS.items():
        predictor_method = getattr(engine.predictor, method)
        if model_type in SCOPE[analysis_type]:
            predictor_method.assert_called_once_with(SERVER_DATA)
        else:
            predictor_method.assert_not_called()


def _ladder(engine, score):
    """The engine's score-to-level ladder; the one place these rows name it (PR-86 replaces it)."""
    return engine._get_risk_level(score)


# ----- engine: which predictors run -----

@pytest.mark.parametrize("analysis_type", TYPES)
def test_predictors_called_per_type(analysis_type):
    engine, _ = build_engine()
    analyze(engine, analysis_type)
    assert_ran(engine, analysis_type)


def test_default_analysis_type_is_full():
    engine, _ = build_engine()
    engine.analyze_deployment_risk(dict(SERVER_DATA))
    assert_ran(engine, "Full")


@pytest.mark.parametrize(
    "value",
    ["health", "FULL", "", None, "Bogus", " Full", ["Full"]],
    ids=["lower-health", "upper-full", "empty", "none", "bogus", "padded", "list"],
)
def test_unknown_analysis_type_raises_before_any_predictor(value):
    engine, _ = build_engine()
    with pytest.raises(ValueError):
        analyze(engine, value)
    for method in METHODS.values():
        getattr(engine.predictor, method).assert_not_called()


# ----- engine: result shape -----

@pytest.mark.parametrize("analysis_type", TYPES)
def test_skipped_predictor_keys_are_null(analysis_type):
    engine, results = build_engine()
    result = analyze(engine, analysis_type)
    assert_ran(engine, analysis_type)
    for model_type, key in RESULT_KEY.items():
        assert key in result
        if model_type in SCOPE[analysis_type]:
            assert result[key] == results[model_type]
        else:
            assert result[key] is None


@pytest.mark.parametrize("analysis_type", TYPES)
def test_analysis_scope_lists_predictors_that_ran(analysis_type):
    engine, _ = build_engine()
    result = analyze(engine, analysis_type)
    assert_ran(engine, analysis_type)
    assert result["overall_risk"]["analysis_scope"] == SCOPE[analysis_type]


# (case id, analysis type, anomaly dict, expected score). Weights 0.4 / 0.4 / 0.2 over the risks
# 1 - 0.65 = 0.35 (health), 0.45 (failure) and 1 or 0 (anomaly), divided by the weights that ran.
SCORE_CASES = [
    ("Full", "Full", ANOMALY, 0.52),
    ("Health", "Health", ANOMALY, 0.35),
    ("Failure", "Failure", ANOMALY, 0.45),
    ("Anomaly", "Anomaly", ANOMALY, 1.0),
    ("Anomaly-normal", "Anomaly", ANOMALY_NORMAL, 0.0),
]


@pytest.mark.parametrize("analysis_type, anomaly, expected", [c[1:] for c in SCORE_CASES],
                         ids=[c[0] for c in SCORE_CASES])
def test_score_and_level_from_predictors_that_ran(analysis_type, anomaly, expected):
    engine, _ = build_engine(anomaly=anomaly)
    risk = analyze(engine, analysis_type)["overall_risk"]
    assert_ran(engine, analysis_type)
    assert isinstance(risk["score"], float)
    assert risk["score"] == pytest.approx(expected)
    assert risk["level"] == _ladder(engine, expected)
    if analysis_type == "Full":
        # The expression _calculate_overall_risk evaluated before AR-25, term for term, compared exactly.
        assert risk["score"] == (1 - 0.65) * 0.4 + 0.45 * 0.4 + 1 * 0.2


# Probabilities whose one-model score drifted in the last bit when the weighted sum was divided by the weight
# afterwards ((r * w) / w): failure 0.1 gave 0.10000000000000002, health 0.18 gave 0.8200000000000002.
@pytest.mark.parametrize("model_type, probability", [("failure_prediction", 0.1), ("health_prediction", 0.18)],
                         ids=["failure-0.1", "health-0.18"])
def test_single_model_score_equals_its_risk(model_type, probability):
    if model_type == "health_prediction":
        prediction = {"prediction": {"healthy_probability": probability}, "feature_impacts": {}}
        overrides, analysis_type, risk = {model_type: prediction}, "Health", 1 - probability
    else:
        prediction = {"prediction": {"failure_probability": probability}, "feature_impacts": {}}
        overrides, analysis_type, risk = {model_type: prediction}, "Failure", probability
    engine, _ = build_engine(overrides=overrides)
    score = analyze(engine, analysis_type)["overall_risk"]["score"]
    assert_ran(engine, analysis_type)
    assert score == risk


# Certainty abs(2p - 1): health abs(1.3 - 1) = 0.3, failure abs(0.9 - 1) = 0.1. No probability model runs
# for Anomaly, so its confidence is None.
@pytest.mark.parametrize("analysis_type, expected",
                         [("Full", 0.2), ("Health", 0.3), ("Failure", 0.1), ("Anomaly", None)],
                         ids=TYPES)
def test_confidence_from_predictors_that_ran(analysis_type, expected):
    engine, _ = build_engine()
    risk = analyze(engine, analysis_type)["overall_risk"]
    assert_ran(engine, analysis_type)
    assert "confidence" in risk
    if expected is None:
        assert risk["confidence"] is None
    else:
        assert risk["confidence"] == pytest.approx(expected)


FACTOR_CASES = [
    ("Full", "Full", ANOMALY, {"Health", "Failure", "Anomaly"}),
    ("Health", "Health", ANOMALY, {"Health"}),
    ("Failure", "Failure", ANOMALY, {"Failure"}),
    ("Anomaly", "Anomaly", ANOMALY, {"Anomaly"}),
    ("Anomaly-normal", "Anomaly", ANOMALY_NORMAL, set()),
]


@pytest.mark.parametrize("analysis_type, anomaly, expected", [c[1:] for c in FACTOR_CASES],
                         ids=[c[0] for c in FACTOR_CASES])
def test_contributing_factors_from_predictors_that_ran(analysis_type, anomaly, expected):
    engine, _ = build_engine(anomaly=anomaly)
    risk = analyze(engine, analysis_type)["overall_risk"]
    assert_ran(engine, analysis_type)
    assert {factor["category"] for factor in risk["contributing_factors"]} == expected


RECOMMENDATION_CASES = [
    ("Full", "Full", ANOMALY, {"Health", "Failure Prevention", "Anomaly", "Pattern"}),
    ("Health", "Health", ANOMALY, {"Health", "Pattern"}),
    ("Failure", "Failure", ANOMALY, {"Failure Prevention", "Pattern"}),
    ("Anomaly", "Anomaly", ANOMALY, {"Anomaly", "Pattern"}),
    ("Anomaly-normal", "Anomaly", ANOMALY_NORMAL, {"Pattern"}),
]


@pytest.mark.parametrize("analysis_type, anomaly, expected", [c[1:] for c in RECOMMENDATION_CASES],
                         ids=[c[0] for c in RECOMMENDATION_CASES])
def test_recommendations_from_predictors_that_ran(analysis_type, anomaly, expected):
    engine, _ = build_engine(anomaly=anomaly)
    result = analyze(engine, analysis_type)
    assert_ran(engine, analysis_type)
    assert {rec["category"] for rec in result["recommendations"]} == expected


# ----- engine: predictor error dicts -----

@pytest.mark.parametrize("analysis_type", ["Health", "Failure", "Anomaly"])
def test_error_from_predictor_that_ran_raises(analysis_type):
    ran = SCOPE[analysis_type][0]
    engine, _ = build_engine(overrides={ran: dict(ERROR)})
    with pytest.raises(engine_module.ModelPredictionError) as exc:
        analyze(engine, analysis_type)
    assert_ran(engine, analysis_type)
    assert exc.value.model_type == ran
    assert exc.value.predictor_error == "ModelNotLoaded"


@pytest.mark.parametrize("analysis_type", ["Health", "Failure", "Anomaly"])
def test_error_from_skipped_predictor_not_reached(analysis_type):
    ran = SCOPE[analysis_type][0]
    skipped = {model_type: dict(ERROR) for model_type in METHODS if model_type != ran}
    engine, results = build_engine(overrides=skipped)
    result = analyze(engine, analysis_type)
    assert_ran(engine, analysis_type)
    assert result[RESULT_KEY[ran]] == results[ran]


# ----- CLI -----

def envelope(err: str) -> dict:
    """The JSON object starting at the last line that is exactly '{' (emit_error writes indent=4)."""
    lines = err.splitlines(keepends=True)
    starts = [index for index, line in enumerate(lines) if line.rstrip("\r\n") == "{"]
    assert starts, err
    body, _ = json.JSONDecoder().raw_decode("".join(lines[starts[-1]:]))
    return body


def run_cli(monkeypatch, folder: Path, analysis_type: str) -> int:
    monkeypatch.setattr(sys, "argv", [
        "invoke_ai_engine.py", "--servername", "SRV60", "--analysistype", analysis_type,
        "--configpath", str(CONFIG_PATH), "--modeldir", str(folder), "--serverdatajson", json.dumps(SERVER_DATA)])
    with pytest.raises(SystemExit) as exc:
        engine_cli.main()
    return exc.value.code


def copy_of(trained: Path, tmp_path: Path) -> Path:
    """A copy each row may damage, at a new path; ArcPredictor's cache is keyed by realpath."""
    folder = tmp_path / "models"
    shutil.copytree(trained, folder)
    return folder


@pytest.mark.parametrize("analysis_type", TYPES)
def test_cli_passes_analysis_type_to_engine(monkeypatch, tmp_path, analysis_type):
    for name in ARTIFACTS:
        (tmp_path / name).write_text("dummy")
    engine = MagicMock()
    engine.analyze_deployment_risk.return_value = {"overall_risk": {"score": 0.25, "level": "Low"},
                                                   "recommendations": []}
    with patch("Python.invoke_ai_engine.PredictiveAnalyticsEngine", return_value=engine):
        code = run_cli(monkeypatch, tmp_path, analysis_type)
    assert code == 0
    engine.analyze_deployment_risk.assert_called_once_with(ANY, analysis_type=analysis_type)
    assert engine.analyze_deployment_risk.call_args[0][0] == SERVER_DATA


def test_health_output_differs_from_full(monkeypatch, trained_model_dir, capsys):
    """The card's Proof row: on trained models, Health runs only the health model and Full runs all three."""
    assert run_cli(monkeypatch, trained_model_dir, "Health") == 0
    health = json.loads(capsys.readouterr().out)
    assert health["input_analysistype"] == "Health"
    assert "failure_risk" in health and health["failure_risk"] is None
    assert "anomalies" in health and health["anomalies"] is None
    assert isinstance(health["health_status"], dict)
    assert health["overall_risk"].get("analysis_scope") == ["health_prediction"]

    assert run_cli(monkeypatch, trained_model_dir, "Full") == 0
    full = json.loads(capsys.readouterr().out)
    assert full["input_analysistype"] == "Full"
    for key in ("health_status", "failure_risk", "anomalies"):
        assert isinstance(full[key], dict)
    assert full["overall_risk"].get("analysis_scope") == SCOPE["Full"]


@pytest.mark.parametrize(
    "analysis_type",
    ["Health", "Anomaly"],
    ids=["Health-skips-anomaly", "Anomaly-uses-anomaly"],
)
def test_damaged_feature_file_of_skipped_model(monkeypatch, tmp_path, trained_model_dir, capsys, analysis_type):
    # All nine files are present; an empty saved feature list makes the anomaly predictor return an error dict
    # (the damage test_engine_partial_models.py uses).
    folder = copy_of(trained_model_dir, tmp_path)
    joblib.dump({"names": [], "importances": None}, folder / "anomaly_detection_feature_importance.pkl")
    code = run_cli(monkeypatch, folder, analysis_type)
    captured = capsys.readouterr()
    if analysis_type == "Health":
        assert code == 0
        out = json.loads(captured.out)
        assert out["overall_risk"].get("analysis_scope") == ["health_prediction"]
    else:
        assert code == 2
        body = envelope(captured.err)
        assert body["error"] == "ModelError"
        assert body["details"]["model_type"] == "anomaly_detection"


def test_anomaly_output_has_null_confidence(monkeypatch, trained_model_dir, capsys):
    assert run_cli(monkeypatch, trained_model_dir, "Anomaly") == 0
    out = json.loads(capsys.readouterr().out)
    assert out["input_analysistype"] == "Anomaly"
    assert "health_status" in out and out["health_status"] is None
    assert "failure_risk" in out and out["failure_risk"] is None
    assert isinstance(out["anomalies"], dict)
    assert "confidence" in out["overall_risk"] and out["overall_risk"]["confidence"] is None
    assert out["overall_risk"].get("analysis_scope") == ["anomaly_detection"]


def test_nine_artifacts_still_required_for_subset_type(monkeypatch, tmp_path, trained_model_dir, capsys):
    # A Health run still needs the anomaly model file: the model-directory check asks for all nine files
    # (a follow-up may change this).
    folder = copy_of(trained_model_dir, tmp_path)
    (folder / "anomaly_detection_model.pkl").unlink()
    code = run_cli(monkeypatch, folder, "Health")
    body = envelope(capsys.readouterr().err)
    assert code == 2
    assert body["details"]["missing_artifacts"] == ["anomaly_detection_model.pkl"]
