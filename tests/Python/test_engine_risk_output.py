"""Risk output of PredictiveAnalyticsEngine and PatternAnalyzer (PR-81: AR-43, AR-96, AR-105).

The engine is built with __new__ (the test_coverage_gaps.py pattern), so __init__ and its
model loading do not run; the failure-pattern rows build their own PatternAnalyzer.
"""

import logging
import os
import sys
from unittest.mock import MagicMock

import pandas as pd
import pytest

SRC_DIR = os.path.abspath(os.path.join(os.path.dirname(__file__), "../../src"))
if SRC_DIR not in sys.path:
    sys.path.insert(0, SRC_DIR)

from Python.analysis.pattern_analyzer import PatternAnalyzer  # noqa: E402
from Python.predictive.predictive_analytics_engine import PredictiveAnalyticsEngine  # noqa: E402


def _bare_engine():
    """A PredictiveAnalyticsEngine whose __init__ did not run; only a mock logger is set."""
    engine = PredictiveAnalyticsEngine.__new__(PredictiveAnalyticsEngine)
    engine.logger = MagicMock()
    return engine


def _confidence(healthy_probability, failure_probability, anomaly=None):
    if anomaly is None:
        anomaly = {"is_anomaly": True, "anomaly_score": -0.5}
    return _bare_engine()._calculate_confidence(
        {"prediction": {"healthy_probability": healthy_probability}},
        {"prediction": {"failure_probability": failure_probability}},
        anomaly,
    )


def test_confidence_distinguishes_certain_from_coin_flip():
    assert _confidence(1.0, 0.0) == pytest.approx(1.0)
    assert _confidence(0.5, 0.5) == pytest.approx(0.0)
    # The anomaly argument is not read: an empty dict gives the same value.
    assert _confidence(1.0, 0.0, anomaly={}) == pytest.approx(1.0)


def test_confidence_averages_health_and_failure_certainty():
    assert _confidence(1.0, 0.5) == pytest.approx(0.5)
    assert _confidence(0.5, 0.0) == pytest.approx(0.5)


def test_confidence_clamped_to_one():
    assert _confidence(1.5, 1.5) == pytest.approx(1.0)


@pytest.mark.parametrize("score, impact", [(-0.8, 0.8), (0.6, 0.6)], ids=["negative-score", "positive-score"])
def test_anomaly_risk_factor_impact_is_positive(score, impact):
    factors = _bare_engine()._identify_risk_factors(
        {"feature_impacts": {"x": 0.35}},
        {"feature_impacts": {}},
        {"is_anomaly": True, "anomaly_score": score},
    )
    assert factors[0] == {"factor": "Anomalous Behavior", "impact": pytest.approx(impact), "category": "Anomaly"}
    assert [f["factor"] for f in factors] == ["Anomalous Behavior", "x"]


def _no_failure_columns_frame():
    return pd.DataFrame({
        "timestamp": pd.date_range("2026-01-01", periods=5, freq="h"),
        "cpu_usage": [10, 20, 30, 40, 50],
    })


def test_failure_patterns_have_no_placeholder_recommendation():
    logging.disable(logging.CRITICAL)
    try:
        result = PatternAnalyzer({}).analyze_failure_patterns(_no_failure_columns_frame())
    finally:
        logging.disable(logging.NOTSET)
    assert "average_downtime" in result["impact_analysis"], "expected the normal path, not the except branch"
    assert result["recommendations"] == []


@pytest.mark.parametrize(
    "producer",
    ["identify_common_failure_causes", "identify_failure_precursors", "analyze_failure_impact"],
    ids=["common-causes", "precursors", "impact"],
)
def test_failure_patterns_keep_specific_recommendations(producer):
    specific = {"action": f"Specific action from {producer}.", "priority": 0.7, "details": "d"}
    analyzer = PatternAnalyzer({})
    real = getattr(analyzer, producer)

    def with_specific(data):
        result = dict(real(data))
        result["recommendations"] = [specific]
        return result

    setattr(analyzer, producer, with_specific)
    logging.disable(logging.CRITICAL)
    try:
        result = analyzer.analyze_failure_patterns(_no_failure_columns_frame())
    finally:
        logging.disable(logging.NOTSET)
    assert result["recommendations"] == [specific]


def _rec(action, details, priority=0.7):
    return {"action": action, "details": details, "priority": priority}


def test_pattern_recommendations_deduplicated():
    rec = _rec("Scale up", "CPU saturated")
    patterns = {"performance": {"recommendations": [dict(rec)],
                                "resource_usage": {"recommendations": [dict(rec)]}}}
    recs = _bare_engine()._get_pattern_recommendations(patterns)
    assert recs == [{"category": "Pattern", "action": "Scale up", "priority": 0.7, "details": "CPU saturated"}]


@pytest.mark.parametrize(
    "first, second",
    [
        (_rec("Scale up", "CPU saturated"), _rec("Scale up", "Memory saturated")),
        (_rec("Scale up", "CPU saturated"), _rec("Scale out", "CPU saturated")),
    ],
    ids=["same-action", "same-details"],
)
def test_pattern_recommendations_keep_distinct_pairs(first, second):
    patterns = {"performance": {"recommendations": [first],
                                "resource_usage": {"recommendations": [second]}}}
    recs = _bare_engine()._get_pattern_recommendations(patterns)
    assert len(recs) == 2
    assert {(r["action"], r["details"]) for r in recs} == {
        (first["action"], first["details"]), (second["action"], second["details"])}


def test_pattern_recommendations_dedupe_keeps_first():
    # The first copy has the lower priority, so keeping the first differs from keeping the highest.
    patterns = {"performance": {"recommendations": [_rec("Scale up", "CPU saturated", 0.4)],
                                "resource_usage": {"recommendations": [_rec("Scale up", "CPU saturated", 0.9)]}}}
    recs = _bare_engine()._get_pattern_recommendations(patterns)
    assert len(recs) == 1
    assert recs[0]["priority"] == 0.4


def test_pattern_recommendations_dedupe_preserves_order():
    a, b, c = _rec("Scale up", "CPU saturated"), _rec("Add disk", "Disk full"), _rec("Restart service", "Hung")
    patterns = {"performance": {"recommendations": [dict(a), dict(b), dict(a), dict(c)]}}
    recs = _bare_engine()._get_pattern_recommendations(patterns)
    assert [r["action"] for r in recs] == ["Scale up", "Add disk", "Restart service"]
