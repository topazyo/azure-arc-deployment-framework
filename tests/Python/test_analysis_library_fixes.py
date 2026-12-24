"""TelemetryProcessor and RootCauseAnalyzer: timestamps, trend units, zero time spans, metric names and logging (PR-85).

Every timestamp is fixed, so no expected value depends on the clock.
"""
import logging

import numpy as np
import pandas as pd
import pytest

from Python.analysis.RootCauseAnalyzer import RootCauseAnalyzer, SimpleRCAEstimator
from Python.analysis.telemetry_processor import TelemetryProcessor
from Python.common import logging_config

LATEST = pd.Timestamp('2026-01-01T12:00:00Z')


def _hour_of_cpu(start, end):
    """61 rows, one a minute, ending at LATEST, with cpu_usage going from start to end."""
    return pd.DataFrame({
        'timestamp': pd.date_range(end=LATEST, periods=61, freq='min'),
        'cpu_usage': np.linspace(start, end, 61),
    })


# --- timestamps and trend windows (AR-45)

@pytest.mark.parametrize('stamps, expected', [
    pytest.param(['2026-01-01T12:00:00Z', '2026-01-01T13:30:00+02:00'],
                 [('2026-01-01T11:30:00Z', 2.0), ('2026-01-01T12:00:00Z', 1.0)], id='mixed-offsets'),
    pytest.param(['2026-01-01T12:00:00', '2026-01-01T13:30:00'],
                 [('2026-01-01T12:00:00Z', 1.0), ('2026-01-01T13:30:00Z', 2.0)], id='naive'),
])
def test_prepare_data_reads_timestamps_as_utc(stamps, expected):
    frame = TelemetryProcessor({})._prepare_data({'timestamp': stamps, 'cpu_usage': [1.0, 2.0]})
    assert str(frame['timestamp'].dt.tz) == 'UTC'
    assert list(zip(frame['timestamp'], frame['cpu_usage'])) == [(pd.Timestamp(t), cpu) for t, cpu in expected]


def test_analyze_trends_handles_utc_z_timestamps():
    frame = _hour_of_cpu(10, 90)
    frame['timestamp'] = frame['timestamp'].dt.strftime('%Y-%m-%dT%H:%M:%SZ')
    trends = TelemetryProcessor({}).process_telemetry(frame.to_dict('records'))['trends']
    for period in ('short_term', 'long_term'):
        assert trends[period]['cpu_usage']['slope'] == pytest.approx(80.0), period
        assert trends[period]['cpu_usage']['direction'] == 'increasing', period


def test_trend_windows_end_at_the_latest_row(monkeypatch):
    minutes_back = [2880, 1440, 1439, 90, 60, 30, 0]
    frame = pd.DataFrame({'timestamp': [LATEST - pd.Timedelta(minutes=m) for m in minutes_back],
                          'minutes_back': minutes_back})
    processor = TelemetryProcessor({})
    monkeypatch.setattr(processor, '_calculate_period_trends', lambda period: period['minutes_back'].tolist())
    trends = processor._analyze_trends(frame)
    assert trends['short_term'] == [30, 0]
    assert trends['long_term'] == [1439, 90, 60, 30, 0]


@pytest.mark.parametrize('change_per_hour, direction', [
    pytest.param(80.0, 'increasing', id='rising'),
    pytest.param(-80.0, 'decreasing', id='falling'),
    pytest.param(0.06, 'increasing', id='just-above'),
    pytest.param(0.04, 'stable', id='just-below'),
])
def test_trend_direction_increasing_for_hourly_ramp(change_per_hour, direction):
    # The default trend_slope_threshold is 0.05.
    frame = _hour_of_cpu(90, 90 + change_per_hour)
    trend = TelemetryProcessor({})._calculate_period_trends(frame)['cpu_usage']
    assert trend['slope'] == pytest.approx(change_per_hour)
    assert trend['direction'] == direction


# --- rows that span no time (AR-100)

def test_derived_features_survive_identical_timestamps():
    rows = [{'timestamp': '2026-01-01T12:00:00Z', 'cpu_usage': cpu, 'memory_usage': memory, 'request_count': 5}
            for cpu, memory in ((10.0, 20.0), (20.0, 30.0), (30.0, 40.0))]
    result = TelemetryProcessor({}).process_telemetry(rows)
    derived = result['features']['derived']
    assert set(derived) == {'error_rate', 'cpu_to_memory_ratio', 'resource_utilization_ratio', 'cpu_usage_volatility',
                            'memory_usage_trend_slope', 'requests_per_minute'}
    assert derived['memory_usage_trend_slope'] == 0.0
    assert derived['requests_per_minute'] is None
    assert derived['cpu_usage_volatility'] == pytest.approx(10.0)
    assert 'requests_per_minute' not in result['flattened_features']


@pytest.mark.parametrize('seconds, memory, slope_per_second', [
    pytest.param([0, 60], [10.0, 40.0], 0.5, id='two-stamps'),
    pytest.param([0, 0, 60], [1.0, 2.0, np.nan], 0.0, id='stamp-of-a-row-without-memory'),
])
def test_memory_slope_needs_two_distinct_timestamps(seconds, memory, slope_per_second):
    frame = pd.DataFrame({'timestamp': [LATEST + pd.Timedelta(seconds=s) for s in seconds], 'memory_usage': memory})
    slope = TelemetryProcessor({})._calculate_memory_usage_trend(frame, 'memory_usage')
    assert slope == pytest.approx(slope_per_second)


@pytest.mark.parametrize('columns, expected', [
    pytest.param({'seconds': [0, 0], 'request_count': [4, 5]}, None, id='same-stamp'),
    pytest.param({'seconds': [0, 0], 'request_count': [0, 0]}, None, id='same-stamp-no-requests'),
    pytest.param({'seconds': [0], 'request_count': [5]}, None, id='one-row'),
    pytest.param({'seconds': [0, 60, 120], 'request_count': [3, 3, 3]}, 4.5, id='two-minutes'),
    pytest.param({'seconds': [0, 0]}, 0.0, id='same-stamp-no-request-column'),
])
def test_requests_per_minute(columns, expected):
    frame = pd.DataFrame(columns)
    frame['timestamp'] = LATEST + pd.to_timedelta(frame.pop('seconds'), unit='s')
    assert TelemetryProcessor({})._calculate_requests_per_minute(frame) == expected


# --- metric names in the root cause rules (AR-46)

def _first_cause(description, metrics):
    return SimpleRCAEstimator().predict_root_cause({'description': description, 'metrics': metrics})[0]['type']


def test_rca_default_cpu_rule_matches_cpu_usage():
    assert _first_cause('High CPU on server', {'cpu_usage': 0.98}) == 'CPU Overload'


def test_rca_default_memory_rule_matches_memory_usage():
    assert _first_cause('memory exhausted', {'memory_usage': 0.95}) == 'Memory Exhaustion'


@pytest.mark.parametrize('name, metrics, expected', [
    pytest.param('cpu_usage_avg', {'cpu_usage': 0.9, 'cpu_usage_avg': 0.5}, 0.5, id='exact-wins'),
    pytest.param('cpu_usage_avg', {'cpu_usage': 0.9, 'cpu_usage_avg': 0.0}, 0.0, id='exact-zero-wins'),
    pytest.param('cpu_usage_avg', {'cpu_usage': 0.9, 'cpu_usage_avg': None}, 0.9, id='exact-none'),
    pytest.param('cpu_usage_avg', {'cpu_usage': 0.9}, 0.9, id='base-name'),
    pytest.param('cpu_avg_usage', {'cpu_usage': 0.9}, None, id='infix'),
    pytest.param('response_time_p95', {'response_time': 2000}, None, id='other-suffix'),
    pytest.param('cpu_usage_avg', {'memory_usage': 0.9}, None, id='absent'),
])
def test_metric_resolver(name, metrics, expected):
    assert SimpleRCAEstimator()._resolve_metric_value(metrics, name, None) == expected


# --- logging (AR-137)

@pytest.mark.parametrize('processor_class', [TelemetryProcessor, RootCauseAnalyzer])
def test_processors_do_not_configure_file_logging(processor_class, monkeypatch):
    calls = []
    monkeypatch.setattr(logging, 'basicConfig', lambda **kwargs: calls.append(kwargs))
    monkeypatch.setattr(logging_config, '_logging_configured', False)
    processor_class({})
    assert calls, 'get_logger should have configured logging'
    for call in calls:
        assert 'filename' not in call
        assert not any(isinstance(handler, logging.FileHandler) for handler in call['handlers'])


@pytest.mark.parametrize('processor_class', [TelemetryProcessor, RootCauseAnalyzer])
def test_processors_create_no_log_file(processor_class, monkeypatch, tmp_path):
    # basicConfig does nothing while the root logger has a handler, so a file appears only without one.
    # _logging_configured keeps get_logger from adding a handler first.
    handlers = []
    monkeypatch.setattr(logging_config, '_logging_configured', True)
    monkeypatch.setattr(logging.getLogger(), 'handlers', handlers)
    monkeypatch.chdir(tmp_path)
    try:
        processor_class({})
        assert list(tmp_path.iterdir()) == []
    finally:
        for handler in handlers:
            handler.close()


# --- anomaly detection on too few rows (AR-30)

def test_detect_anomalies_single_row_reports_insufficient_samples():
    processor = TelemetryProcessor({'anomaly_detection_features': ['cpu_usage', 'memory_usage', 'error_rate']})
    rows = [{'timestamp': '2026-01-01T12:00:00Z', 'cpu_usage': 10.0, 'memory_usage': 20.0}]
    anomalies = processor.process_telemetry(rows)['anomalies']
    assert anomalies == {'detected': False, 'details': [], 'status': 'insufficient_samples'}
    assert not hasattr(processor.scaler, 'mean_'), 'the scaler should not be fitted on one sample'


@pytest.mark.parametrize('matrix', [
    pytest.param([[1.0, 2.0], [3.0, 5.0]], id='two-rows'),
    pytest.param([*np.random.default_rng(0).normal(size=(20, 2)), [50.0, 0.0]], id='outlier'),
])
def test_detect_anomalies_with_two_or_more_rows(matrix, monkeypatch):
    processor = TelemetryProcessor({})
    monkeypatch.setattr(processor, '_prepare_feature_matrix', lambda features: (np.array(matrix), ['a', 'b']))
    anomalies = processor._detect_anomalies({})
    assert set(anomalies) == {'detected', 'details'}
    assert not any('error' in detail for detail in anomalies['details'])
    assert processor.scaler.n_samples_seen_ == len(matrix)
    if len(matrix) > 2:
        assert anomalies['detected'] is True


def test_detect_anomalies_without_a_matrix_has_no_status():
    assert TelemetryProcessor({})._detect_anomalies({}) == {
        'detected': False, 'details': [{'error': 'Feature matrix could not be prepared.'}]}
