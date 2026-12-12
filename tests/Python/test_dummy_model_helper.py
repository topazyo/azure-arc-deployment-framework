"""The dummy-model helper trains on raw telemetry features (AR-38, PR-78).

tests/Python/helpers/setup_dummy_models_for_ps_integration.py builds the model directory that the
Pester real-engine rows and the trained_model_dir fixtures load. These rows pin that its models read
the serverDataInput fields a caller sends, that its health and failure models rank idle and saturated
telemetry in the right order, and that two builds in two processes with different hash seeds give the
same answers.
"""
import contextlib
import importlib.util
import io
import json
import os
import subprocess
import sys
from pathlib import Path

import numpy as np
import pytest

sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), '../../src')))

from Python.predictive.predictor import ArcPredictor  # noqa: E402

REPO_ROOT = Path(__file__).resolve().parents[2]
HELPER = REPO_ROOT / "tests" / "Python" / "helpers" / "setup_dummy_models_for_ps_integration.py"
CONFIG_PATH = REPO_ROOT / "src" / "config" / "ai_config.json"
SCHEMA_PATH = REPO_ROOT / "src" / "config" / "schemas" / "cli_contracts.schema.json"
MODEL_TYPES = ("health_prediction", "failure_prediction", "anomaly_detection")
SIGNALS = ("cpu_usage", "memory_usage", "error_count")

# cpu_usage and memory_usage are fractions in serverDataInput (cli_contracts.schema.json).
IDLE = {"server_name_id": "pr78", "cpu_usage": 0.05, "memory_usage": 0.10, "error_count": 0}
SATURATED = {"server_name_id": "pr78", "cpu_usage": 0.99, "memory_usage": 0.98, "error_count": 500}


def load_helper():
    spec = importlib.util.spec_from_file_location("pr78_dummy_models", HELPER)
    helper = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(helper)
    return helper


def shipped_features():
    return json.loads(CONFIG_PATH.read_text())["aiComponents"]["model_config"]["features"]


def server_data_properties():
    schema = json.loads(SCHEMA_PATH.read_text())
    return set(schema["$defs"]["serverDataInput"]["properties"])


def fresh_predictor(model_dir):
    ArcPredictor._model_cache.clear()
    return ArcPredictor(str(model_dir))


@pytest.fixture(scope="module")
def helper_models(tmp_path_factory):
    """One helper build from the shipped config, its prints kept off stdout."""
    folder = tmp_path_factory.mktemp("pr78") / "models"
    with contextlib.redirect_stdout(io.StringIO()):
        load_helper().create_dummy_models(str(folder), str(CONFIG_PATH))
    return folder


def test_helper_models_respond_to_telemetry(helper_models):
    predictor = fresh_predictor(helper_models)
    ordered = predictor.feature_info["health_prediction"]["ordered_features"]
    assert ordered and set(ordered) <= server_data_properties()
    idle = predictor.predict_health(IDLE)["prediction"]["healthy_probability"]
    saturated = predictor.predict_health(SATURATED)["prediction"]["healthy_probability"]
    assert idle != saturated
    assert idle > saturated


@pytest.mark.parametrize("model_type", MODEL_TYPES)
def test_helper_trains_on_configured_raw_features(helper_models, model_type):
    predictor = fresh_predictor(helper_models)
    ordered = predictor.feature_info[model_type]["ordered_features"]
    assert ordered == shipped_features()[model_type]["required_features"]
    assert set(ordered) <= server_data_properties()


def test_failure_model_responds_to_telemetry(helper_models):
    predictor = fresh_predictor(helper_models)
    idle = predictor.predict_failures(IDLE)["prediction"]["failure_probability"]
    saturated = predictor.predict_failures(SATURATED)["prediction"]["failure_probability"]
    assert saturated > idle


def test_training_frame_has_the_configured_columns():
    helper = load_helper()
    features = shipped_features()
    frame = helper.build_training_frame(features)
    expected = {name for cfg in features.values() for name in cfg["required_features"]}
    expected |= {"is_healthy", "will_fail"}
    assert len(frame) == 200
    assert set(frame.columns) == expected
    for target in ("is_healthy", "will_fail"):
        assert sorted(frame[target].unique()) == [0, 1]


@pytest.mark.parametrize("target,sign", [("is_healthy", -1), ("will_fail", 1)], ids=["is_healthy", "will_fail"])
@pytest.mark.parametrize("signal", SIGNALS)
def test_targets_follow_each_signal(target, sign, signal):
    frame = load_helper().build_training_frame(shipped_features())
    correlation = np.corrcoef(frame[signal], frame[target])[0, 1]
    assert sign * correlation > 0.2


def test_targets_carry_noise():
    """Some healthy row has a higher signal sum than some unhealthy row: the label is not a pure threshold."""
    helper = load_helper()
    frame = helper.build_training_frame(shipped_features())
    load = sum(frame[s] / helper.SIGNAL_RANGES[s][1] for s in SIGNALS)
    assert load[frame["is_healthy"] == 1].max() > load[frame["is_healthy"] == 0].min()


def test_training_frame_fits_server_data_bounds():
    schema = json.loads(SCHEMA_PATH.read_text())["$defs"]["serverDataInput"]["properties"]
    frame = load_helper().build_training_frame(shipped_features())
    checked = 0
    for name, prop in schema.items():
        if name not in frame.columns:
            continue
        checked += 1
        if "minimum" in prop:
            assert frame[name].min() >= prop["minimum"], name
        if "maximum" in prop:
            assert frame[name].max() <= prop["maximum"], name
    assert checked == 12


def test_training_frame_refuses_a_single_class():
    with pytest.raises(ValueError, match="one class"):
        load_helper().build_training_frame(shipped_features(), num_rows=1)


def test_training_frame_refuses_a_feature_named_like_a_target():
    features = shipped_features()
    features["anomaly_detection"]["required_features"].append("is_healthy")
    with pytest.raises(ValueError, match="also target columns"):
        load_helper().build_training_frame(features)


def test_helper_leaves_numpy_global_state_alone(tmp_path):
    saved = np.random.get_state()
    try:
        # One draw leaves the generator in a state no np.random.seed() call produces, so a helper that
        # seeds the global state changes it even when an earlier call seeded it the same way.
        np.random.random()
        before = np.random.get_state()
        with contextlib.redirect_stdout(io.StringIO()):
            load_helper().create_dummy_models(str(tmp_path / "models"), str(CONFIG_PATH))
        after = np.random.get_state()
    finally:
        np.random.set_state(saved)
    assert before[0] == after[0] and before[2:] == after[2:]
    assert np.array_equal(before[1], after[1])


def test_helper_reads_the_config_it_is_given(tmp_path):
    config = json.loads(CONFIG_PATH.read_text())
    model_config = config["aiComponents"]["model_config"]
    del config["aiComponents"]["feature_engineering"]
    # memory_usage is listed by no model (the targets still read it); custom_metric has no listed range.
    model_config["features"]["health_prediction"]["required_features"] = ["error_count", "cpu_usage"]
    model_config["features"]["health_prediction"]["target_column"] = "healthy_flag"
    model_config["features"]["failure_prediction"]["target_column"] = "fails_soon"
    model_config["features"]["anomaly_detection"]["required_features"] = ["disk_usage", "custom_metric"]
    custom = tmp_path / "ai_config.json"
    custom.write_text(json.dumps(config))
    folder = tmp_path / "models"
    with contextlib.redirect_stdout(io.StringIO()):
        load_helper().create_dummy_models(str(folder), str(custom))
    predictor = fresh_predictor(folder)
    assert predictor.feature_info["health_prediction"]["ordered_features"] == ["error_count", "cpu_usage"]
    assert predictor.feature_info["anomaly_detection"]["ordered_features"] == ["disk_usage", "custom_metric"]
    assert set(predictor.models) == set(MODEL_TYPES)


def run_helper_cli(out_dir, hash_seed):
    env = dict(os.environ, PYTHONHASHSEED=str(hash_seed), PYTHONDONTWRITEBYTECODE="1")
    return subprocess.run([sys.executable, str(HELPER), str(out_dir), str(CONFIG_PATH)],
                          capture_output=True, text=True, env=env, timeout=300)


def test_helper_cli_gives_the_same_answers_in_two_processes(tmp_path):
    answers = []
    for hash_seed in (1, 2):
        folder = tmp_path / f"seed{hash_seed}"
        result = run_helper_cli(folder, hash_seed)
        assert result.returncode == 0, result.stderr[-2000:]
        predictor = fresh_predictor(folder)
        answers.append((
            {t: predictor.feature_info[t]["ordered_features"] for t in MODEL_TYPES},
            predictor.predict_health(SATURATED)["prediction"]["healthy_probability"],
            predictor.predict_failures(IDLE)["prediction"]["failure_probability"],
            predictor.detect_anomalies(SATURATED)["anomaly_score"],
        ))
    assert answers[0] == answers[1]
