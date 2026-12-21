"""The shared telemetry fixture gives the same frame for the same clock (AR-142, PR-24)."""
from datetime import datetime, timedelta

import numpy as np
import pandas as pd

FIXED_NOW = datetime(2026, 1, 1, 12, 0, 0)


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
