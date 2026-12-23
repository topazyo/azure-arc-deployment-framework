"""AR-41 / AR-94: the ai_config schema types and range-checks AGENTS.md section 6 keys, as the classes name them.

Most rows set one value in a copy of the shipped config and compare the whole list of schema errors, as
(path, failing keyword), so a row fails when another keyword does the refusing.
"""

from __future__ import annotations

import copy
import json
import sys
from io import StringIO
from pathlib import Path

import pytest
from jsonschema.validators import validator_for

REPO_ROOT = Path(__file__).resolve().parents[2]
SRC_DIR = REPO_ROOT / "src"
if str(SRC_DIR) not in sys.path:
    sys.path.insert(0, str(SRC_DIR))

import Python.common.resilience as resilience  # noqa: E402

CONFIG_PATH = SRC_DIR / "config" / "ai_config.json"
SCHEMA_PATH = SRC_DIR / "config" / "schemas" / "ai_config.schema.json"
MODELS = ("health_prediction", "anomaly_detection", "failure_prediction")

# The seven values the shipped schema accepted before this change.
AUDITED = [
    ("pattern_analyzer_config.bottleneck_rules", "garbage", "type"),
    ("pattern_analyzer_config.precursor_window", 12345, "type"),
    ("remediation_learner_config.success_pattern_threshold", 5, "maximum"),
    ("remediation_learner_config.success_pattern_min_attempts", -3, "minimum"),
    ("telemetry_processor.trend_p_value_threshold", "banana", "type"),
    ("model_config.test_split_ratio", 0.9, "maximum"),
    ("model_config.random_state", None, "type"),
]
REJECTED = AUDITED + [
    ("telemetry_processor.anomaly_detection_features", "cpu_usage", "type"),
    ("telemetry_processor.anomaly_detection_features", [], "minItems"),
    ("telemetry_processor.anomaly_threshold_percentile", "95", "type"),
    ("telemetry_processor.anomaly_threshold_percentile", 100.1, "maximum"),
    ("telemetry_processor.anomaly_threshold_percentile", -0.1, "minimum"),
    ("telemetry_processor.trend_p_value_threshold", 0.051, "maximum"),
    ("telemetry_processor.trend_p_value_threshold", -0.01, "minimum"),
    ("telemetry_processor.correlation_threshold", "0.8", "type"),
    ("telemetry_processor.correlation_threshold", 1.01, "maximum"),
    ("telemetry_processor.correlation_threshold", -0.01, "minimum"),
    ("pattern_analyzer_config.behavioral_features", "cpu_usage", "type"),
    ("pattern_analyzer_config.precursor_window", "banana", "pattern"),
    ("rca_estimator_config.rules", [], "type"),
    ("rca_estimator_config.rules", {}, "minProperties"),
    ("rca_estimator_config.default_confidence", "high", "type"),
    ("rca_estimator_config.default_confidence", 1.01, "maximum"),
    ("rca_estimator_config.default_confidence", -0.01, "minimum"),
    ("feature_engineering.numerical_nan_fill_strategy", "drop", "anyOf"),
    ("feature_engineering.numerical_nan_fill_strategy", None, "anyOf"),
    ("feature_engineering.feature_selection_score_func", "chi2", "enum"),
    ("model_config.test_split_ratio", "0.2", "type"),
    ("model_config.test_split_ratio", 0, "exclusiveMinimum"),
    ("model_config.test_split_ratio", 0.51, "maximum"),
    ("model_config.random_state", 4.5, "type"),
    ("model_config.random_state", -1, "minimum"),
    ("model_config.random_state", 4294967296, "maximum"),
    ("remediation_learner_config.success_pattern_threshold", "0.8", "type"),
    ("remediation_learner_config.success_pattern_threshold", 0.49, "minimum"),
    ("remediation_learner_config.success_pattern_threshold", 1.01, "maximum"),
    ("remediation_learner_config.success_pattern_min_attempts", 3.5, "type"),
    ("remediation_learner_config.success_pattern_min_attempts", 2, "minimum"),
] + [(f"model_config.features.{model}.missing_strategy", "drop", "enum") for model in MODELS]
REJECTED_ITEMS = [
    ("telemetry_processor.anomaly_detection_features", ["cpu_usage", 1], 1),
    ("pattern_analyzer_config.behavioral_features", ["cpu_usage", 1], 1),
    ("pattern_analyzer_config.bottleneck_rules", [{}, "garbage"], 1),
    ("rca_estimator_config.rules", {"cpu": "CPU Overload"}, "cpu"),
]
ACCEPTED = [
    ("telemetry_processor.anomaly_detection_features", ["cpu_usage"]),
    ("telemetry_processor.anomaly_threshold_percentile", 0),
    ("telemetry_processor.anomaly_threshold_percentile", 100),
    ("telemetry_processor.trend_p_value_threshold", 0.05),
    ("telemetry_processor.trend_p_value_threshold", 0),
    ("telemetry_processor.correlation_threshold", 1.0),
    ("telemetry_processor.correlation_threshold", 0),
    ("pattern_analyzer_config.behavioral_features", ["cpu_usage"]),
    ("pattern_analyzer_config.behavioral_features", []),
    ("pattern_analyzer_config.precursor_window", "1H"),
    ("pattern_analyzer_config.precursor_window", "1 days 02:00:00"),
    ("pattern_analyzer_config.bottleneck_rules", []),
    ("pattern_analyzer_config.bottleneck_rules", [{"name": "HighCpu", "conditions": []}]),
    ("rca_estimator_config.rules", {"cpu": {"cause": "CPU Overload"}}),
    ("rca_estimator_config.default_confidence", 0),
    ("rca_estimator_config.default_confidence", 1.0),
    ("feature_engineering.numerical_nan_fill_strategy", "mean"),
    ("feature_engineering.numerical_nan_fill_strategy", "median"),
    ("feature_engineering.numerical_nan_fill_strategy", "zero"),
    ("feature_engineering.numerical_nan_fill_strategy", -1.5),
    ("feature_engineering.feature_selection_score_func", "f_classif"),
    ("feature_engineering.feature_selection_score_func", "f_regression"),
    ("model_config.test_split_ratio", 0.5),
    ("model_config.test_split_ratio", 0.01),
    ("model_config.random_state", 0),
    ("model_config.random_state", 4294967295),
    ("remediation_learner_config.success_pattern_threshold", 0.5),
    ("remediation_learner_config.success_pattern_threshold", 1.0),
    ("remediation_learner_config.success_pattern_min_attempts", 3),
    ("model_config.features.extra_model", {"required_features": ["cpu_usage"]}),
] + [("model_config.features.anomaly_detection.missing_strategy", s) for s in ("mean", "median", "zero", "dropna")]


def shipped() -> dict:
    return json.loads(CONFIG_PATH.read_text(encoding="utf-8"))


def with_value(path: str, value) -> dict:
    config = copy.deepcopy(shipped())
    *parents, key = path.split(".")
    node = config["aiComponents"]
    for parent in parents:
        node = node.setdefault(parent, {})
    node[key] = value
    return config


def errors(config: dict) -> list[tuple[str, str]]:
    schema = json.loads(SCHEMA_PATH.read_text(encoding="utf-8"))
    validator = validator_for(schema)(schema)
    return sorted((".".join(map(str, e.absolute_path)), e.validator) for e in validator.iter_errors(config))


def ids(rows) -> list[str]:
    return [f"{row[0].removeprefix('model_config.features.')}={json.dumps(row[1])}" for row in rows]


def test_shipped_config_validates():
    assert errors(shipped()) == []


@pytest.mark.parametrize("path, value, keyword", REJECTED, ids=ids(REJECTED))
def test_schema_rejects_bad_values(path, value, keyword):
    assert errors(with_value(path, value)) == [(f"aiComponents.{path}", keyword)]


@pytest.mark.parametrize("path, value, item", REJECTED_ITEMS, ids=ids(REJECTED_ITEMS))
def test_schema_rejects_bad_items(path, value, item):
    assert errors(with_value(path, value)) == [(f"aiComponents.{path}.{item}", "type")]


@pytest.mark.parametrize("path, value", ACCEPTED, ids=ids(ACCEPTED))
def test_schema_accepts_supported_values(path, value):
    assert errors(with_value(path, value)) == []


@pytest.mark.parametrize("section", ["telemetry_processor", "rca_estimator_config"])
def test_schema_rejects_section_that_is_not_an_object(section):
    assert errors(with_value(section, [])) == [(f"aiComponents.{section}", "type")]


@pytest.mark.parametrize("model, key", [
    *((model, "missing_strategy") for model in MODELS),
    ("health_prediction", "target_column"),
    ("failure_prediction", "target_column"),
])
def test_schema_requires_per_model_key(model, key):
    config = shipped()
    del config["aiComponents"]["model_config"]["features"][model][key]
    assert errors(config) == [(f"aiComponents.model_config.features.{model}", "required")]


@pytest.mark.parametrize("model", MODELS)
def test_schema_still_requires_required_features(model):
    config = shipped()
    del config["aiComponents"]["model_config"]["features"][model]["required_features"]
    assert errors(config) == [(f"aiComponents.model_config.features.{model}", "required")]


@pytest.mark.parametrize("path, value", [
    ("feature_engineering.rolling_window", 0),
    ("model_config.test_split_ratio", 0.9),
])
def test_validate_config_exits_config_error(monkeypatch, path, value):
    """The engine's validator, on its default schema path, stops with CONFIG_ERROR."""
    buffer = StringIO()
    real = resilience.emit_error
    monkeypatch.setattr(resilience, "emit_error", lambda *a, **k: real(*a, **{**k, "file": buffer}))
    with pytest.raises(SystemExit) as exc:
        resilience.validate_config(with_value(path, value))
    assert exc.value.code == resilience.ExitCode.CONFIG_ERROR
    assert "failed schema validation" in json.loads(buffer.getvalue())["message"]
