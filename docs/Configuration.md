# Framework AI Configuration Guide

## Introduction

The primary configuration for the Python AI engine is managed through the `src/config/ai_config.json` file. This JSON file allows users to customize various aspects of data processing, pattern analysis, feature engineering, and model training without modifying the Python code directly.

Understanding and correctly setting these configurations is crucial for tailoring the AI engine's behavior to specific datasets and operational goals.

## Environment Variables

### Optional Environment Variables
| Variable | Required | Default | Description | Where Used |
|----------|----------|---------|-------------|------------|
| PYTHONPATH | No | N/A | Add `src` to import the `Python` package from your own code; the two command-line scripts add it themselves | Python AI components |

Do not commit secrets (e.g., workspace keys) to repo; use secure storage.

## Main Configuration Structure: `ai_config.json`

The settings sit in sections under one required top-level key, `aiComponents`. `invoke_ai_engine.py` passes three of the sections to the classes it creates: `model_config` (required), `pattern_analyzer_config` and `remediation_learner_config`. The other sections below configure library classes that the engine does not create. They take effect only when your own code creates the class with that section.

The engine checks the whole file against `src/config/schemas/ai_config.schema.json` and exits with code 2 when a value is refused. A default below applies when the key is absent.

### Shipped keys that no component reads

The shipped file contains keys that no Python component reads. Changing them has no effect on the results, but the schema still checks the ones it describes.

| Shipped key | Key that is read instead |
|-------------|--------------------------|
| `predictionEngine` (the whole section) | None. The clustering settings that are read are `dbscan_eps` and `dbscan_min_samples` in `pattern_analyzer_config` |
| `monitoring` (the whole section) | None |
| `rolling_window` in `feature_engineering` | `rolling_window_sizes`, a list |
| `selected_k_features` in `feature_engineering` | `feature_selection_k` |
| `random_state` in `random_forest_params` and `gradient_boosting_params` | `random_state` directly in `model_config` |
| `_comment_algorithm_params` | None; it is a comment |

### 1. `telemetry_processor`

This section configures the `TelemetryProcessor` class (`src/Python/analysis/telemetry_processor.py`), which is responsible for initial data cleaning, feature extraction, anomaly detection, and trend analysis from raw telemetry.

*   **`anomaly_detection_features`**: (List of strings) Specifies the exact feature names (after extraction/flattening by `_extract_features`) to be used for building the feature matrix for anomaly detection (e.g., Mahalanobis distance). There is no default, and the schema refuses an empty list.
    *   Example: `["cpu_usage_avg", "memory_usage_avg", "error_rate"]`
*   **`trend_features`**: (List of strings) A list of numerical feature names for which trends should be calculated using `scipy.stats.linregress`. If empty or absent, every numeric column is used.
    *   Example: `["cpu_usage_avg", "response_time_p95"]`
*   **`fft_features`**: (List of strings) Numerical features on which to perform Fast Fourier Transform (FFT) for detecting periodic patterns. Requires a 'timestamp' column in the input data. If empty or absent, every numeric column is used.
    *   Example: `["cpu_usage_avg"]`
*   **`correlation_features`**: (List of strings) Numerical features to be included in a Pearson correlation matrix calculation. If empty or absent, every numeric column is used.
    *   Example: `["cpu_usage_avg", "memory_usage_avg", "error_count_sum"]`
*   **`anomaly_threshold_percentile`**: (Float, default 95.0) Percentile of the distances above which a sample counts as an anomaly. It has no effect today: `process_telemetry` compares one sample per call, so no distance is computed (see `docs/AI-Components.md`).
*   **`correlation_threshold`**: (Float, default 0.8) Absolute correlation coefficient at or above which a feature pair is considered significantly correlated.
*   **`strong_correlation_threshold`**: (Float, default 0.9) Absolute correlation coefficient at or above which a significant pair is labelled `strong` instead of `moderate`.
*   **`trend_short_term_hours`**, **`trend_long_term_days`**: (Number, default 1 each) Length of the short-term and long-term trend windows, which run back from the newest timestamp in the data.
*   **`trend_p_value_threshold`**: (Float, default 0.05, which is also the schema's maximum) The p-value threshold below which a calculated trend is considered statistically significant.
*   **`trend_slope_threshold`**: (Float, default 0.05) The minimum absolute slope magnitude for a trend to be considered 'increasing' or 'decreasing' (otherwise 'stable'). The slope is the change per hour for the short-term and long-term trends, and the change per row for the trends inside `features`.
*   **`fft_num_top_frequencies`**: (Integer, default 3) Number of dominant frequencies to report from FFT analysis.
*   **`fft_min_amplitude_threshold`**: (Float, default 0.1) Minimum amplitude for a detected frequency to be considered significant.
*   **`numerical_nan_fill_strategy`**: (`'mean'`, `'median'` or `'zero'`, default `'mean'`) How missing numeric values are filled.
*   **`categorical_nan_fill_strategy`**: (String, default `'unknown'`) The text that replaces a missing text value.
*   **`multi_metric_anomaly_rules`**: (List of rule objects) Defines rules for detecting anomalous patterns based on multiple metrics breaching thresholds simultaneously. The operators are `>`, `<`, `>=`, `<=`, `==` and `!=`.
    *   Each rule object structure:
        ```json
        {
            "name": "HighCpuAndLowMemory",
            "conditions": [
                {"metric": "cpu_usage_avg", "operator": ">", "threshold": 85.0},
                {"metric": "memory_available_mbytes", "operator": "<", "threshold": 500.0}
            ],
            "description": "CPU usage is critically high while available memory is critically low.",
            "severity": "critical"
        }
        ```

### 2. `pattern_analyzer_config`

This section configures the `PatternAnalyzer` class (`src/Python/analysis/pattern_analyzer.py`). The shipped file does not have this section, so the defaults apply.

*   **`behavioral_features`**: (List of strings) Features to be used for DBSCAN clustering to identify behavioral patterns. Without it no clustering is done.
*   **`dbscan_eps`**: (Float, default 0.5) The maximum distance between two samples for one to be considered as in the neighborhood of the other (DBSCAN parameter).
*   **`dbscan_min_samples`**: (Integer, default 5) The number of samples in a neighborhood for a point to be considered as a core point (DBSCAN parameter).
*   **`performance_metrics`**: (List of strings) Key numerical metrics used for `analyze_resource_usage_patterns` and `analyze_performance_trends`. Both default to `cpu_usage` and `memory_usage`, and the trends also to `response_time`.
*   **`trend_p_value_threshold`**: (Float, default 0.05) The p-value below which a performance trend is considered statistically significant.
*   **`trend_slope_magnitude_threshold`**: (Float, default 0.01) The minimum absolute slope, in change per second, for a performance trend to be 'increasing' or 'decreasing'.
*   **`daily_peak_percentile_threshold`**, **`weekly_peak_percentile_threshold`**, **`monthly_dom_peak_percentile_threshold`**, **`monthly_month_peak_percentile_threshold`**: (Float from 0 to 1, default 0.75 each) Quantile of the hourly, weekday, day-of-month and monthly averages that marks a peak.
*   **`precursor_window`**: (String, default "1h"; for example "30min") Time window (Pandas timedelta string format) before a failure event to analyze for precursors.
*   **`precursor_significance_threshold_pct`**: (Float, default 10) Percentage change in a metric's average before failure (compared to overall average) to be considered a significant precursor.
*   **`sustained_high_usage_percentile`**: (Float, default 0.90) Quantile used to define "high usage" for detecting sustained periods.
*   **`sustained_high_usage_min_points`**: (Integer, default 5) Minimum number of consecutive data points above the high usage threshold to be considered "sustained."
*   **`bottleneck_rules`**: (List of rule objects) Similar to `multi_metric_anomaly_rules` in `telemetry_processor`, but specifically for defining conditions that constitute performance bottlenecks. The operators are `>` and `<` only.

### 3. `rca_estimator_config`

Configures the `SimpleRCAEstimator` within the `RootCauseAnalyzer`.

*   **`rules`**: (Dictionary) Defines the rule-based logic for RCA. It replaces the built-in rules. The threshold of the built-in CPU and memory rules is 0.9, for metrics on a scale from 0 to 1.
    *   Each key names a rule. Each value is an object with `cause`, `recommendation`, `impact_score` (default 0.5), an optional `base_confidence`, and the conditions.
    *   `keywords_all` and `keywords_any`: (Lists of strings) Whole words or phrases to look for in the incident description, ignoring case. A rule with neither list uses its own key as the keyword.
    *   `metrics_thresholds`: (List of objects) Each has `metric` or `metric_contains`, `threshold`, and an `operator`: `>` (the default), `>=`, `<`, `<=` or `==`. When a `metric` that ends in `_avg` is absent from the incident, the name without `_avg` is tried.
    *   `metric_threshold`: (Float) Short form of a single condition: the highest metric whose name contains the rule's key must be above this value.
    *   A rule with keyword and metric conditions matches only when both hold. The `cpu` rule in the example therefore needs the word `cpu` in the description and a metric such as `cpu_usage` above 0.9.
    *   Example:
        ```json
        "cpu": {
            "cause": "CPU Overload",
            "recommendation": "Scale CPU resources or optimize high-CPU processes.",
            "impact_score": 0.7,
            "metric_threshold": 0.9
        }
        ```
*   **`default_confidence`**: (Float, default 0.6) The starting confidence of a triggered rule that sets no `base_confidence` of its own. A rule whose keyword and metric conditions both match gets 0.1 more by default (`multi_condition_confidence_boost`), capped at 0.95.

### 4. `rca_explainer_config`

Passed to the `SimpleRCAExplainer`, which reads no keys from it.

### 5. `feature_engineering`

Configures the `FeatureEngineer` class (`src/Python/predictive/feature_engineering.py`).

*   **`original_numerical_features`**: (List of strings) Numerical columns from the raw dataset to be retained and used as base features.
*   **`original_categorical_features`**: (List of strings) Categorical columns from the raw dataset to be retained.
*   **`statistical_feature_columns`**: (List of strings) Numerical columns on which to generate statistical features (rolling means, lags, etc.). If empty or absent, every numeric column is used.
*   **`rolling_window_sizes`**: (List of integers, default `[5]`) Window sizes for rolling statistical features.
*   **`lags`**: (List of integers, default `[1, 3, 5]`) Lag periods for generating lag features.
*   **`interaction_feature_columns`**: (List of strings) Numerical columns to use for creating interaction features (products, ratios, etc.). If empty or absent, the first two numeric columns are used.
*   **`numerical_nan_fill_strategy`**: ('mean', 'median', 'zero' or a number, default 'mean') Strategy for filling NaNs in numerical columns.
*   **`categorical_nan_fill_strategy`**: ('unknown' or 'mode', default 'unknown') Strategy for filling NaNs in categorical columns. The schema also accepts 'drop', which drops nothing: it fills with the text `drop`.
*   **`feature_selection_k`**: (Integer, at least 1, default 20) Number of top features to select using `SelectKBest`. A value at or above the number of features keeps all of them. When `k_best_features` is present, it is used instead.
*   **`feature_selection_score_func`**: ('f_classif' or 'f_regression', default 'f_classif') Scoring function for `SelectKBest`.

### 6. `model_config`

Configures the `ArcModelTrainer` class (`src/Python/predictive/model_trainer.py`).

*   **`test_split_ratio`**: (Float above 0 and up to 0.5, default 0.2) Proportion of the dataset to allocate to the test set during model training.
*   **`random_state`**: (Integer, default 42) Seed for random operations for reproducibility. A `random_state` inside the settings of one model is not read.
*   **`remediation_update_batch_size`**: (Integer, default 10) Number of buffered remediation samples for a model at which the trainer asks for a retrain.
*   **`features` (nested object, per model type)**:
    *   Example for `health_prediction`:
        ```json
        "health_prediction": {
            "required_features": ["cpu_usage", "memory_usage", "disk_usage", ...], // Column names, used verbatim
            "target_column": "is_healthy",
            "missing_strategy": "mean" // How ArcModelTrainer's prepare_data handles NaNs in those columns
        }
        ```
    *   `required_features`: (List of strings) Used verbatim. `ArcModelTrainer.prepare_data` keeps the columns of the DataFrame it is given whose names match these entries exactly, logs a warning naming any entry the data lacks, and raises `ValueError` when none is present. `ArcModelTrainer` does not run `FeatureEngineer`, so list raw field names that your training data holds; the trainer saves the names it found, and `ArcPredictor` reads those saved names from its input at prediction time (see `docs/Model-Training.md`).
    *   `target_column`: Name of the target variable. Required for `health_prediction` and `failure_prediction`.
    *   `missing_strategy`: NaN handling strategy within `ArcModelTrainer.prepare_data`: `mean`, `median`, `zero` or `dropna`. Required for all three model types; there is no default.
*   **`models` (nested object, per model type)**:
    *   Specifies hyperparameters for scikit-learn models. For `health_prediction`, `algorithm` selects the algorithm and with it the parameter block that is read (`random_forest_params` or `gradient_boosting_params`). `failure_prediction` is always a random forest and `anomaly_detection` always an IsolationForest; their parameters are read directly from the model's object.
    *   Example for `health_prediction`:
        ```json
        "health_prediction": {
            "algorithm": "RandomForestClassifier", // Can be "GradientBoostingClassifier"
            "random_forest_params": {
                "n_estimators": 100,
                "max_depth": 10,
                "class_weight": "balanced"
            },
            "gradient_boosting_params": {
                "n_estimators": 100,
                "learning_rate": 0.1,
                "max_depth": 3,
                "subsample": 0.8
            }
        }
        ```
    *   Example for `anomaly_detection` (IsolationForest):
        ```json
        "anomaly_detection": {
            "n_estimators": 100,
            "contamination": 0.05
        }
        ```
    *   Without `contamination`, scikit-learn's `auto` is used. The schema accepts only a number from 0 to 0.5, so `"auto"` cannot be written in the file.
    *   Example for `failure_prediction`:
        ```json
        "failure_prediction": {
            "n_estimators": 150,
            "max_depth": 12,
            "class_weight": "balanced"
        }
        ```

### 7. `remediation_learner_config`

Configures the `ArcRemediationLearner` class (`src/Python/predictive/ArcRemediationLearner.py`). The shipped file does not have this section, so the defaults apply.

*   **`remediation_learner_context_features`**: (List of strings, default `cpu_usage`, `memory_usage` and `error_count`) Features from the remediation context to store in `success_patterns`.
*   **`max_contexts_per_pattern`**: (Integer, default 10) Number of most recent contexts kept for each pattern.
*   **`retraining_data_threshold`**: (Integer, at least 1, default 50) Number of successful remediations of known errors after which the learner logs a suggestion to retrain.
*   **`success_pattern_threshold`**: (Float from 0.5 to 1, default 0.8) Minimum success rate for a pattern to be considered highly successful.
*   **`success_pattern_min_attempts`**: (Integer, at least 3, default 5) Minimum attempts for a pattern before its success rate is trusted.
*   **`ai_predictor_failure_threshold`**: (Float, default 0.5) Failure probability threshold from `ArcPredictor` above which a remediation might be suggested.
*   **`log_level`**: (Integer, default 20) Logging level for the Remediation Learner: 10 (debug), 20 (info), 30 (warning), 40 (error) or 50 (critical). The schema refuses a level name such as `"INFO"`.


## General Advice

*   **Caution**: Modifying `ai_config.json` can significantly alter the behavior and performance of the AI engine. Changes should be made cautiously and tested.
*   **Component Details**: For a deeper understanding of how each component uses these configurations, refer to `docs/AI-Components.md`.
*   **Iterative Tuning**: Finding optimal configurations, especially for model hyperparameters, feature lists, and thresholds, is an iterative process that typically involves experimentation and validation against your specific data.
*   **Validation and drift samples**: Example validation rules and drift baselines live under `tests/Powershell/fixtures` (see `docs/Validation-Fixtures.md` for structure and authoring tips). Use these as templates when defining environment-specific rules outside the repo.

## Operational Notes: Certificates and Backups

* **Certificates**: The certificate installers default to the LocalMachine store and will fail without administrative privileges. Use `-SkipIfExists` to avoid re-importing present thumbprints and `-ForceImport` to bypass existence checks when you intentionally want to overwrite. Expect warnings/failures in non-admin contexts.
* **Backups**: `Backup-OperationState.ps1` supports `-Compress` and `-KeepUncompressed`; the summary reports `BackupArchive` when compression succeeds. Plan retention with `-MaxBackupVersions` and choose a backup root on a volume with sufficient space; keep uncompressed copies only when you must inspect raw files.
* **Remediation backups**: with `-BackupStateBeforeExecution $true`, `Start-RemediationAction.ps1` backs up only the items the caller passes in `-BackupItems`, using `Backup-OperationState`, after checking that the backup folder can be written. It passes `-BackupCompress`/`-BackupKeepUncompressed` through. If no items are given, the folder cannot be written, or the backup does not report `Success`, the action does not run and the result is `Failed` with a `PolicyRefusal` code.
