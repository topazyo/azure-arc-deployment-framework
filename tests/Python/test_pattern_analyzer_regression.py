import logging
import warnings

import numpy as np
import pandas as pd
import pytest
from Python.analysis.pattern_analyzer import PatternAnalyzer


def test_pattern_analyzer_import_and_analyze_clusters():
    pa = PatternAnalyzer(config={"behavioral_features": ["f1", "f2"]})

    features = np.array([[1.0, 2.0], [3.0, 4.0]])
    labels = np.array([0, 0])
    feature_names = ["f1", "f2"]

    summary = pa.analyze_clusters(features, labels, feature_names)

    assert "cluster_0" in summary
    assert summary["cluster_0"]["size"] == 2
    assert "center_features" in summary["cluster_0"]
    assert "variance_features" in summary["cluster_0"]


def test_prepare_behavioral_features_returns_empty_when_missing_config():
    df = pd.DataFrame({"foo": [1, 2]})
    pa = PatternAnalyzer(config={})

    features, names = pa.prepare_behavioral_features(df)

    assert features.shape == (0, 0)
    assert names == []


# PR-80: timestamp coercion, failure reporting, label-0 failures and exact frequencies.

CPU_HOT = {"bottleneck_rules": [{"name": "cpu_hot", "conditions": [
    {"metric": "cpu_usage", "operator": ">", "threshold": 0.9}]}]}
T0 = pd.Timestamp("2024-01-01T00:00:00")
FAILURE_TEXT_ERROR = "invalid literal for int() with base 10: 'yes'"
TEXT_AGAINST_NUMBER_ERROR = "'>' not supported between instances of 'str' and 'float'"


def _bottlenecks(rows):
    return PatternAnalyzer(config=CPU_HOT).identify_bottlenecks(pd.DataFrame(rows))


def _precursor_rows(as_strings=False):
    times = [T0, T0 + pd.Timedelta(minutes=20), T0 + pd.Timedelta(minutes=40)]
    if as_strings:
        times = [t.isoformat() for t in times]
    return {"timestamp": times, "cpu_usage": [0.1, 0.1, 0.9], "failure_occurred": [0, 0, 1]}


def _junk_row_frame(junk="not-a-time", as_strings=True):
    times = [T0, T0 + pd.Timedelta(minutes=20), junk, T0 + pd.Timedelta(minutes=40)]
    if as_strings:
        times = [t.isoformat() if isinstance(t, pd.Timestamp) else t for t in times]
    return pd.DataFrame({
        "timestamp": times,
        "cpu_usage": [0.1, 0.1, 5.0, 0.9],
        "failure_occurred": [0, 0, 0, 1],
    })


def test_identify_bottlenecks_accepts_iso_string_timestamps():
    result = _bottlenecks([{"timestamp": "2024-01-01T00:00:00", "cpu_usage": 0.99}])

    assert [b["type"] for b in result["detected_bottlenecks"]] == ["cpu_hot"]


def test_failure_precursors_found_when_failure_at_label_zero():
    # Index labels [1, 2, 0]: the row labelled 0 is the latest row and the only failure.
    df = pd.DataFrame(_precursor_rows(), index=[1, 2, 0])
    pa = PatternAnalyzer(config={"precursor_window": "1h"})

    result = pa.identify_failure_precursors(df)

    assert [p["metric"] for p in result["precursors"]] == ["cpu_usage"]


@pytest.mark.parametrize("count_a,count_b,missing", [(57, 43, 0), (3, 7, 0), (57, 43, 1)],
                         ids=["57-43", "3-7", "57-43-nan"])
def test_common_failure_causes_frequency_exact(count_a, count_b, missing):
    df = pd.DataFrame({"error_type": ["A"] * count_a + ["B"] * count_b + [None] * missing})

    result = PatternAnalyzer(config={}).identify_common_failure_causes(df)

    counted = {c["cause"]: (c["frequency"], c["percentage"]) for c in result["common_causes"]}
    total = count_a + count_b  # missing values are not counted
    assert counted == {"A": (count_a, round(count_a / total * 100, 2)),
                       "B": (count_b, round(count_b / total * 100, 2))}


@pytest.mark.parametrize("junk,as_strings", [("not-a-time", True), (1704067200, True),
                                              ("01/02/2024 00:00", True), (pd.NaT, False)],
                         ids=["junk-string", "int-epoch", "us-format", "dt64-nat"])
def test_failure_precursors_drop_rows_with_unparseable_timestamp(junk, as_strings):
    pa = PatternAnalyzer(config={"precursor_window": "1h"})

    result = pa.identify_failure_precursors(_junk_row_frame(junk, as_strings))

    assert "error" not in result
    assert [p["metric"] for p in result["precursors"]] == ["cpu_usage"]
    # The junk row's cpu_usage 5.0 is not in the overall mean: (0.1 + 0.1 + 0.9) / 3.
    assert result["precursors"][0]["overall_average"] == 0.37


@pytest.mark.parametrize("timestamp", ["2024-01-01T02:00:00+02:00", pd.Timestamp("2024-01-01T00:00:00"),
                                       pd.Timestamp("2024-01-01T02:00:00+02:00")],
                         ids=["offset-string", "naive-datetime64", "tz-aware-datetime64"])
def test_bottleneck_example_timestamp_is_utc_iso(timestamp):
    result = _bottlenecks([{"timestamp": timestamp, "cpu_usage": 0.99}])

    assert result["detected_bottlenecks"][0]["example_timestamp"] == "2024-01-01T00:00:00+00:00"


def test_failure_precursors_warn_when_rows_are_dropped(caplog):
    pa = PatternAnalyzer(config={"precursor_window": "1h"})

    with caplog.at_level(logging.WARNING, logger="PatternAnalyzer"):
        pa.identify_failure_precursors(_junk_row_frame())

    messages = [r.getMessage() for r in caplog.records
                if r.name == "PatternAnalyzer" and r.levelno == logging.WARNING]
    assert any("Dropped 1 row" in m for m in messages), messages


def test_identify_bottlenecks_without_timestamp_column():
    result = _bottlenecks([{"cpu_usage": 0.99}])

    assert "error" not in result
    assert result["detected_bottlenecks"] == [{
        "type": "cpu_hot", "description": "Bottleneck 'cpu_hot' conditions met.",
        "occurrences": 1, "example_timestamp": None}]


def test_failure_precursors_accept_iso_string_timestamps():
    pa = PatternAnalyzer(config={"precursor_window": "1h"})

    result = pa.identify_failure_precursors(pd.DataFrame(_precursor_rows(as_strings=True)))

    assert [p["metric"] for p in result["precursors"]] == ["cpu_usage"]


def test_failure_precursors_report_error_on_failure():
    rows = _precursor_rows()
    rows["failure_occurred"] = ["yes", "no", "yes"]
    pa = PatternAnalyzer(config={"precursor_window": "1h"})

    result = pa.identify_failure_precursors(pd.DataFrame(rows))

    assert result["precursors"] == []
    assert result["recommendations"] == []
    assert result["error"] == FAILURE_TEXT_ERROR


@pytest.mark.parametrize("second_rule", [False, True], ids=["single-rule", "second-rule-fails"])
def test_identify_bottlenecks_reports_error_on_failure(second_rule):
    if second_rule:
        # The first rule matches before the second rule's str-vs-float comparison raises.
        config = {"bottleneck_rules": CPU_HOT["bottleneck_rules"] + [{"name": "state_rule", "conditions": [
            {"metric": "state", "operator": ">", "threshold": 0.5}]}]}
        row = {"timestamp": "2024-01-01T00:00:00", "cpu_usage": 0.99, "state": "high"}
    else:
        config = CPU_HOT
        row = {"timestamp": "2024-01-01T00:00:00", "cpu_usage": "high"}

    result = PatternAnalyzer(config=config).identify_bottlenecks(pd.DataFrame([row]))

    assert result["detected_bottlenecks"] == []
    assert result["recommendations"] == []
    assert result["error"] == TEXT_AGAINST_NUMBER_ERROR


def test_performance_patterns_carry_bottleneck_error():
    df = pd.DataFrame([{"timestamp": "2024-01-01T00:00:00", "cpu_usage": "high"}])

    result = PatternAnalyzer(config=CPU_HOT).analyze_performance_patterns(df)

    assert result["bottlenecks"]["error"] == TEXT_AGAINST_NUMBER_ERROR


def test_failure_precursors_all_timestamps_invalid(caplog):
    df = pd.DataFrame({"timestamp": ["x", "y", "z"], "cpu_usage": [0.1, 0.1, 0.9],
                       "failure_occurred": [0, 0, 1]})
    pa = PatternAnalyzer(config={"precursor_window": "1h"})

    with caplog.at_level(logging.WARNING, logger="PatternAnalyzer"):
        result = pa.identify_failure_precursors(df)

    assert result == {"precursors": [], "recommendations": []}
    messages = [r.getMessage() for r in caplog.records if r.name == "PatternAnalyzer"]
    assert any("Dropped 3 row" in m for m in messages), messages


def test_bottlenecks_parse_mixed_iso_shapes():
    result = _bottlenecks([
        {"timestamp": "2024-01-01T00:00:00.500000", "cpu_usage": 0.5},
        {"timestamp": "2024-01-01 01:00:00", "cpu_usage": 0.99},
    ])

    assert result["detected_bottlenecks"][0]["example_timestamp"] == "2024-01-01T01:00:00+00:00"


def test_timestamp_coercion_leaves_caller_frame_unchanged():
    df = pd.DataFrame({"timestamp": ["2024-01-01T00:00:00", "not-a-time"],
                       "cpu_usage": [0.99, 0.5], "failure_occurred": [0, 1]})
    before = df.copy(deep=True)
    pa = PatternAnalyzer(config=dict(CPU_HOT, precursor_window="1h"))

    pa.identify_bottlenecks(df)
    pa.identify_failure_precursors(df)

    pd.testing.assert_frame_equal(df, before)


@pytest.mark.parametrize("method", ["bottlenecks", "precursors"])
def test_success_path_has_no_error_key(method):
    if method == "bottlenecks":
        result = _bottlenecks([{"timestamp": "2024-01-01T00:00:00", "cpu_usage": 0.99}])
        assert result["detected_bottlenecks"]
    else:
        pa = PatternAnalyzer(config={"precursor_window": "1h"})
        result = pa.identify_failure_precursors(pd.DataFrame(_precursor_rows(as_strings=True)))
        assert result["precursors"]

    assert "error" not in result


@pytest.mark.parametrize("timestamps,cpu,occurrences,example", [
    ([None, "2024-01-01T00:00:00"], [0.99, 0.95], 2, "2024-01-01T00:00:00+00:00"),
    (["not-a-time"], [0.99], 1, None),
    ([1704067200], [0.99], 1, None),
    (["01/02/2024 00:00"], [0.99], 1, None),
    ([pd.NaT, T0], [0.99, 0.95], 2, "2024-01-01T00:00:00+00:00"),
    (["2024-01-01T00:00:00", "2024-01-01T01:00:00"], [0.99, 0.95], 2, "2024-01-01T00:00:00+00:00"),
    # Frame order decides, not time order: the first row is the later one.
    (["2024-01-01T01:00:00", "2024-01-01T00:00:00"], [0.99, 0.95], 2, "2024-01-01T01:00:00+00:00"),
], ids=["nat-beside-valid", "only-nat", "int-epoch", "us-format", "dt64-nat-first", "two-valid-hits",
        "two-valid-hits-desc"])
def test_bottlenecks_count_rows_without_valid_timestamp(timestamps, cpu, occurrences, example):
    result = _bottlenecks({"timestamp": timestamps, "cpu_usage": cpu})

    assert "error" not in result
    hit = result["detected_bottlenecks"][0]
    assert (hit["occurrences"], hit["example_timestamp"]) == (occurrences, example)


# PR-119: precursor failures reach analyze_failure_patterns' result, and trend timestamps are ISO 8601 in UTC.


def test_failure_patterns_carry_the_precursor_error():
    rows = _precursor_rows()
    rows["failure_occurred"] = ["yes", "no", "yes"]

    result = PatternAnalyzer(config={"precursor_window": "1h"}).analyze_failure_patterns(pd.DataFrame(rows))

    assert result["precursors"] == []
    assert result["precursors_error"] == FAILURE_TEXT_ERROR


def test_failure_patterns_mask_the_precursor_error():
    rows = _precursor_rows()
    rows["failure_occurred"] = ["password=sample-value", "no", "yes"]

    result = PatternAnalyzer(config={"precursor_window": "1h"}).analyze_failure_patterns(pd.DataFrame(rows))

    assert result["precursors_error"].startswith("invalid literal for int() with base 10: ")
    assert "sample-value" not in result["precursors_error"]


def test_failure_patterns_carry_a_precursor_error_without_a_message(monkeypatch):
    pa = PatternAnalyzer(config={"precursor_window": "1h"})

    def fail(data, drop_invalid):
        raise ValueError

    monkeypatch.setattr(pa, "_coerce_timestamps", fail)

    result = pa.analyze_failure_patterns(pd.DataFrame(_precursor_rows()))

    assert result["precursors_error"] == ""


@pytest.mark.parametrize("columns,metrics", [
    (["timestamp", "cpu_usage", "failure_occurred"], ["cpu_usage"]), (["cpu_usage"], [])],
    ids=["precursor-found", "no-failure-columns"])
def test_failure_patterns_have_no_precursor_error_without_a_failure(columns, metrics):
    df = pd.DataFrame(_precursor_rows())[columns]

    result = PatternAnalyzer(config={"precursor_window": "1h"}).analyze_failure_patterns(df)

    assert [p["metric"] for p in result["precursors"]] == metrics
    assert "precursors_error" not in result


def test_default_precursor_window_is_one_hour_without_a_pandas_warning():
    times = [T0 - pd.Timedelta(minutes=90), T0 - pd.Timedelta(minutes=50), T0]
    df = pd.DataFrame({"timestamp": times, "cpu_usage": [0.9, 0.1, 0.5], "failure_occurred": [0, 0, 1]})

    with warnings.catch_warnings():
        warnings.simplefilter("error")
        result = PatternAnalyzer(config={}).identify_failure_precursors(df)

    assert [(p["metric"], p["average_before_failure"]) for p in result["precursors"]] == [("cpu_usage", 0.1)]


# One row per hour. Over the five rows the slope is 1800 per hour; r squared tells a missing middle row apart.
TREND_HOURS = [f"2024-01-01T0{hour}:00:00" for hour in range(5)]
TREND_VALUES = [0.0, 0.0, 0.0, 3600.0, 7200.0]


def _trends(timestamps, values=TREND_VALUES, dtype=object):
    pa = PatternAnalyzer(config={"performance_metrics": ["cpu_usage"], "trend_p_value_threshold": 1.0})
    df = pd.DataFrame({"timestamp": pd.Series(timestamps, dtype=dtype), "cpu_usage": values})
    return [(t["metric"], t["slope"], t["r_squared"]) for t in pa.analyze_performance_trends(df)["trends"]]


def _warnings(caplog):
    return [r.getMessage() for r in caplog.records if r.name == "PatternAnalyzer" and r.levelno == logging.WARNING]


@pytest.mark.parametrize("timestamps", [
    TREND_HOURS[:3] + [t.replace("T", " ") for t in TREND_HOURS[3:]],
    [TREND_HOURS[0] + ".000000"] + TREND_HOURS[1:],
    [TREND_HOURS[0] + "Z"] + TREND_HOURS[1:],
    [TREND_HOURS[0] + "Z", "2024-01-01T03:00:00+02:00"] + [t + "Z" for t in TREND_HOURS[2:]],
    ["2024-01-01"] + TREND_HOURS[1:],
    [pd.Timestamp(TREND_HOURS[0], tz="UTC")] + [pd.Timestamp(t) for t in TREND_HOURS[1:]],
], ids=["t-and-space", "fraction", "z-and-naive", "offsets", "date-only", "aware-and-naive-datetimes"])
def test_performance_trends_keep_each_iso_8601_shape(timestamps, caplog):
    with caplog.at_level(logging.WARNING, logger="PatternAnalyzer"):
        trends = _trends(timestamps)

    assert trends == [("cpu_usage", 0.5, 0.781)]
    assert _warnings(caplog) == []


@pytest.mark.parametrize("bad", ["not-a-time", None, pd.NaT], ids=["junk-string", "none", "nat"])
def test_performance_trends_leave_out_a_row_without_a_valid_timestamp(bad, caplog):
    timestamps = [TREND_HOURS[0], bad] + TREND_HOURS[2:]

    with caplog.at_level(logging.WARNING, logger="PatternAnalyzer"):
        trends = _trends(timestamps, [0.0, 1e6, 0.0, 3600.0, 7200.0])

    assert trends == [("cpu_usage", 0.4857, 0.751)]  # 15300 / 8.75 per hour: the 1e6 row is not in it
    assert _warnings(caplog) == ["Dropped 1 row(s) whose timestamp is missing or not ISO 8601."]


@pytest.mark.parametrize("timestamps,dtype", [
    ([1704067200 + 3600 * hour for hour in range(5)], object),
    ([1704067200 + 3600 * hour for hour in range(5)], "int64"),
    ([f"01/01/2024 0{hour}:00" for hour in range(5)], object),
    ([f"Mon, 01 Jan 2024 0{hour}:00:00 GMT" for hour in range(5)], object),
], ids=["epoch-seconds", "epoch-seconds-int64", "us-format", "rfc-2822"])
def test_performance_trends_need_iso_8601_timestamps(timestamps, dtype, caplog):
    with caplog.at_level(logging.WARNING, logger="PatternAnalyzer"):
        trends = _trends(timestamps, dtype=dtype)

    assert trends == []
    assert "Dropped 5 row(s) whose timestamp is missing or not ISO 8601." in _warnings(caplog)
