"""Training hygiene (PR-83: AR-97, AR-101, AR-103; PR-136).

ArcModelTrainer reports the configured models it did not train and keeps each target with its row. FeatureEngineer.transform
applies a finished fit to other data, and nothing fits a scaler or an encoder again without an error. A failed
retrain keeps the earlier model together with its scaler.
"""
import contextlib
import copy
import json
import logging
import os
import subprocess
import sys

import joblib
import numpy as np
import pandas as pd
import pytest
from pandas.testing import assert_frame_equal
from sklearn.exceptions import NotFittedError

from Python.predictive import model_trainer
from Python.predictive.feature_engineering import FeatureEngineer
from Python.predictive.model_trainer import ArcModelTrainer

SRC = os.path.abspath(os.path.join(os.path.dirname(__file__), '../../src'))
MODEL_TYPES = ['health_prediction', 'failure_prediction', 'anomaly_detection']


# AR-97: save_models names what it did not save.

def _warnings(caplog, logger):
    return [r.getMessage() for r in caplog.records if r.name == logger and r.levelno == logging.WARNING]


def _train_all(trainer, data):
    trainer.train_health_prediction_model(data)
    trainer.train_failure_prediction_model(data)
    trainer.train_anomaly_detection_model(data)


@pytest.mark.parametrize('section, whole', [(None, False), ('features', False), ('models', False), ('features', True), ('models', True)],
                         ids=['both', 'no-features-entry', 'no-models-entry', 'no-features', 'no-models'])
def test_save_models_warns_for_untrained_configured_model(
        sample_training_data, sample_config, tmp_path, caplog, section, whole):
    """One health class stops that training early; the type counts as configured in either section."""
    trainer = ArcModelTrainer(sample_config)
    _train_all(trainer, sample_training_data.assign(health_status=True))
    if whole:
        del trainer.config[section]
    elif section:
        del trainer.config[section]['health_prediction']
    caplog.clear()
    with caplog.at_level(logging.INFO, logger='ArcModelTrainer'):
        trainer.save_models(str(tmp_path))

    (warning,) = _warnings(caplog, 'ArcModelTrainer')
    assert 'health_prediction' in warning
    assert not (tmp_path / 'health_prediction_model.pkl').exists()
    last = caplog.records[-1].getMessage()
    assert last.endswith("for: ['failure_prediction', 'anomaly_detection']")


def test_save_models_does_not_warn_when_every_configured_model_is_trained(
        sample_training_data, sample_config, tmp_path, caplog):
    trainer = ArcModelTrainer(sample_config)
    _train_all(trainer, sample_training_data)
    caplog.clear()
    with caplog.at_level(logging.INFO, logger='ArcModelTrainer'):
        trainer.save_models(str(tmp_path))
    assert _warnings(caplog, 'ArcModelTrainer') == []
    assert caplog.records[-1].getMessage().endswith(f'for: {MODEL_TYPES}')


# AR-103: the target follows the rows that are kept.

def _numbered_rows(index):
    """120 rows with one NaN feature in row 5; the target is the row number, so a shifted target shows."""
    rng = np.random.default_rng(11)
    data = pd.DataFrame({'cpu_usage': rng.uniform(0, 100, 120), 'row': np.arange(120)}, index=index)
    data.iloc[5, 0] = np.nan
    return data


def _numbered_config(strategy):
    features = {'required_features': ['cpu_usage'], 'missing_strategy': strategy, 'target_column': 'row'}
    return {'features': {'health_prediction': features, 'failure_prediction': features}, 'models': {}}


@pytest.mark.parametrize('model_type', ['health_prediction', 'failure_prediction'])
@pytest.mark.parametrize('index', [range(120), range(500, 620), [i // 2 for i in range(120)]],
                         ids=['default-index', 'offset-index', 'repeated-index'])
def test_prepare_data_drop_strategy_aligns_target(model_type, index):
    data = _numbered_rows(index)
    before = data.copy(deep=True)
    features, target, _ = ArcModelTrainer(_numbered_config('dropna')).prepare_data(data, model_type)

    kept = [i for i in range(120) if i != 5]
    assert len(features) == len(target) == 119
    assert target.tolist() == kept
    assert target.index.tolist() == [list(index)[i] for i in kept]
    usage = before['cpu_usage'].to_numpy()[kept]
    np.testing.assert_allclose(features[:, 0], (usage - usage.mean()) / usage.std())
    assert_frame_equal(data, before)


def test_prepare_data_keeps_every_target_when_no_row_is_dropped():
    data = _numbered_rows([i // 2 for i in range(120)])
    features, target, _ = ArcModelTrainer(_numbered_config('mean')).prepare_data(data, 'health_prediction')
    assert len(features) == 120
    pd.testing.assert_series_equal(target, data['row'])


def test_prepare_data_warns_on_missing_required_feature(sample_config, caplog):
    """docs/Configuration.md and docs/Model-Training.md promise this warning (PR-94)."""
    sample_config['features']['health_prediction']['required_features'] = ['cpu_usage', 'memory_usage']
    data = pd.DataFrame({'cpu_usage': [1.0, 2.0, 3.0], 'health_status': [0, 1, 0]})
    with caplog.at_level(logging.WARNING, logger='ArcModelTrainer'):
        features, _, names = ArcModelTrainer(sample_config).prepare_data(data, 'health_prediction')
    (warning,) = _warnings(caplog, 'ArcModelTrainer')
    assert "Missing: {'memory_usage'}" in warning
    assert names == ['cpu_usage'] and features.shape == (3, 1)


# AR-101: transform applies a finished fit, and nothing refits silently.

CONFIG = {
    'original_numerical_features': ['mem', 'cpu'],
    'original_categorical_features': ['region', 'tier', 'since'],
    'statistical_feature_columns': ['mem'],
    'interaction_feature_columns': ['mem', 'disk'],
    'rolling_window_sizes': [3], 'lags': [1], 'k_best_features': 100,
}


def _frame(rows=60, seed=5):
    rng = np.random.default_rng(seed)
    return pd.DataFrame({
        'timestamp': pd.date_range('2024-01-01', periods=rows, freq='h'),
        'cpu': rng.uniform(0, 100, rows), 'mem': rng.uniform(0, 100, rows), 'disk': rng.uniform(1, 100, rows),
        'region': rng.choice(['east', 'west'], rows, p=[0.25, 0.75]), 'since': pd.Timestamp('2023-06-01'),
        'label': rng.integers(0, 2, rows)})


def _fitted(config=CONFIG, **kwargs):
    engineer = FeatureEngineer(copy.deepcopy(config))
    features, _ = engineer.engineer_features(_frame(), **kwargs)
    return engineer, features


def test_transform_before_fit_raises_not_fitted_error():
    with pytest.raises(NotFittedError):
        FeatureEngineer(CONFIG).transform(_frame())


def _frame_that_fails_in_the_encoder():
    return _frame().assign(region=pd.Series([1, 'a'] * 30, dtype=object))


def test_transform_after_a_failed_first_call_raises_not_fitted_error():
    """The failed call has already fitted the scaler, which must not count as a fit."""
    engineer = FeatureEngineer(CONFIG)
    with pytest.raises(TypeError):
        engineer.engineer_features(_frame_that_fails_in_the_encoder())
    with pytest.raises(NotFittedError):
        engineer.transform(_frame())


def test_a_call_after_a_failed_first_call_fits_from_the_start():
    engineer = FeatureEngineer(CONFIG)
    with pytest.raises(TypeError):
        engineer.engineer_features(_frame_that_fails_in_the_encoder())
    other = _frame(seed=6).drop(columns='cpu')
    features, _ = engineer.engineer_features(other)
    assert_frame_equal(features, FeatureEngineer(CONFIG).engineer_features(other)[0])


CHANGED = {
    'numerical-lost': lambda data: data.drop(columns='cpu'),
    'numerical-became-text': lambda data: data.assign(cpu='high'),
    'numerical-infinite': lambda data: data.assign(cpu=np.inf),
    'categorical-new': lambda data: data.assign(tier='gold'),
    'categorical-lost': lambda data: data.drop(columns='region'),
    'date-lost': lambda data: data.drop(columns='since'),
    'encoder-type': lambda data: data.assign(region=pd.Series([1, 2] * 30, dtype='category')),
}


@pytest.mark.parametrize('method', ['engineer_features', 'transform'])
@pytest.mark.parametrize('change', list(CHANGED))
def test_changed_columns_do_not_silently_refit(method, change):
    engineer, features = _fitted()
    fitted = {**engineer.scalers, **engineer.encoders}
    with pytest.raises(ValueError):
        getattr(engineer, method)(CHANGED[change](_frame()))
    after = {**engineer.scalers, **engineer.encoders}
    assert list(after) == list(fitted) and all(after[key] is fitted[key] for key in fitted)
    assert_frame_equal(engineer.transform(_frame()), features)


@pytest.mark.parametrize('method', ['engineer_features', 'transform'])
def test_changed_columns_error_names_the_columns(method):
    engineer, _ = _fitted()
    with pytest.raises(ValueError, match=r"numerical .*Missing: \['cpu'\]\. Unexpected: \[\]"):
        getattr(engineer, method)(_frame().drop(columns='cpu'))
    with pytest.raises(ValueError, match=r"categorical .*Missing: \[\]\. Unexpected: \['tier'\]"):
        getattr(engineer, method)(_frame().assign(tier='gold'))


@pytest.mark.parametrize('method', ['engineer_features', 'transform'])
def test_changed_column_order_is_refused(method):
    """Without a configured list, the statistical features follow the column order of the data."""
    engineer, _ = _fitted({**CONFIG, 'statistical_feature_columns': []})
    with pytest.raises(ValueError, match=r"differ from the fitted ones in name or order. Missing: \[\]\. Unexpected: \[\]"):
        getattr(engineer, method)(_frame()[['timestamp', 'disk', 'mem', 'cpu', 'region', 'since', 'label']])


@pytest.mark.parametrize('method', ['engineer_features', 'transform'])
def test_fewer_rows_than_a_rolling_window_are_refused(method):
    engineer, _ = _fitted()
    getattr(engineer, method)(_frame().head(3))
    with pytest.raises(ValueError, match=r"differ from the fitted ones.*Missing: \['mem_rolling3_mean'"):
        getattr(engineer, method)(_frame().head(2))


def test_a_later_engineer_features_call_uses_the_fitted_scaler():
    engineer, _ = _fitted()
    scaler, other, fitted_on = engineer.scalers['standard_scaler'], _frame(seed=9), _frame()['cpu'].to_numpy()
    features, _ = engineer.engineer_features(other)
    assert engineer.scalers['standard_scaler'] is scaler
    np.testing.assert_allclose(features['cpu'], (other['cpu'] - fitted_on.mean()) / fitted_on.std())


def test_a_later_engineer_features_call_fills_nans_from_its_own_rows():
    engineer, _ = _fitted()
    gap = _frame(seed=6)
    gap['cpu'] += 1000
    gap.loc[4, 'cpu'] = np.nan
    filled = gap.fillna({'cpu': gap['cpu'].mean()})
    fitted_on = _frame()['cpu'].to_numpy()
    features, _ = engineer.engineer_features(gap)
    np.testing.assert_allclose(features['cpu'], (filled['cpu'] - fitted_on.mean()) / fitted_on.std())


def test_transform_accepts_the_same_values_as_a_category_column():
    engineer, features = _fitted()
    data = _frame()
    assert_frame_equal(engineer.transform(data.assign(region=data['region'].astype('category'))), features)


@pytest.mark.parametrize('kwargs, k', [({}, 100), ({'target': 'label'}, 100), ({'target': 'label'}, 4)],
                         ids=['no-target', 'target', 'selected'])
def test_transform_repeats_engineer_features(kwargs, k):
    engineer, features = _fitted({**CONFIG, 'k_best_features': k}, **kwargs)
    assert features.shape[1] == 4 or k == 100
    assert_frame_equal(engineer.transform(_frame()), features)


def test_transform_repeats_the_latest_engineer_features_call():
    engineer, everything = _fitted({**CONFIG, 'k_best_features': 4})
    selected, _ = engineer.engineer_features(_frame(), target='label')
    assert selected.shape[1] == 4 < everything.shape[1]
    assert_frame_equal(engineer.transform(_frame()), selected)


def test_transform_applies_the_fitted_scaler_and_keeps_the_index():
    engineer, _ = _fitted()
    other = _frame(rows=20, seed=9).set_index(pd.Index([i // 2 for i in range(20)]))
    before = other.copy(deep=True)
    features = engineer.transform(other)
    fitted_on = _frame()['cpu'].to_numpy()
    np.testing.assert_allclose(features['cpu'], (other['cpu'] - fitted_on.mean()) / fitted_on.std())
    assert features.index.tolist() == other.index.tolist()
    assert_frame_equal(other, before)


@pytest.mark.parametrize('strategy, fill', [
    ('mean', _frame()['cpu'].mean()), ('median', _frame()['cpu'].median()), ('zero', 0), (-1.5, -1.5)],
    ids=['mean', 'median', 'zero', 'constant'])
def test_transform_fills_numerical_nans_from_the_fit(strategy, fill):
    engineer, _ = _fitted({**CONFIG, 'numerical_nan_fill_strategy': strategy})
    other = _frame(rows=20, seed=9)
    other['cpu'] += 1000  # a fill taken from these rows would be far off
    gap, filled = other.copy(), other.copy()
    gap.loc[4, 'cpu'] = np.nan
    filled.loc[4, 'cpu'] = fill
    assert_frame_equal(engineer.transform(gap), engineer.transform(filled))


@pytest.mark.parametrize('refused', [False, True], ids=['later-call', 'refused-later-call'])
def test_transform_keeps_the_fill_values_of_the_first_fit(refused):
    """transform needs the fill values that belong to the fitted scaler."""
    engineer, _ = _fitted()
    later = _frame(seed=6)
    later['cpu'] += 1000
    if refused:
        with pytest.raises(ValueError):
            engineer.engineer_features(later.assign(tier='gold'))
    else:
        engineer.engineer_features(later)
    gap = _frame(rows=20, seed=9)
    filled = gap.copy()
    gap.loc[4, 'cpu'] = np.nan
    filled.loc[4, 'cpu'] = _frame()['cpu'].mean()
    assert_frame_equal(engineer.transform(gap), engineer.transform(filled))


@pytest.mark.parametrize('strategy, fill', [('mode', 'west'), ('unknown', 'unknown'), ('east', 'east')])
def test_transform_fills_categorical_nans_from_the_fit(strategy, fill):
    config = {**CONFIG, 'categorical_nan_fill_strategy': strategy}
    fitted_on = _frame()
    assert fitted_on['region'].mode().tolist() == ['west']
    fitted_on.loc[0, 'region'] = None
    engineer = FeatureEngineer(config)
    engineer.engineer_features(fitted_on)
    other = _frame(rows=20, seed=9).assign(region='east')  # the mode of these rows is not the fitted one
    gap, filled = other.copy(), other.copy()
    gap.loc[4, 'region'] = None
    filled.loc[4, 'region'] = fill
    features = engineer.transform(gap)
    assert_frame_equal(features, engineer.transform(filled))
    assert features.loc[4, f'region_{fill}'] == 1


def test_transform_fills_a_column_that_had_no_value_at_the_fit():
    """The 'mode' strategy fills such a column with 'unknown'."""
    engineer = FeatureEngineer({**CONFIG, 'categorical_nan_fill_strategy': 'mode'})
    empty = _frame().assign(region=pd.Series([None] * 60, dtype=object))
    engineer.engineer_features(empty)
    assert engineer.transform(empty)['region_unknown'].tolist() == [1.0] * 60


@pytest.mark.parametrize('kwargs', [{'target': 'label'}, {'exclude_columns': ['label']}], ids=['target', 'excluded'])
def test_transform_builds_no_feature_from_a_label(kwargs):
    """With no column lists configured, every numeric column is a source, so a kept label would show."""
    engineer, features = _fitted({'k_best_features': 100}, **kwargs)
    assert_frame_equal(engineer.transform(_frame()), features)
    assert_frame_equal(engineer.transform(_frame().drop(columns='label')), features)


@pytest.mark.parametrize('data, error', [(None, ValueError), ([1, 2], TypeError), (pd.DataFrame(), ValueError)],
                         ids=['none', 'list', 'empty'])
def test_transform_refuses_input_that_is_not_a_filled_frame(data, error):
    engineer, _ = _fitted()
    with pytest.raises(error, match='Input data'):
        engineer.transform(data)


# The order of the original columns (PR-79 follow-up).

ORDER_CONFIG = {'original_numerical_features': ['disk', 'mem', 'cpu', 'disk'], 'original_categorical_features': ['region'],
                'k_best_features': 100}
ORDER_SCRIPT = """
import json, sys
import numpy as np, pandas as pd
from Python.predictive.feature_engineering import FeatureEngineer
data = pd.DataFrame({name: np.arange(12.0) ** power for power, name in enumerate(['cpu', 'mem', 'disk'], 1)})
features, _ = FeatureEngineer(json.loads(sys.argv[1])).engineer_features(data.assign(region='east'))
print(json.dumps(list(features.columns)))
"""


@pytest.mark.parametrize('seed', ['0', '1', '2'])
def test_original_columns_keep_configured_order(seed):
    """A set of names comes out in an order that depends on the hash seed of the process."""
    run = subprocess.run([sys.executable, '-c', ORDER_SCRIPT, json.dumps(ORDER_CONFIG)], capture_output=True, text=True,
                         env={**os.environ, 'PYTHONHASHSEED': seed, 'PYTHONPATH': SRC})
    assert run.returncode == 0, run.stderr
    columns = json.loads(run.stdout.splitlines()[-1])
    assert columns[:3] == ['disk', 'mem', 'cpu']


# State after a failed or repeated call (PR-136).

TRAINED_FEATURES = {'required_features': ['cpu', 'mem'], 'missing_strategy': 'mean', 'target_column': 'bad'}


def _trainer():
    return ArcModelTrainer({
        'features': {kind: dict(TRAINED_FEATURES) for kind in MODEL_TYPES},
        'models': {'health_prediction': {'random_forest_params': {'n_estimators': 3}},
                   'failure_prediction': {'n_estimators': 3}, 'anomaly_detection': {'n_estimators': 3}}})


def _training_rows(seed=3):
    rng = np.random.default_rng(seed)
    return pd.DataFrame({'cpu': rng.uniform(0, 100, 40), 'mem': rng.uniform(0, 100, 40), 'bad': [0, 1] * 20})


def _train(trainer, kind, data):
    getattr(trainer, f'train_{kind}_model')(data)


def _stored(trainer, kind):
    return [store.get(kind) for store in (trainer.models, trainer.scalers, trainer.feature_importance)]


def _fail(*args, **kwargs):
    raise RuntimeError('planted')


def _spoil_parameter(trainer, kind, monkeypatch):
    section = trainer.config['models'][kind]
    section.get('random_forest_params', section)['n_estimators'] = -1


def _spoil_report(trainer, kind, monkeypatch):
    monkeypatch.setattr(model_trainer, 'classification_report', _fail)
    monkeypatch.setattr(model_trainer.IsolationForest, 'score_samples', _fail)


# What goes wrong: the data, a change to the trainer, the error (None: the call returns)
FAILURES = {
    'one-class': (lambda data: data.assign(bad=0), None, None),
    'no-target-column': (lambda data: data.drop(columns='bad'), None, ValueError),
    'split-raises': (lambda data: data.assign(bad=[1] + [0] * 39), None, ValueError),
    'fit-raises': (None, _spoil_parameter, ValueError),
    'report-raises': (None, _spoil_report, RuntimeError),
}
FAILED_TRAININGS = [(kind, name) for kind in MODEL_TYPES for name in FAILURES
                    if kind != 'anomaly_detection' or name in ('fit-raises', 'report-raises')]


@pytest.mark.parametrize('retrain', [True, False], ids=['retrain', 'first-call'])
@pytest.mark.parametrize('kind, failure', FAILED_TRAININGS)
def test_training_that_stores_no_new_model_changes_nothing(kind, failure, retrain, monkeypatch):
    trainer = _trainer()
    if retrain:
        _train(trainer, kind, _training_rows())
    before = _stored(trainer, kind)
    assert [value is not None for value in before] == [retrain] * 3

    change_data, change_trainer, error = FAILURES[failure]
    data = _training_rows(seed=4)
    if change_data:
        data = change_data(data)
    if change_trainer:
        change_trainer(trainer, kind, monkeypatch)
    with pytest.raises(error) if error else contextlib.nullcontext():
        _train(trainer, kind, data)

    assert all(after is value for after, value in zip(_stored(trainer, kind), before))
    if not retrain:
        assert not (trainer.models or trainer.scalers or trainer.feature_importance)


def test_save_models_after_a_failed_retrain_saves_the_scaler_of_the_model(tmp_path):
    trainer, first = _trainer(), _training_rows()
    _train(trainer, 'health_prediction', first)
    _train(trainer, 'health_prediction', first.assign(cpu=first['cpu'] * 100 + 500, bad=0))
    trainer.save_models(str(tmp_path))
    scaler = joblib.load(tmp_path / 'health_prediction_scaler.pkl')
    np.testing.assert_allclose(scaler.mean_, first[['cpu', 'mem']].mean())


@pytest.mark.parametrize('kind', MODEL_TYPES)
def test_a_successful_retrain_replaces_model_scaler_and_importance(kind):
    trainer = _trainer()
    _train(trainer, kind, _training_rows())
    before, other = _stored(trainer, kind), _training_rows(seed=4)
    _train(trainer, kind, other)
    after = _stored(trainer, kind)
    assert all(new is not None and new is not old for new, old in zip(after, before))
    np.testing.assert_allclose(after[1].mean_, other[['cpu', 'mem']].mean())


def test_prepare_data_alone_stores_its_scaler():
    trainer, data = _trainer(), _training_rows()
    trainer.prepare_data(data, 'health_prediction')
    np.testing.assert_allclose(trainer.scalers['health_prediction'].mean_, data[['cpu', 'mem']].mean())


def test_prepare_data_that_raises_stores_no_scaler():
    trainer = _trainer()
    with pytest.raises(ValueError, match='Target column'):
        trainer.prepare_data(_training_rows().drop(columns='bad'), 'health_prediction')
    assert not trainer.scalers


def test_dropna_logs_the_number_of_rows(caplog):
    data = _training_rows()
    data.loc[[1, 2], 'cpu'] = np.nan
    data.loc[1, 'mem'] = np.nan
    trainer = _trainer()
    trainer.config['features']['health_prediction']['missing_strategy'] = 'dropna'
    with caplog.at_level(logging.INFO, logger='ArcModelTrainer'):
        trainer.prepare_data(data, 'health_prediction')
    (line,) = [r.getMessage() for r in caplog.records if 'Dropped rows' in r.getMessage()]
    assert line.endswith('Original rows: 40, After drop: 38')


SELECT_CONFIG = {'original_numerical_features': [f'f{i}' for i in range(6)], 'statistical_feature_columns': ['f0'],
                 'interaction_feature_columns': ['f0'], 'rolling_window_sizes': [3], 'lags': [1], 'k_best_features': 1}


def _two_targets(first='t1', second='t2', source=0):
    """The first target follows column f<source>, the second one f5."""
    rng = np.random.default_rng(8)
    data = pd.DataFrame(rng.uniform(0, 1, (60, 6)), columns=[f'f{i}' for i in range(6)])
    data[first] = (data[f'f{source}'] > 0.5).astype(int)
    data[second] = (data['f5'] > 0.5).astype(int)
    return data


def _select(engineer, data, target, labels=('t1', 't2')):
    return list(engineer.engineer_features(data, target=target, exclude_columns=labels)[0].columns)


@pytest.mark.parametrize('labels', [('t1', 't2'), (1, '1')], ids=['text-names', 'same-text-form'])
def test_each_target_gets_its_own_selection(labels):
    data, engineer = _two_targets(*labels), FeatureEngineer(SELECT_CONFIG)
    assert _select(engineer, data, labels[0], labels) == ['f0']
    assert _select(engineer, data, labels[1], labels) == ['f5']
    assert _select(engineer, data, labels[0], labels) == ['f0']


def test_the_selection_of_a_target_is_reused():
    engineer = FeatureEngineer(SELECT_CONFIG)
    assert _select(engineer, _two_targets(), 't1') == ['f0']
    assert _select(FeatureEngineer(SELECT_CONFIG), _two_targets(source=3), 't1') == ['f3']
    assert _select(engineer, _two_targets(source=3), 't1') == ['f0']


def test_a_numpy_column_label_is_the_same_target():
    """A frame gives the column 1 the name np.int64(1) when all its labels are integers, else 1."""
    data, engineer = _two_targets(), FeatureEngineer(SELECT_CONFIG)
    features = data.drop(columns=['t1', 't2'])
    first = engineer._select_features(features, data['t1'].rename(np.int64(1)))
    again = engineer._select_features(features, data['t2'].rename(1))
    assert list(first.columns) == list(again.columns) == ['f0']


def test_a_failed_first_call_leaves_no_selection(monkeypatch):
    engineer = FeatureEngineer(SELECT_CONFIG)
    with monkeypatch.context() as patch:
        patch.setattr(engineer, '_create_feature_metadata', _fail)
        with pytest.raises(RuntimeError):
            _select(engineer, _two_targets(), 't1')
    assert _select(engineer, _two_targets(source=3), 't1') == ['f3']


@pytest.mark.parametrize('gaps', [[], [0, 7]], ids=['every-target', 'target-gaps'])
def test_repeated_index_labels_with_a_target(gaps):
    config = {**CONFIG, 'k_best_features': 4}
    data = _frame().astype({'label': float})
    data.loc[gaps, 'label'] = np.nan
    expected, _ = FeatureEngineer(config).engineer_features(data, target='label')
    assert expected.index.tolist() == [i for i in range(60) if i not in gaps]
    labels = [i // 2 for i in range(60)]
    features, _ = FeatureEngineer(config).engineer_features(data.set_index(pd.Index(labels)), target='label')
    assert features.shape[1] == 4
    assert features.index.tolist() == [labels[i] for i in range(60) if i not in gaps]
    assert_frame_equal(features.reset_index(drop=True), expected.reset_index(drop=True))


def _category(values, categories=None, ordered=False):
    return pd.Series(pd.Categorical(values, categories=categories, ordered=ordered))


def _region_run(strategy, region, fit=None, method='engineer_features'):
    """The features of _frame() with region, after a fit on another region when one is given."""
    engineer = FeatureEngineer({**CONFIG, 'categorical_nan_fill_strategy': strategy})
    if fit is not None:
        engineer.engineer_features(_frame().assign(region=fit))
    data = _frame().assign(region=region)
    before = data.copy(deep=True)
    result = getattr(engineer, method)(data)
    assert_frame_equal(data, before)
    return result[0] if method == 'engineer_features' else result


@pytest.mark.parametrize('strategy, region', [
    ('unknown', _category(['x', None] * 30)), ('other', _category(['x', None] * 30)),
    ('unknown', _category(['x', None] * 30, ordered=True)),
    ('mode', _category([None] * 60, ['x', 'y'])), ('mode', _category([None] * 60)),
    ('mode', _category(['x', None, 'x'] * 20)), ('x', _category(['x', None] * 30))],
    ids=['unknown', 'constant', 'ordered', 'mode-no-value', 'mode-no-category', 'mode', 'constant-is-a-category'])
def test_category_column_is_filled_like_a_text_column(strategy, region):
    assert_frame_equal(_region_run(strategy, region), _region_run(strategy, region.astype(object)))


@pytest.mark.parametrize('method', ['engineer_features', 'transform'])
@pytest.mark.parametrize('strategy', ['mode', 'unknown'])
def test_category_column_without_the_fitted_fill_value(strategy, method):
    fit, region = pd.Series(['x', 'x', 'y'] * 20), _category(['y', None] * 30)
    features = _region_run(strategy, region, fit, method)
    assert_frame_equal(features, _region_run(strategy, region.astype(object), fit, method))


@pytest.mark.parametrize('method', ['engineer_features', 'transform'])
@pytest.mark.parametrize('values', [[1, None], [True, None]], ids=['numbers', 'booleans'])
def test_category_column_of_numbers_is_not_filled_with_text(values, method):
    """An encoder fitted on text would encode it as zeros, without an error."""
    with pytest.raises(TypeError):
        _region_run('unknown', _category(values * 30), pd.Series(['x', 'y'] * 30), method)


def test_text_category_column_is_not_filled_with_a_number():
    with pytest.raises(TypeError):
        _region_run('mode', _category(['x', None] * 30), _category([1, None, 1] * 20), 'transform')


def test_category_column_without_a_nan_keeps_its_categories():
    region = _category(['x', 'y'] * 30)
    filled = FeatureEngineer(CONFIG)._handle_missing_values(pd.DataFrame({'region': region}))
    pd.testing.assert_series_equal(filled['region'], region, check_names=False)


def test_unfilled_nans_survive_a_failed_selection():
    """An unsupported strategy fills nothing, and a column of NaNs makes the selection fail."""
    data = _frame().assign(disk=np.nan)
    engineer = FeatureEngineer({**CONFIG, 'numerical_nan_fill_strategy': 'unsupported'})
    features, _ = engineer.engineer_features(data, target='label')
    assert features['mem_lag_1'].isna().tolist() == [True] + [False] * 59
    assert_frame_equal(engineer.transform(data), features)


def test_selection_works_with_a_nan_that_was_not_filled():
    """The selection fills its own copy with means; mem_lag_1 has no value in the first row."""
    engineer = FeatureEngineer({**CONFIG, 'numerical_nan_fill_strategy': 'unsupported', 'k_best_features': 4})
    features, _ = engineer.engineer_features(_frame(), target='label')
    assert features.shape[1] == 4
