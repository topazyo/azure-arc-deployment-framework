import logging

import pytest
import pandas as pd
import numpy as np
from Python.predictive.feature_engineering import FeatureEngineer

def test_engineer_features(sample_training_data, sample_config):
    engineer = FeatureEngineer(sample_config)
    features, metadata = engineer.engineer_features(
        sample_training_data,
        target='health_status'
    )
    
    assert isinstance(features, pd.DataFrame)
    assert isinstance(metadata, dict)
    assert not features.empty
    assert 'feature_count' in metadata
    assert 'feature_names' in metadata

def test_create_temporal_features(sample_training_data, sample_config):
    engineer = FeatureEngineer(sample_config)
    sample_training_data['timestamp'] = pd.date_range(
        start='2024-01-01',
        periods=len(sample_training_data),
        freq='h'
    )
    
    temporal_features = engineer._create_temporal_features(sample_training_data)
    
    assert isinstance(temporal_features, pd.DataFrame)
    assert 'hour' in temporal_features.columns
    assert 'day_of_week' in temporal_features.columns
    assert 'is_weekend' in temporal_features.columns
    assert 'hour_sin' in temporal_features.columns
    assert 'hour_cos' in temporal_features.columns

def test_create_statistical_features(sample_training_data, sample_config):
    engineer = FeatureEngineer(sample_config)
    statistical_features = engineer._create_statistical_features(sample_training_data)
    
    assert isinstance(statistical_features, pd.DataFrame)
    assert not statistical_features.empty
    assert any('rolling_mean' in col for col in statistical_features.columns)
    assert any('rolling_std' in col for col in statistical_features.columns)

def test_create_interaction_features(sample_training_data, sample_config):
    engineer = FeatureEngineer(sample_config)
    interaction_features = engineer._create_interaction_features(sample_training_data)
    
    assert isinstance(interaction_features, pd.DataFrame)
    assert not interaction_features.empty
    assert any('product' in col for col in interaction_features.columns)
    assert any('ratio' in col for col in interaction_features.columns)

def test_scale_features(sample_training_data, sample_config):
    engineer = FeatureEngineer(sample_config)
    scaled_features = engineer._scale_features(sample_training_data)
    
    assert isinstance(scaled_features, pd.DataFrame)
    assert not scaled_features.empty
    assert scaled_features.shape == sample_training_data.shape
    assert abs(scaled_features.mean()).mean() < 0.1  # Approximately centered

def test_encode_categorical_features(sample_training_data, sample_config):
    # Add categorical column
    sample_training_data['category'] = np.random.default_rng(42).choice(['A', 'B', 'C'], size=len(sample_training_data))
    
    engineer = FeatureEngineer(sample_config)
    encoded_features = engineer._encode_categorical_features(sample_training_data)
    
    assert isinstance(encoded_features, pd.DataFrame)
    assert 'category' not in encoded_features.columns
    assert any('category_' in col for col in encoded_features.columns)

def test_select_features(sample_training_data, sample_config):
    engineer = FeatureEngineer(sample_config)
    features = engineer._scale_features(sample_training_data)
    selected_features = engineer._select_features(
        features,
        sample_training_data['health_status']
    )
    
    assert isinstance(selected_features, pd.DataFrame)
    assert not selected_features.empty
    assert selected_features.shape[1] <= features.shape[1]

def test_error_handling(sample_config):
    engineer = FeatureEngineer(sample_config)
    
    with pytest.raises(Exception):
        engineer.engineer_features(None)
    
    with pytest.raises(Exception):
        engineer.engineer_features(pd.DataFrame())
    
    with pytest.raises(Exception):
        engineer.engineer_features(
            pd.DataFrame({'invalid': [1, 2, 3]}),
            target='nonexistent'
        )

def test_feature_metadata(sample_training_data, sample_config):
    engineer = FeatureEngineer(sample_config)
    features, metadata = engineer.engineer_features(
        sample_training_data,
        target='health_status'
    )
    
    assert isinstance(metadata, dict)
    assert 'feature_count' in metadata
    assert 'feature_names' in metadata
    assert 'feature_types' in metadata
    assert 'numerical_features' in metadata
    assert 'categorical_features' in metadata
    assert 'missing_values' in metadata
    assert 'feature_statistics' in metadata

def test_incremental_learning(sample_training_data, sample_config):
    engineer = FeatureEngineer(sample_config)
    
    # First batch
    features1, _ = engineer.engineer_features(
        sample_training_data[:500],
        target='health_status'
    )
    
    # Second batch
    features2, _ = engineer.engineer_features(
        sample_training_data[500:],
        target='health_status'
    )
    
    assert features1.columns.equals(features2.columns)


# PR-79 (AR-28): engineer_features builds no feature from a label column.

LABELS = ('is_healthy', 'will_fail', 'health_label')


def _labelled_frame(*columns):
    """60 hourly rows of the named columns, in the order given, drawn from a local seeded generator."""
    rng = np.random.default_rng(7)
    data = {
        'timestamp': pd.date_range('2024-01-01', periods=60, freq='h'),
        'cpu_usage': rng.uniform(0, 100, 60),
        'memory_usage': rng.uniform(0, 100, 60),
        'region': rng.choice(['east', 'west'], 60),
        'is_healthy': rng.integers(0, 2, 60),
        'will_fail': rng.integers(0, 2, 60),
        'health_label': rng.choice(['ok', 'bad'], 60),
    }
    return pd.DataFrame({name: data[name] for name in columns})


def _label_derived(features):
    """The engineered columns whose name holds a label; an interaction can hold it after the other operand."""
    return [name for name in features.columns if any(label in name for label in LABELS)]


def _label_warnings(caplog):
    messages = [record.getMessage() for record in caplog.records if record.name == 'FeatureEngineer']
    return [message for message in messages if 'label columns' in message.lower()]


@pytest.mark.parametrize('columns', [
    pytest.param(('timestamp', 'cpu_usage', 'memory_usage', 'is_healthy'), id='label-last'),
    pytest.param(('timestamp', 'cpu_usage', 'is_healthy', 'memory_usage'), id='label-in-default-interaction-pair'),
])
def test_engineer_features_excludes_target_derived_columns(columns, caplog):
    engineer = FeatureEngineer({'k_best_features': 100})

    with caplog.at_level(logging.WARNING, logger='FeatureEngineer'):
        features, _ = engineer.engineer_features(_labelled_frame(*columns), target='is_healthy')

    assert _label_derived(features) == []
    assert 'cpu_usage_diff' in features.columns
    assert 'cpu_usage_x_memory_usage_product' in features.columns
    assert _label_warnings(caplog) == []


@pytest.mark.parametrize('exclude_columns, named', [
    pytest.param(['will_fail'], ['will_fail'], id='list'),
    pytest.param('will_fail', ['will_fail'], id='one-name'),
    pytest.param(pd.Index(['will_fail']), ['will_fail'], id='index'),
    pytest.param(['timestamp', 'will_fail'], ['timestamp', 'will_fail'], id='with-timestamp'),
])
def test_engineer_features_excludes_named_label_columns(exclude_columns, named):
    # None and False select the default list, as they do without label columns.
    config = {'statistical_feature_columns': None, 'interaction_feature_columns': False}
    data = _labelled_frame('timestamp', 'cpu_usage', 'will_fail', 'memory_usage')

    features, _ = FeatureEngineer(config).engineer_features(data, exclude_columns=exclude_columns)

    never_had_them, _ = FeatureEngineer(config).engineer_features(data.drop(columns=named))
    pd.testing.assert_frame_equal(features, never_had_them)


def test_engineer_features_excludes_target_and_named_label_columns():
    data = _labelled_frame('timestamp', 'cpu_usage', 'memory_usage', 'is_healthy', 'will_fail')
    named = ['will_fail']

    features, _ = FeatureEngineer({'k_best_features': 100}).engineer_features(
        data, target='is_healthy', exclude_columns=named)

    assert _label_derived(features) == []
    assert 'cpu_usage_diff' in features.columns
    assert named == ['will_fail']  # the caller's list is not changed


@pytest.mark.parametrize('key, configured, label, kept', [
    pytest.param('original_numerical_features', ['is_healthy', 'cpu_usage'], 'is_healthy', 'cpu_usage',
                 id='original-numerical'),
    pytest.param('original_numerical_features', pd.Index(['is_healthy', 'cpu_usage']), 'is_healthy', 'cpu_usage',
                 id='original-numerical-index'),
    pytest.param('original_categorical_features', ['health_label', 'region'], 'health_label', 'region_east',
                 id='original-categorical'),
    pytest.param('statistical_feature_columns', ['is_healthy', 'cpu_usage'], 'is_healthy', 'cpu_usage_diff',
                 id='statistical'),
    pytest.param('interaction_feature_columns', ['cpu_usage', 'is_healthy', 'memory_usage'], 'is_healthy',
                 'cpu_usage_x_memory_usage_product', id='interaction'),
])
def test_engineer_features_drops_configured_label_columns(key, configured, label, kept, caplog):
    data = _labelled_frame('timestamp', 'cpu_usage', 'memory_usage', 'region', 'is_healthy', 'health_label')
    engineer = FeatureEngineer({'k_best_features': 100, key: configured})

    with caplog.at_level(logging.WARNING, logger='FeatureEngineer'):
        features, _ = engineer.engineer_features(data, target='is_healthy', exclude_columns=['health_label'])

    assert _label_derived(features) == []
    assert kept in features.columns
    assert _label_warnings(caplog) == [f"Ignoring label columns listed in {key}: ['{label}']"]


@pytest.mark.parametrize('key, absent, present', [
    pytest.param('statistical_feature_columns', 'cpu_usage_diff', 'cpu_usage_x_memory_usage_product',
                 id='statistical'),
    pytest.param('interaction_feature_columns', 'cpu_usage_x_memory_usage_product', 'cpu_usage_diff',
                 id='interaction'),
])
def test_engineer_features_keeps_a_configured_list_that_names_only_labels(key, absent, present):
    data = _labelled_frame('timestamp', 'cpu_usage', 'memory_usage', 'is_healthy')
    engineer = FeatureEngineer({'k_best_features': 100, key: ['is_healthy']})

    features, _ = engineer.engineer_features(data, target='is_healthy')

    assert _label_derived(features) == []
    assert present in features.columns
    assert absent not in features.columns  # the default list does not replace the configured one


def test_engineer_features_still_selects_features_against_the_target():
    data = _labelled_frame('timestamp', 'cpu_usage', 'memory_usage', 'is_healthy')

    features, _ = FeatureEngineer({'k_best_features': 5}).engineer_features(data, target='is_healthy')

    assert features.shape == (60, 5)
    assert _label_derived(features) == []


def test_engineer_features_refuses_data_whose_only_feature_source_is_the_label():
    with pytest.raises(ValueError, match='without columns'):
        FeatureEngineer({}).engineer_features(_labelled_frame('is_healthy'), target='is_healthy')


def test_engineer_features_warns_about_label_columns_the_data_lacks(caplog):
    data = _labelled_frame('timestamp', 'cpu_usage', 'memory_usage')

    with caplog.at_level(logging.WARNING, logger='FeatureEngineer'):
        features, _ = FeatureEngineer({}).engineer_features(data, exclude_columns=['wil_fail'])

    assert 'cpu_usage_diff' in features.columns
    assert _label_warnings(caplog) == ["Label columns in exclude_columns not found in input data: ['wil_fail']"]
