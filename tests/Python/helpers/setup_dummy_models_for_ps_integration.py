"""Train the dummy models that the integration tests load (AR-38).

ArcModelTrainer is trained directly on model_config.features[*].required_features of the config file
given, so each saved feature list is the configured list; for the shipped src/config/ai_config.json those
are raw serverDataInput fields. The training rows come from np.random.default_rng(SEED); is_healthy and
will_fail are functions of cpu_usage, memory_usage and error_count plus noise.

Usage: python setup_dummy_models_for_ps_integration.py <model_output_directory> <config_file_path>
"""
import json
import os
import sys
from pathlib import Path

import numpy as np
import pandas as pd

# Add src to path
sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), '../../../src')))

from Python.predictive.model_trainer import ArcModelTrainer  # noqa: E402

NUM_ROWS = 200
SEED = 0
# Ranges keep within the serverDataInput bounds in cli_contracts.schema.json: cpu_usage, memory_usage and
# disk_usage are fractions (0 to 1); the other fields have a minimum of 0 and no maximum.
# The columns the targets are computed from, with the range each is drawn from.
SIGNAL_RANGES = {'cpu_usage': (0.0, 1.0), 'memory_usage': (0.0, 1.0), 'error_count': (0.0, 500.0)}
# Ranges for other configured features; a name not listed here is drawn from DEFAULT_RANGE.
FEATURE_RANGES = {
    'disk_usage': (0.0, 1.0), 'network_latency': (0.0, 1000.0), 'warning_count': (0.0, 300.0),
    'request_count': (0.0, 5000.0), 'response_time': (0.0, 5000.0), 'service_restarts': (0.0, 20.0),
    'cpu_spikes': (0.0, 40.0), 'memory_spikes': (0.0, 40.0), 'connection_drops': (0.0, 50.0),
}
DEFAULT_RANGE = (0.0, 100.0)
NOISE_SD = 0.15
HEALTHY_QUANTILE = 0.5  # rows with stress below this quantile are healthy
FAIL_QUANTILE = 0.7  # rows with stress above this quantile will fail


def _feature_names(features_config: dict) -> list:
    """Every required feature of every model, in config order, each once."""
    names = []
    for model_cfg in features_config.values():
        for name in model_cfg.get('required_features', []):
            if name not in names:
                names.append(name)
    return names


def build_training_frame(features_config: dict, num_rows: int = NUM_ROWS, seed: int = SEED) -> pd.DataFrame:
    """Raw telemetry rows plus the configured target columns, drawn from default_rng(seed)."""
    target_names = [features_config[m]['target_column'] for m in ('health_prediction', 'failure_prediction')]
    clashes = [n for n in _feature_names(features_config) if n in target_names]
    if clashes:
        raise ValueError(f"Feature names {clashes} are also target columns; a model would train on its own label.")
    rng = np.random.default_rng(seed)
    columns = list(SIGNAL_RANGES) + [n for n in _feature_names(features_config) if n not in SIGNAL_RANGES]
    data = {}
    for name in columns:
        low, high = SIGNAL_RANGES.get(name) or FEATURE_RANGES.get(name, DEFAULT_RANGE)
        data[name] = rng.uniform(low, high, size=num_rows)

    stress = sum(data[name] / SIGNAL_RANGES[name][1] for name in SIGNAL_RANGES)
    stress = stress + rng.normal(0.0, NOISE_SD, size=num_rows)
    targets = {
        target_names[0]: (stress < np.quantile(stress, HEALTHY_QUANTILE)).astype(int),
        target_names[1]: (stress > np.quantile(stress, FAIL_QUANTILE)).astype(int),
    }
    for target, values in targets.items():
        if len(np.unique(values)) < 2:
            raise ValueError(f"Target '{target}' has one class in {num_rows} rows; a classifier needs two.")
        data[target] = values
    return pd.DataFrame(data)


def create_dummy_models(model_output_dir: str, config_file_path: str):
    print(f"Python: Starting dummy model setup. Output dir: {model_output_dir}, Config path: {config_file_path}")
    model_output_path = Path(model_output_dir)
    model_output_path.mkdir(parents=True, exist_ok=True)

    config_path = Path(config_file_path)
    if not config_path.exists():
        print(f"Python: Config file not found at {config_file_path}", file=sys.stderr)
        raise FileNotFoundError(f"Config file not found at {config_file_path}")

    with open(config_path, 'r') as f:
        full_config = json.load(f)

    # model_config holds the 'features' and 'models' sections the trainer reads.
    trainer_config = full_config.get('aiComponents', {}).get('model_config', {})
    if not trainer_config:
        print("Python: model_config missing.", file=sys.stderr)
        raise ValueError("model_config missing from config file.")
    if not trainer_config.get('features') or not trainer_config.get('models'):
        print("Python: model_config is missing 'features' or 'models' sections.", file=sys.stderr)
        raise ValueError("model_config is missing 'features' or 'models' sections.")

    sample_data = build_training_frame(trainer_config['features'])
    print(f"Python: Generated {len(sample_data)} rows with columns: {sample_data.columns.tolist()}")

    trainer = ArcModelTrainer(config=trainer_config)
    for model_type, train in (('health_prediction', trainer.train_health_prediction_model),
                              ('failure_prediction', trainer.train_failure_prediction_model),
                              ('anomaly_detection', trainer.train_anomaly_detection_model)):
        features = trainer_config['features'][model_type]['required_features']
        print(f"Python: Training {model_type} model with {len(features)} features.")
        train(sample_data)

    trainer.save_models(str(model_output_path))
    print(f"Python: Dummy models, scalers, and feature info saved to {model_output_path}")


if __name__ == "__main__":
    if len(sys.argv) != 3:
        print("Usage: python setup_dummy_models_for_ps_integration.py <model_output_directory> <config_file_path>")
        sys.exit(1)

    print(f"Python: Script called with args: {sys.argv}")
    model_dir_arg = sys.argv[1]
    cfg_path_arg = sys.argv[2]

    try:
        create_dummy_models(model_dir_arg, cfg_path_arg)
        print("Python: Dummy model setup completed successfully.")
    except Exception as e:
        print(f"Python: Error during dummy model setup: {str(e)}", file=sys.stderr)
        import traceback
        traceback.print_exc(file=sys.stderr)
        sys.exit(1)
