# Model Training Guide

## Introduction

The Azure Arc Framework's Python AI engine includes the capability to train custom predictive models for assessing server health, predicting failures, and detecting anomalies. This guide outlines the process, key components involved, and prerequisites for training these models.

The primary goal of the training process is to produce reliable models that can be used by the `ArcPredictor` component for generating insights on new data.

## Key Components Involved

1.  **`FeatureEngineer` (`src/Python/predictive/feature_engineering.py`)**:
    *   **Role**: An optional, offline step that derives extra features from a raw dataset: temporal features, statistical aggregations (like rolling means and lags), and interactions between existing numerical features. `ArcPredictor` does not run it, so it cannot compute those features at prediction time; the supported path trains on raw fields (see Using Trained Models below).
    *   **Configuration**: Highly configurable via the `feature_engineering` section in `src/config/ai_config.json`. This allows you to specify which original features to use, what types of new features to create, parameters for generation (e.g., window sizes for rolling stats, lag periods), NaN handling strategies, and feature selection parameters.
    *   **Output**: Produces a Pandas DataFrame of engineered features and metadata describing them.

2.  **`ArcModelTrainer` (`src/Python/predictive/model_trainer.py`)**:
    *   **Role**: This class orchestrates the actual model training process for different model types (health prediction, failure prediction, anomaly detection).
    *   **Configuration**: Its behavior is primarily driven by the `model_config` section in `src/config/ai_config.json`.
    *   **Key Steps**:
        *   **Data Preparation (`prepare_data` method)**:
            *   Takes an input DataFrame of training data. It does not run `FeatureEngineer`.
            *   Selects the columns named in `model_config.features[model_type].required_features`, by exact name. It logs a warning naming any listed column the data lacks, and raises `ValueError` when none is present.
            *   Handles missing values in the selected columns based on `model_config.features[model_type].missing_strategy`.
            *   Applies `StandardScaler` to numerical features.
            *   Separates the target variable (e.g., `is_healthy`, `will_fail`) for supervised learning tasks.
        *   **Data Splitting**: For supervised models, splits the data into training and testing sets using `train_test_split` (configurable `test_split_ratio` and `random_state`).
        *   **Model Initialization**: Initializes scikit-learn models based on the `algorithm` specified in `model_config.models[model_type]` (e.g., `RandomForestClassifier`, `GradientBoostingClassifier` for health prediction; `IsolationForest` for anomaly detection). Hyperparameters are drawn from the corresponding parameter block (e.g., `random_forest_params`, `gradient_boosting_params`).
        *   **Model Fitting**: Trains the model on the prepared training data.
        *   **Evaluation**: For classification models, logs a `classification_report` and `confusion_matrix` based on the test set. For `IsolationForest`, logs score ranges.
        *   **Artifact Saving (`save_models` method)**: Saves the trained model, the fitted `StandardScaler` instance, and feature information (an ordered list of feature names and their importance scores, if applicable) to a specified output directory. These artifacts are essential for the `ArcPredictor` at inference time.

## Prerequisites for Training

1.  **Python Environment**:
    *   A Python 3.x environment.
    *   Necessary libraries installed, including:
        *   `pandas` (for data manipulation)
        *   `numpy` (for numerical operations)
        *   `scikit-learn` (for feature scaling, encoding, selection, and models like RandomForest, IsolationForest)
        *   `joblib` (for saving/loading model artifacts)
        *   `scipy` (for statistical functions like `linregress` if used in feature engineering or analysis)
    *   These can typically be installed via `pip install pandas numpy scikit-learn joblib scipy`.

2.  **Training Data**:
    *   A dataset (e.g., in CSV format or any other format Pandas can read) containing historical telemetry and operational data from your servers.
    *   **Features**: Columns named exactly as the entries of `model_config.features[model_type].required_features`. These are raw fields: the trainer saves the names it found, and `ArcPredictor` reads those saved names from its input at prediction time.
    *   **Target Variables**: For supervised learning:
        *   Health Prediction: A column indicating health status (e.g., `is_healthy` with values 0 for unhealthy, 1 for healthy).
        *   Failure Prediction: A column indicating impending failure (e.g., `will_fail` with values 0 for no impending failure, 1 for impending failure).
    *   Data quality is crucial; ensure data is as clean as possible, though `ArcModelTrainer` handles NaNs in the selected columns according to `missing_strategy`.

3.  **Configuration File (`src/config/ai_config.json`)**:
    *   A well-defined `ai_config.json` is essential.
    *   The `feature_engineering` section configures `FeatureEngineer`, the optional step above. `invoke_ai_engine.py` still validates it against `src/config/schemas/ai_config.schema.json`.
    *   The `model_config` section must be configured:
        *   `model_config.features[model_type].required_features`: The raw field names, used verbatim (see Data Preparation above).
        *   `model_config.features[model_type].target_column`: Must correctly name your target variable in the dataset.
        *   `model_config.models[model_type]`: Should contain appropriate hyperparameters for the chosen scikit-learn models.

## How to Run Training (Conceptual Workflow)

Currently, the framework does not provide a single, all-encompassing script to run the entire training pipeline for all models. Training is typically performed by a custom Python script that uses the `ArcModelTrainer` class. Here's a conceptual example of what such a script might do:

```python
import pandas as pd
from Python.common.ai_config_loader import AIConfig # Assuming you have a config loader
from Python.predictive.model_trainer import ArcModelTrainer
import os

# --- Configuration ---
# 1. Load AI Configuration
# (Replace with actual loading mechanism for ai_config.json)
# For example, if AIConfig.load() returns the full dict:
# config_data = AIConfig.load("src/config/ai_config.json")
# Or, load JSON directly:
import json
with open("src/config/ai_config.json", 'r') as f:
    config_data = json.load(f)

ai_components_config = config_data.get("aiComponents", {})
model_trainer_config = ai_components_config.get("model_config", {})
output_model_directory = "trained_models" # Define your output directory

# Create output directory if it doesn't exist
os.makedirs(output_model_directory, exist_ok=True)

# --- Data Loading ---
# 2. Load Raw Training Data
raw_training_data_path = "path/to/your/training_data.csv"
# This CSV holds the raw fields that required_features names, plus the target columns
raw_df = pd.read_csv(raw_training_data_path)

# --- Optional: FeatureEngineer ---
# FeatureEngineer (src/Python/predictive/feature_engineering.py) is an optional, offline step.
# ArcPredictor does not run it, so a model trained on engineered features would not receive
# them at prediction time unless the prediction input already carries them. This example
# trains on the raw fields.

# --- Model Training ---
# 3. Instantiate ArcModelTrainer
# Its prepare_data selects the columns named in
# model_config.features[model_type].required_features from the DataFrame passed to it,
# by exact name. Make sure raw_df has those columns and each model's target_column.
trainer = ArcModelTrainer(config=model_trainer_config)

# 4. Call Training Methods
print("Training Health Prediction Model...")
trainer.train_health_prediction_model(raw_df)

print("Training Failure Prediction Model...")
trainer.train_failure_prediction_model(raw_df)

print("Training Anomaly Detection Model...")
trainer.train_anomaly_detection_model(raw_df)  # No target column needed

# 5. Save Models
trainer.save_models(output_model_directory)

print(f"Models, scalers, and feature information saved to: {output_model_directory}")
```

**Important Note on Feature Lists:** `model_config.features[model_type].required_features` is used verbatim in training. The trainer saves the names it found, and `ArcPredictor` reads those saved names from the prediction input, so list raw field names that both carry. `ArcPredictor` does not run `FeatureEngineer`.

## Output Artifacts

When `ArcModelTrainer.save_models()` is called, it saves the following for each trained model type (e.g., `health_prediction`):

    *   **`[model_type]_model.pkl`**: The trained scikit-learn model object itself (e.g., a `RandomForestClassifier` or `GradientBoostingClassifier`).
*   **`[model_type]_scaler.pkl`**: The fitted `StandardScaler` object used for this model's features.
*   **`[model_type]_feature_importance.pkl`**: A Python dictionary containing:
    *   `'names'`: An ordered list of feature names that the model was trained on. This order is crucial for consistent feature preparation at prediction time.
        *   `'importances'`: A list of feature importance scores corresponding to the feature names (if the model algorithm supports feature importances, like RandomForest or GradientBoosting). For models like IsolationForest, this might be `None`.
        *   `'algorithm'`: A string specifying the algorithm used for training (e.g., `"RandomForestClassifier"`, `"GradientBoostingClassifier"`).

## Using Trained Models

Once models are trained and these artifacts are saved, the `ArcPredictor` class can be initialized with the directory containing these artifacts. `ArcPredictor` loads the models, scalers and feature information. For each prediction it reads every feature name saved in `[model_type]_feature_importance.pkl` from the input, by exact name and in the saved order, uses 0.0 for a value that is missing, NaN or not finite, or a string that does not convert to a number, and then applies the saved `StandardScaler`. It does not run `FeatureEngineer`.
