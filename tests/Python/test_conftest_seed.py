"""The shared fixtures give repeatable data, and the tests draw from local generators (AR-142, PR-24, PR-128)."""
import re
from datetime import datetime, timedelta
from pathlib import Path

import numpy as np
import pandas as pd

FIXED_NOW = datetime(2026, 1, 1, 12, 0, 0)
TESTS_DIR = Path(__file__).parent

# Any np.random call except default_rng or RandomState given an argument.
GLOBAL_OR_ARGLESS_CALL = re.compile(r'np\.random\.(?!(?:default_rng|RandomState)\(\s*[^)\s])(\w+\(.*)')

# The calls that stay: file, and the line's text after the np.random. prefix. This file is not scanned.
KEPT_CALLS = [
    ('test_analysis_utils.py', 'seed(42)'),
    ('test_analysis_utils.py', 'normal(50, 10, 100)'),
    ('test_analysis_utils.py', 'normal(0, 0.1) for i in range(50)]'),
    ('test_dummy_model_helper.py', 'seed() call produces, so a helper that'),  # a comment
    ('test_dummy_model_helper.py', 'random()'),
    ('test_dummy_model_helper.py', 'get_state()'),
    ('test_dummy_model_helper.py', 'set_state(saved)'),
]


def _assert_same_state(before, after):
    assert before[0] == after[0]
    np.testing.assert_array_equal(before[1], after[1])
    assert before[2:] == after[2:]


def _global_state_around(build):
    """numpy's global state just before and just after build(), from a state no seed() call gives."""
    saved = np.random.get_state()
    try:
        np.random.seed(12345)
        np.random.random()
        before = np.random.get_state()
        build()
        after = np.random.get_state()
    finally:
        np.random.set_state(saved)
    return before, after


def test_two_builds_with_the_same_now_are_equal(sample_telemetry_frame):
    # Each build starts from a different numpy global state, so a builder that reads that state differs here.
    saved = np.random.get_state()
    try:
        np.random.seed(1)
        first = sample_telemetry_frame(FIXED_NOW)
        np.random.seed(2)
        second = sample_telemetry_frame(FIXED_NOW)
    finally:
        np.random.set_state(saved)
    pd.testing.assert_frame_equal(first, second, check_exact=True)


def test_values_do_not_depend_on_the_clock(sample_telemetry_frame):
    first = sample_telemetry_frame(FIXED_NOW).drop(columns='timestamp')
    a_day_later = sample_telemetry_frame(FIXED_NOW + timedelta(days=1)).drop(columns='timestamp')
    pd.testing.assert_frame_equal(first, a_day_later, check_exact=True)


def test_fixture_frame_equals_a_rebuild_from_its_own_now(sample_telemetry_data, sample_telemetry_frame):
    # The first row is stamped with the fixture's own `now` (i = 0 minutes back).
    now = datetime.fromisoformat(sample_telemetry_data['timestamp'].iloc[0])
    pd.testing.assert_frame_equal(sample_telemetry_data, sample_telemetry_frame(now), check_exact=True)


def test_build_leaves_numpy_global_state_alone(sample_telemetry_frame):
    _assert_same_state(*_global_state_around(lambda: sample_telemetry_frame(FIXED_NOW)))


def test_fixture_leaves_numpy_global_state_alone(request):
    _assert_same_state(*_global_state_around(lambda: request.getfixturevalue('sample_telemetry_data')))


def test_rows_are_one_minute_apart_back_from_now(sample_telemetry_frame):
    stamps = pd.to_datetime(sample_telemetry_frame(FIXED_NOW)['timestamp'])
    assert len(stamps) == 100
    assert stamps.iloc[0] == FIXED_NOW
    assert stamps.diff().dropna().eq(pd.Timedelta(minutes=-1)).all()


def test_fixture_timestamps_start_at_the_wall_clock(sample_telemetry_data):
    first = datetime.fromisoformat(sample_telemetry_data['timestamp'].iloc[0])
    assert abs((datetime.now() - first).total_seconds()) < 60


def test_telemetry_columns_dtypes_and_draw_bounds(sample_telemetry_frame):
    frame = sample_telemetry_frame(FIXED_NOW)
    numeric = {
        'cpu_usage': (20, 90, 'float64'),
        'memory_usage': (30, 85, 'float64'),
        'disk_usage': (40, 75, 'float64'),
        'network_latency': (5, 100, 'float64'),
        'error_count': (0, 4, 'int64'),
        'warning_count': (0, 9, 'int64'),
    }
    strings = {'timestamp', 'connection_status', 'service_status'}
    assert set(frame.columns) == set(numeric) | strings
    for column, (low, high, dtype) in numeric.items():
        assert frame[column].dtype == dtype, column
        assert frame[column].between(low, high).all(), column
    for column in strings:
        assert pd.api.types.is_string_dtype(frame[column]), column


def test_training_fixture_leaves_numpy_global_state_alone(request):
    _assert_same_state(*_global_state_around(lambda: request.getfixturevalue('sample_training_data')))


def test_training_draws_equal_the_global_seed_42_draws(sample_training_data):
    saved = np.random.get_state()
    try:
        np.random.seed(42)
        expected = pd.DataFrame({
            'cpu_usage': np.random.uniform(20, 90, 1000),
            'memory_usage': np.random.uniform(30, 85, 1000),
            'disk_usage': np.random.uniform(40, 75, 1000),
            'error_count': np.random.randint(0, 5, 1000),
            'warning_count': np.random.randint(0, 10, 1000),
            'network_latency': np.random.uniform(5, 100, 1000),
        })
    finally:
        np.random.set_state(saved)
    drawn = sample_training_data.drop(columns=['health_status', 'failure_status'])
    pd.testing.assert_frame_equal(drawn, expected, check_exact=True)


def test_no_global_or_argless_np_random_call_outside_the_kept_ones():
    found = [
        (path.relative_to(TESTS_DIR).as_posix(), call)
        for path in TESTS_DIR.rglob('*.py') if path.name != Path(__file__).name
        for call in GLOBAL_OR_ARGLESS_CALL.findall(path.read_text(encoding='utf-8'))
    ]
    assert [hit for hit in found if hit not in KEPT_CALLS] == []
