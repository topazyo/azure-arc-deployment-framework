import numbers
import pandas as pd
import numpy as np
from typing import Dict, List, Any, Optional, Tuple
from datetime import datetime, timedelta
from sklearn.preprocessing import StandardScaler
from sklearn.decomposition import PCA
from scipy.fft import rfft, rfftfreq
from scipy.stats import linregress
from ..common.logging_config import get_logger


class TelemetryProcessor:
    """Processes raw telemetry data into a structured format."""

    def __init__(self, config: Dict[str, Any]):
        """Initializes TelemetryProcessor with configuration."""
        self.config = config
        self.scaler = StandardScaler()
        self.pca = PCA(n_components=0.95)  # Preserve 95% of variance
        self.setup_logging()

    def setup_logging(self):
        """Get the class logger from the shared logging configuration."""
        self.logger = get_logger('TelemetryProcessor')

    def process_telemetry(
            self, telemetry_data: Dict[str, Any]) -> Dict[str, Any]:
        """Process raw telemetry data into structured insights."""
        try:
            if telemetry_data is None:
                raise ValueError("telemetry_data must not be None")
            if isinstance(telemetry_data, list) and len(telemetry_data) == 0:
                raise ValueError("telemetry_data must not be empty")

            # Convert raw data to DataFrame
            df = self._prepare_data(telemetry_data)

            if df.empty:
                raise ValueError("telemetry_data produced an empty DataFrame")

            non_ts_cols = [c for c in df.columns if c != 'timestamp']
            if not non_ts_cols:
                raise ValueError("telemetry_data is missing metric columns")

            expected_metric_cols = {
                'cpu_usage', 'cpu_usage_avg',
                'memory_usage', 'memory_usage_avg',
                'disk_usage', 'disk_io_avg',
                'network_latency',
                'error_count', 'error_count_sum', 'error_rate',
                'warning_count',
                'request_count',
                'response_time', 'response_time_avg', 'response_time_p95'
            }
            if not any(col in expected_metric_cols for col in df.columns):
                raise ValueError(
                    "telemetry_data does not contain any supported metric columns")

            # Extract features
            features = self._extract_features(df)

            flattened_features = self._flatten_features_for_detection(
                features, df)

            # Detect anomalies
            anomalies = self._detect_anomalies(flattened_features)

            # Analyze trends
            trends = self._analyze_trends(df)

            # Generate insights
            insights = self._generate_insights(features, anomalies, trends)

            return {
                # A cleaned, NaN-free telemetry DataFrame (preferred by tests)
                'processed_data': df,
                # Feature dictionaries for downstream analysis/serialization
                'features': features,
                'flattened_features': flattened_features,
                'anomalies': anomalies,
                'trends': trends,
                'insights': insights,
                'timestamp': datetime.now().isoformat()
            }

        except Exception as e:
            self.logger.error(f"Telemetry processing failed: {str(e)}")
            raise

    def _prepare_data(self, telemetry_data: Dict[str, Any]) -> pd.DataFrame:
        """Prepare and clean telemetry data."""
        try:
            # Convert to DataFrame
            df = pd.DataFrame(telemetry_data)
            if 'timestamp' in df.columns:
                self._check_timestamps(df['timestamp'])

            # Handle missing values
            df = self._handle_missing_values(df)

            # Convert timestamps
            if 'timestamp' in df.columns:
                df['timestamp'] = pd.to_datetime(
                    df['timestamp'], utc=True)

            # Remove duplicates
            df = df.drop_duplicates()

            # Sort by timestamp if available
            if 'timestamp' in df.columns:
                df = df.sort_values('timestamp')

            return df

        except Exception as e:
            self.logger.error(f"Data preparation failed: {str(e)}")
            raise

    @staticmethod
    def _check_timestamps(stamps: pd.Series) -> None:
        """Refuse a number, which does not carry its unit, and a missing value outside a datetime column."""
        missing = stamps.isna()
        if any(isinstance(value, (numbers.Number, np.bool_)) for value in stamps[~missing]):
            raise ValueError("timestamp must be a date string or a datetime, not a number")
        if missing.any() and not pd.api.types.is_datetime64_any_dtype(stamps):
            raise ValueError(f"timestamp is missing in {int(missing.sum())} row(s)")

    def _handle_missing_values(self, df: pd.DataFrame) -> pd.DataFrame:
        """Handle missing values in telemetry data."""
        try:
            self.logger.info("Handling missing values...")
            numerical_strategy = self.config.get(
                'numerical_nan_fill_strategy', 'mean')
            categorical_fill = self.config.get(
                'categorical_nan_fill_strategy', 'unknown')

            for col in df.select_dtypes(include=np.number).columns:
                if numerical_strategy == 'median':
                    fill_value = df[col].median()
                elif numerical_strategy == 'zero':
                    fill_value = 0
                else:
                    fill_value = df[col].mean()

                if pd.isna(fill_value):
                    fill_value = 0
                df[col] = df[col].fillna(fill_value)
                self.logger.debug(
                    f"Filled NaNs in numerical column '{col}' with {numerical_strategy}: {fill_value}")

            for col in df.select_dtypes(include='object').columns:
                df[col] = df[col].fillna(categorical_fill)
                self.logger.debug(
                    f"Filled NaNs in categorical column '{col}' with '{categorical_fill}'")

            # Also handle potential NaNs in boolean columns if any, fill with
            # False or mode
            for col in df.select_dtypes(include='bool').columns:
                fill_value = False
                df[col] = df[col].fillna(fill_value)
                self.logger.debug(
                    f"Filled NaNs in boolean column '{col}' with {fill_value}")

            return df
        except Exception as e:
            self.logger.error(f"Missing value handling failed: {str(e)}")
            raise

    def _extract_features(self, df: pd.DataFrame) -> Dict[str, Any]:
        """Extract relevant features from telemetry data."""
        features: Dict[str, Any] = {}

        try:
            def _col(*names: str) -> Optional[str]:
                for name in names:
                    if name in df.columns:
                        return name
                return None

            time_axis = pd.Series(np.arange(len(df)))

            # Performance metrics
            cpu_col = _col('cpu_usage', 'cpu_usage_avg')
            if cpu_col:
                features['cpu'] = {
                    'average': df[cpu_col].mean(),
                    'max': df[cpu_col].max(),
                    # Trend calculation requires a time axis, pass it if
                    # available
                    'trend': self._calculate_trend(df[cpu_col], time_axis)
                }

            mem_col = _col('memory_usage', 'memory_usage_avg')
            if mem_col:
                features['memory'] = {
                    'average': df[mem_col].mean(),
                    'max': df[mem_col].max(),
                    'trend': self._calculate_trend(df[mem_col], time_axis)
                }

            # Error metrics
            err_col = _col('error_count', 'error_count_sum')
            if err_col:
                features['errors'] = {
                    'total': df[err_col].sum(),
                    'trend': self._calculate_trend(df[err_col], time_axis)
                }

            # Network metrics
            if 'network_latency' in df.columns:
                features['network'] = {
                    'average_latency': df['network_latency'].mean(),
                    'max_latency': df['network_latency'].max(),
                    'trend': self._calculate_trend(
                        df['network_latency'],
                        time_axis)}

            features['derived'] = self._calculate_derived_features(df)
            return features

        except Exception as e:
            self.logger.error(f"Feature extraction failed: {str(e)}")
            raise

    def _prepare_feature_matrix(self, features: Dict[str, Any]):
        """Prepare feature matrix for anomaly detection.

        Supports two calling conventions used across the test suite:
        - Legacy: nested dict like {'cpu': {'average': ...}, 'memory': ..., 'errors': ...} -> returns np.ndarray
                - Modern: flat dict of numeric feature_name->value and config['anomaly_detection_features']
                    -> returns (np.ndarray, feature_names)
        """
        try:
            # Legacy path: nested features
            if isinstance(features, dict) and any(isinstance(v, dict)
                                                  for v in features.values()):
                cpu_avg = float(
                    features.get(
                        'cpu',
                        {}).get(
                        'average',
                        0.0) or 0.0)
                mem_avg = float(
                    features.get(
                        'memory',
                        {}).get(
                        'average',
                        0.0) or 0.0)
                err_total = float(
                    features.get(
                        'errors',
                        {}).get(
                        'total',
                        0.0) or 0.0)
                return np.array([[cpu_avg, mem_avg, err_total]])

            flattened_features: Dict[str, Any] = features if isinstance(
                features, dict) else {}

            self.logger.info(
                "Preparing feature matrix from flattened_features...")
            feature_values = []
            feature_names_used = []

            # Get the list of features to use for anomaly detection from config
            # If not specified, it defaults to an empty list, meaning no
            # features will be selected.
            configured_feature_list = self.config.get(
                'anomaly_detection_features', [])
            if not configured_feature_list:
                self.logger.warning(
                    "No features configured in 'anomaly_detection_features'. Feature matrix will be empty.")
                return None, []

            for feature_name in configured_feature_list:
                value = flattened_features.get(feature_name)
                if value is None:
                    self.logger.warning(
                        f"Feature '{feature_name}' not found in flattened_features. Using 0 as default.")
                    # Default value for missing configured features
                    feature_values.append(0.0)
                elif isinstance(value, (int, float)) and not np.isnan(value) and not np.isinf(value):
                    feature_values.append(float(value))
                else:
                    self.logger.warning(
                        f"Invalid value for feature '{feature_name}': {value}. Using 0 as default.")
                    # Default for non-numeric or NaN/Inf values
                    feature_values.append(0.0)
                feature_names_used.append(feature_name)

            if not feature_values:
                self.logger.warning(
                    "No numerical features extracted for the feature matrix based on configuration.")
                return None, []

            self.logger.debug(
                f"Prepared feature matrix with {len(feature_names_used)} features: {feature_names_used}")
            # Return 2D array (1 sample, N features)
            return np.array([feature_values]), feature_names_used
        except Exception as e:
            self.logger.error(f"Feature matrix preparation failed: {str(e)}")
            return None, []

    def _get_anomalous_features(self,
                                feature_vector: np.ndarray,
                                feature_names: List[str]
                                ) -> Dict[str, Any]:
        """Returns a dictionary of feature_name: value for the anomalous feature vector."""
        try:
            self.logger.info(
                "Extracting feature values for the anomalous sample...")
            if len(feature_vector) != len(feature_names):
                self.logger.error(
                    "Mismatch between feature vector length and feature names length.")
                return {
                    "error": "Feature name/value mismatch during anomalous feature extraction."}

            anomalous_feature_values = {}
            for i, name in enumerate(feature_names):
                anomalous_feature_values[name] = feature_vector[i]

            self.logger.debug(
                f"Anomalous feature values: {anomalous_feature_values}")
            return anomalous_feature_values
        except Exception as e:
            self.logger.error(
                f"Anomalous feature value extraction failed: {str(e)}")
            return {"error": str(e)}

    def _detect_anomalies(
            self, extracted_features: Dict[str, Any]) -> Dict[str, Any]:
        """Detect anomalies in telemetry data using the prepared feature matrix."""
        anomalies = {
            'detected': False,
            'details': []
        }

        try:
            prepared = self._prepare_feature_matrix(extracted_features)
            if isinstance(prepared, tuple):
                feature_matrix, feature_names_used = prepared
            else:
                feature_matrix = prepared
                if isinstance(
                        feature_matrix,
                        np.ndarray) and feature_matrix.ndim == 2 and feature_matrix.shape[1] == 3:
                    feature_names_used = [
                        "cpu_average", "memory_average", "error_total"]
                elif isinstance(feature_matrix, np.ndarray) and feature_matrix.ndim == 2:
                    feature_names_used = [
                        f"f{i}" for i in range(
                            feature_matrix.shape[1])]
                else:
                    feature_names_used = []

            if feature_matrix is None or feature_matrix.size == 0:
                self.logger.warning(
                    "Skipping anomaly detection due to empty or invalid feature matrix.")
                anomalies['details'].append(
                    {"error": "Feature matrix could not be prepared."})
                return anomalies

            if feature_matrix.shape[0] < 2:
                self.logger.warning(
                    "Skipping anomaly detection: it compares samples with each other and there is only one.")
                anomalies['status'] = 'insufficient_samples'
                return anomalies

            # Fit the scaler and PCA only if they haven't been fitted, or if fitting per batch is intended.
            # For now, let's assume fit_transform for simplicity, implying they are refitted each call.
            # In production, scalers/PCA should be fitted on a representative
            # training set and then only transform used.
            scaled_features = self.scaler.fit_transform(feature_matrix)

            if scaled_features.shape[0] == 0:
                self.logger.warning("Scaled features are empty. Skipping PCA.")
                pca_features = scaled_features
            elif (
                isinstance(self.pca.n_components, float)
                and self.pca.n_components < 1.0
                and scaled_features.shape[1] < 2
            ):
                self.logger.warning(
                    f"PCA n_components is {self.pca.n_components} but only {scaled_features.shape[1]} "
                    f"feature(s) available. Skipping PCA."
                )
                pca_features = scaled_features
            elif isinstance(self.pca.n_components, int) and self.pca.n_components > scaled_features.shape[1]:
                self.logger.warning(
                    f"PCA n_components ({self.pca.n_components}) is greater than number of features "
                    f"({scaled_features.shape[1]}). Adjusting n_components."
                )
                # Adjust n_components
                self.pca.n_components = scaled_features.shape[1]
                pca_features = self.pca.fit_transform(scaled_features)
            else:
                pca_features = self.pca.fit_transform(scaled_features)

            if pca_features.size == 0:
                self.logger.warning(
                    "PCA features are empty, skipping Mahalanobis distance calculation.")
                anomalies['details'].append(
                    {"error": "PCA resulted in empty features."})
                return anomalies

            distances = self._calculate_mahalanobis_distance(pca_features)

            # Use a configured percentile or a default if not specified
            anomaly_threshold_percentile = self.config.get(
                'anomaly_threshold_percentile', 95.0)
            threshold_value = np.percentile(
                distances, anomaly_threshold_percentile)

            anomaly_indices = np.where(distances > threshold_value)[0]

            if len(anomaly_indices) > 0:
                anomalies['detected'] = True
                # The detail describes the first anomalous row, the one whose score is reported.
                anomalous_feature_values = self._get_anomalous_features(
                    feature_matrix[anomaly_indices[0]],
                    feature_names_used
                )
                anomalies['details'].append({
                    # Assuming one anomaly for now
                    'distance_score': float(distances[anomaly_indices[0]]),
                    'threshold_value': float(threshold_value),
                    'anomalous_feature_values': anomalous_feature_values
                })
            return anomalies
        except Exception as e:
            self.logger.error(
                f"Anomaly detection failed: {str(e)}", exc_info=True)
            return {'detected': False, 'details': [{'error': str(e)}]}

    def _calculate_period_trends(
            self, df_period: pd.DataFrame) -> Dict[str, Any]:
        """Calculate trends for specified numerical columns in a given DataFrame period."""
        try:
            self.logger.info(
                f"Calculating period trends for a dataframe with shape {df_period.shape}...")
            trends = {}
            if df_period.empty:
                self.logger.warning(
                    "Input DataFrame for period trends is empty.")
                return trends

            if 'timestamp' not in df_period.columns:
                self.logger.warning(
                    "Timestamp column not found for period trend calculation. Trends will be calculated against index.")
                # Create a numeric time axis based on index if timestamp is
                # missing
                time_numeric = np.arange(len(df_period))
            else:
                df_period = df_period.sort_values(
                    by='timestamp')  # Ensure data is sorted
                # In hours, so that slopes and trend_slope_threshold are per
                # hour
                time_numeric = (
                    df_period['timestamp'] -
                    df_period['timestamp'].min()).dt.total_seconds() / 3600

            # Determine which features to calculate trends for
            trend_feature_list = self.config.get('trend_features', [])
            if not trend_feature_list:  # If empty, use all numerical columns
                trend_feature_list = df_period.select_dtypes(
                    include=np.number).columns.tolist()

            for col_name in trend_feature_list:
                if col_name not in df_period.columns:
                    self.logger.warning(
                        f"Trend feature '{col_name}' not found in DataFrame. Skipping.")
                    continue
                if not pd.api.types.is_numeric_dtype(df_period[col_name]):
                    self.logger.warning(
                        f"Trend feature '{col_name}' is not numeric. Skipping.")
                    continue

                series_data = df_period[col_name]

                # Align time_numeric and current column data, removing NaNs
                # from both
                valid_indices = pd.Series(
                    time_numeric).notna() & series_data.notna()

                distinct_times = pd.Series(time_numeric)[valid_indices].nunique()
                # linregress needs 3 points for a meaningful p-value and 2 distinct times for a slope
                if valid_indices.sum() < 3 or distinct_times < 2:
                    trends[col_name] = {
                        'slope': 0.0,
                        'intercept': 0.0,
                        'r_value': 0.0,
                        'p_value': 1.0,
                        'stderr': 0.0,
                        'significant': False,
                        'direction': 'stable'}
                    self.logger.debug(
                        f"Skipping trend for column '{col_name}' due to insufficient data points "
                        f"(rows: {valid_indices.sum()}, distinct times: {distinct_times})."
                    )
                    continue

                current_time_numeric = time_numeric[valid_indices]
                current_col_data = series_data[valid_indices]

                try:
                    slope, intercept, r_value, p_value, stderr = linregress(
                        current_time_numeric, current_col_data)

                    direction = 'stable'
                    # Use a threshold for slope magnitude to determine if trend
                    # is increasing/decreasing
                    slope_threshold = self.config.get(
                        'trend_slope_threshold', 0.05)
                    if slope > slope_threshold:
                        direction = 'increasing'
                    elif slope < -slope_threshold:
                        direction = 'decreasing'

                    p_value_threshold = self.config.get(
                        'trend_p_value_threshold', 0.05)
                    significant = p_value < p_value_threshold

                    trends[col_name] = {
                        'slope': float(slope),
                        'intercept': float(intercept),
                        'r_value': float(r_value),
                        'p_value': float(p_value),
                        'stderr': float(stderr),
                        'significant': significant,
                        'direction': direction
                    }
                    self.logger.debug(
                        f"Calculated trend for column '{col_name}': {trends[col_name]}")
                except Exception as e_linregress:
                    self.logger.error(
                        f"Linregress failed for column '{col_name}': {str(e_linregress)}")
                    trends[col_name] = {
                        'slope': 0.0,
                        'intercept': 0.0,
                        'r_value': 0.0,
                        'p_value': 1.0,
                        'stderr': 0.0,
                        'significant': False,
                        'direction': 'stable'}
            return trends
        except Exception as e:
            self.logger.error(
                f"Period trend calculation failed: {str(e)}", exc_info=True)
            return {}

    def _analyze_trends(self, df: pd.DataFrame) -> Dict[str, Any]:
        """Analyze trends in telemetry data."""
        # Removed duplicate docstring and initial trends definition.
        # The trends dictionary is initialized before the main try block.
        trends = {
            'short_term': {},  # Default empty dict
            'long_term': {},  # Default empty dict
            'patterns': {}
        }
        try:
            if 'timestamp' not in df.columns:
                self.logger.warning(
                    "Timestamp column missing, cannot perform time-based trend analysis.")
                trends['patterns'] = self._identify_patterns(df)
                return trends

            # Both windows run back from the newest row, not from the clock
            latest = df['timestamp'].max()
            short_term_hours = self.config.get('trend_short_term_hours', 1)
            long_term_days = self.config.get('trend_long_term_days', 1)

            short_term_df = df[df['timestamp'] > latest -
                               timedelta(hours=short_term_hours)]
            if not short_term_df.empty:
                trends['short_term'] = self._calculate_period_trends(
                    short_term_df)
            else:
                self.logger.info("No data for short-term trend analysis.")

            long_term_df = df[df['timestamp'] >
                              latest - timedelta(days=long_term_days)]
            if not long_term_df.empty:
                trends['long_term'] = self._calculate_period_trends(
                    long_term_df)
            else:
                self.logger.info("No data for long-term trend analysis.")

            # _identify_patterns is called by process_telemetry, which is fine.
            # If _analyze_trends was meant to also return patterns, it would call _identify_patterns(df) here.
            # For now, _analyze_trends only returns 'short_term' and 'long_term' trend calculations.
            # The 'patterns' key in the main output of process_telemetry will
            # be populated by a separate call to _identify_patterns.

            trends['patterns'] = self._identify_patterns(df)
            return trends
        except Exception as e:
            self.logger.error(
                f"Trend analysis failed: {str(e)}", exc_info=True)
            return trends  # Return default empty trends on error

    def _generate_anomaly_insights(
            self, anomalies_data: Dict[str, Any]) -> List[Dict[str, Any]]:
        """Generate insights from detected anomalies."""
        insights = []
        try:
            self.logger.info("Generating anomaly insights...")
            if anomalies_data.get('detected'):
                for detail in anomalies_data.get('details', []):
                    if "error" in detail:
                        insights.append({
                            'type': 'anomaly_error',
                            'priority': 'medium',
                            'message': 'Error during anomaly detection process.',
                            'details': detail["error"]
                        })
                        continue

                    # Using the revised _get_anomalous_features output
                    feature_values = detail.get('anomalous_feature_values', {})
                    feature_summary = ", ".join(
                        [f"{name}  ({value: .2f}) "
                         if isinstance(value, float) else f"{name}  ({value}) "
                         for name, value in feature_values.items()])

                    insights.append(
                        {
                            'type': 'anomaly',
                            'priority': 'high',
                            'message':
                            f"Anomaly detected with score {detail.get('distance_score', 0):.2f} "
                            f"(threshold: {detail.get('threshold_value', 0):.2f}).",
                            'details':
                            f"Contributing feature values: {feature_summary if feature_summary else 'N/A'}. "
                            f"Raw data: {feature_values}"})
            return insights
        except Exception as e:
            self.logger.error(
                f"Anomaly insight generation failed: {str(e)}", exc_info=True)
            return [{'type': 'error',
                     'priority': 'high',
                     'message': 'Anomaly insight generation failed',
                     'details': str(e)}]

    def _generate_trend_insights(
            self, trends_data: Dict[str, Any]) -> List[Dict[str, Any]]:
        """Generate insights from trend analysis using p-value for significance."""
        insights = []
        try:
            self.logger.info("Generating trend insights...")
            p_value_threshold = self.config.get(
                'trend_p_value_threshold', 0.05)

            for period_type, period_trends in trends_data.items():
                if not isinstance(period_trends, dict):
                    continue
                for feature, trend_info in period_trends.items():
                    if not isinstance(trend_info, dict):
                        continue

                    # Check for significance using p-value
                    if trend_info.get(
                            'p_value', 1.0) < p_value_threshold and trend_info.get(
                            'direction') != 'stable':
                        insights.append({
                            'type': 'trend',
                            'priority': 'medium',
                            'component': feature,
                            'period': period_type,
                            'message': (
                                f"Significant {trend_info['direction']} trend detected for '{feature}' in "
                                f"{period_type.replace('_', ' ')}."
                            ),
                            'details': (
                                f"Slope: {trend_info.get('slope'):.3f}, "
                                        f"R-value: {trend_info.get('r_value'):.2f}, "
                                        f"P-value: {trend_info.get('p_value'):.3g}, "
                                        f"Stderr: {trend_info.get('stderr'):.3f}")
                        })
            return insights
        except Exception as e:
            self.logger.error(
                f"Trend insight generation failed: {str(e)}", exc_info=True)
            return [{'type': 'error',
                     'priority': 'high',
                     'message': 'Trend insight generation failed',
                     'details': str(e)}]

    def _generate_insights(
        self,
        # 'features' here is the flat dictionary from _extract_features
        extracted_features: Dict[str, Any],
        anomalies_result: Dict[str, Any],
        trends_result: Dict[str, Any]
    ) -> List[Dict[str, Any]]:
        """Generate actionable insights from analyzed data."""
        insights = []
        try:
            # Performance insights (can still use parts of extracted_features
            # if needed, e.g., direct averages)
            insights.extend(
                self._generate_performance_insights(extracted_features))

            # Anomaly insights
            if anomalies_result.get('detected', False):
                insights.extend(
                    self._generate_anomaly_insights(anomalies_result))

            # Trend insights
            insights.extend(self._generate_trend_insights(trends_result))

            # Pattern insights (if _identify_patterns returns insights directly)
            # Or, process output of _identify_patterns to generate insights here.
            # For now, assuming _identify_patterns's output might be directly
            # usable or processed elsewhere.

            return insights

        except Exception as e:
            self.logger.error(
                f"Insight generation failed: {str(e)}", exc_info=True)
            return [{'type': 'error',
                     'priority': 'high',
                     'message': 'Insight generation failed',
                     'details': str(e)}]

    def _calculate_trend(self, series: pd.Series,
                         time_numeric: pd.Series) -> Dict[str, Any]:
        """Calculate trend statistics for a time series against a numeric time axis.
        This is a helper and might be deprecated if _calculate_period_trends directly uses linregress.
        For now, keeping it as polyfit based if _calculate_period_trends logic is complex.
        Given the new _calculate_period_trends uses linregress, this specific _calculate_trend
        might become redundant or be refactored to also use linregress if kept.
        Let's assume _calculate_period_trends is the primary method using linregress.
        This method can be removed or updated. For now, let's update it to match linregress for consistency
        if it were to be used by other parts of _extract_features (which it is currently).
        """
        if len(series) < 2 or len(time_numeric) < 2 or len(
                series) != len(time_numeric):
            return {
                'slope': 0.0,
                'intercept': 0.0,
                'r_value': 0.0,
                'p_value': 1.0,
                'stderr': 0.0,
                'significant': False,
                'direction': 'stable'}

        try:
            slope, intercept, r_value, p_value, stderr = linregress(
                time_numeric, series)
            direction = 'stable'
            slope_threshold = self.config.get('trend_slope_threshold', 0.05)
            if slope > slope_threshold:
                direction = 'increasing'
            elif slope < -slope_threshold:
                direction = 'decreasing'

            p_value_threshold = self.config.get(
                'trend_p_value_threshold', 0.05)
            significant = p_value < p_value_threshold

            return {
                'slope': float(slope),
                'intercept': float(intercept),
                'r_value': float(r_value),
                'p_value': float(p_value),
                'stderr': float(stderr),
                'significant': significant,
                'direction': direction
            }
        except Exception as e:
            self.logger.error(
                f"Error in _calculate_trend for series of length {len(series)}: {e}", exc_info=True)
            return {
                'slope': 0.0,
                'intercept': 0.0,
                'r_value': 0.0,
                'p_value': 1.0,
                'stderr': 0.0,
                'significant': False,
                'direction': 'stable'}

    def _calculate_mahalanobis_distance(
            self, features: np.ndarray) -> np.ndarray:
        """Calculate Mahalanobis distance for anomaly detection."""
        if features.ndim == 1:  # Handle 1D array case by reshaping
            features = features.reshape(-1, 1)
        if features.shape[0] < 2:  # Not enough samples to calculate covariance robustly
            self.logger.warning(
                "Not enough samples for Mahalanobis distance, returning zero distances.")
            return np.zeros(features.shape[0])

        try:
            # rowvar=False as features are column vectors
            # np.cov returns a 0-d array for a single column
            covariance = np.atleast_2d(np.cov(features, rowvar=False))

            # Check for singularity before inverting
            if np.linalg.matrix_rank(covariance) < covariance.shape[0]:
                self.logger.warning(
                    "Covariance matrix is singular, using pseudo-inverse.")
                inv_covariance = np.linalg.pinv(covariance)
            else:
                inv_covariance = np.linalg.inv(covariance)

            mean = np.mean(features, axis=0)

            distances = []
            for row in features:
                diff = row - mean
                # Ensure diff is 1D for dot product consistency
                diff = diff.flatten()
                distance = np.sqrt(
                    diff.dot(inv_covariance).dot(
                        diff.T))  # Use diff.T for correct dimensions
                distances.append(distance)

            return np.array(distances)
        except np.linalg.LinAlgError as e:
            self.logger.error(
                f"Linear algebra error in Mahalanobis calculation: {str(e)}. Returning zero distances.")
            return np.zeros(features.shape[0])
        except Exception as e:
            self.logger.error(
                f"Unexpected error in Mahalanobis calculation: {str(e)}. Returning zero distances.")
            return np.zeros(features.shape[0])

    def _detect_periodic_patterns(self, df: pd.DataFrame) -> Dict[str, Any]:
        """Detect periodic patterns in numerical columns of telemetry data using FFT."""
        try:
            self.logger.info("Detecting periodic patterns...")
            df_sorted, median_time_diff_seconds = self._prepare_fft_frame(df)
            if df_sorted is None:
                return {}

            sampling_rate = 1.0 / median_time_diff_seconds
            patterns = {}
            for col_name in self._get_fft_feature_list(df_sorted):
                top_periods_for_col = self._analyze_fft_periods_for_column(
                    df_sorted,
                    col_name,
                    sampling_rate,
                    median_time_diff_seconds,
                )
                if top_periods_for_col:
                    patterns[col_name] = top_periods_for_col
                    self.logger.debug(
                        f"Detected periodic patterns for column '{col_name}': {top_periods_for_col}")
            return patterns
        except Exception as e:
            self.logger.error(
                f"Periodic pattern detection failed: {str(e)}", exc_info=True)
            return {}

    def _prepare_fft_frame(
            self, df: pd.DataFrame) -> Tuple[Optional[pd.DataFrame], Optional[float]]:
        """Prepare sorted telemetry data and sampling interval for FFT analysis."""
        if df.empty:
            self.logger.warning(
                "DataFrame is empty for periodic pattern detection.")
            return None, None
        if 'timestamp' not in df.columns:
            self.logger.warning(
                "Timestamp column is missing for periodic pattern detection. Skipping FFT analysis.")
            return None, None

        df_sorted = df.sort_values(by='timestamp').reset_index(drop=True)
        time_diffs = df_sorted['timestamp'].diff().dt.total_seconds()
        if len(time_diffs) < 2:
            self.logger.warning(
                "Not enough data points to determine sampling rate for FFT.")
            return None, None

        median_time_diff_seconds = time_diffs.iloc[1:].median()
        if pd.isna(median_time_diff_seconds) or median_time_diff_seconds <= 1e-6:
            self.logger.warning(
                f"Invalid or zero median sampling interval ({median_time_diff_seconds}s) for FFT. Skipping.")
            return None, None

        return df_sorted, float(median_time_diff_seconds)

    def _get_fft_feature_list(self, df_sorted: pd.DataFrame) -> List[str]:
        """Resolve the list of numeric columns to analyze with FFT."""
        fft_feature_list = self.config.get('fft_features', [])
        if fft_feature_list:
            return fft_feature_list
        return df_sorted.select_dtypes(include=np.number).columns.tolist()

    def _analyze_fft_periods_for_column(
            self,
            df_sorted: pd.DataFrame,
            col_name: str,
            sampling_rate: float,
            median_time_diff_seconds: float) -> List[Dict[str, Any]]:
        """Analyze a single numeric column for dominant FFT periods."""
        if col_name not in df_sorted.columns or not pd.api.types.is_numeric_dtype(
                df_sorted[col_name]):
            self.logger.debug(
                f"Skipping FFT for non-numeric or missing column: {col_name}")
            return []

        series_data = df_sorted[col_name].fillna(df_sorted[col_name].mean()).values
        if len(series_data) < 3:
            self.logger.debug(
                f"Skipping FFT for column '{col_name}' due to insufficient data points ({len(series_data)}).")
            return []

        frequencies, magnitudes, sample_count = self._compute_fft_spectrum(
            series_data,
            sampling_rate,
        )
        if len(magnitudes) == 0:
            return []

        return self._extract_dominant_periods(
            frequencies,
            magnitudes,
            sample_count,
            median_time_diff_seconds,
        )

    @staticmethod
    def _compute_fft_spectrum(
            series_data: np.ndarray,
            sampling_rate: float) -> Tuple[np.ndarray, np.ndarray, int]:
        """Compute the usable FFT frequency and magnitude arrays for a series."""
        sample_count = len(series_data)
        yf = rfft(series_data - np.mean(series_data))
        xf = rfftfreq(sample_count, 1 / sampling_rate)
        idx_start = 1 if (len(xf) > 0 and xf[0] == 0) else 0
        if len(xf) <= idx_start or len(yf) <= idx_start:
            return np.array([]), np.array([]), sample_count
        return xf[idx_start:], np.abs(yf[idx_start:]), sample_count

    def _extract_dominant_periods(
            self,
            frequencies: np.ndarray,
            magnitudes: np.ndarray,
            sample_count: int,
            median_time_diff_seconds: float) -> List[Dict[str, Any]]:
        """Extract dominant periods from FFT magnitudes using configured thresholds."""
        num_top_frequencies = self.config.get('fft_num_top_frequencies', 3)
        dominant_indices = np.argsort(
            magnitudes
        )[-min(num_top_frequencies, len(magnitudes)):][::-1]

        min_amplitude_threshold = self.config.get(
            'fft_min_amplitude_threshold', 0.1)
        min_meaningful_period = 2 * median_time_diff_seconds
        max_meaningful_period = (sample_count / 2) * median_time_diff_seconds

        top_periods_for_col = []
        for index in dominant_indices:
            dominant_period = self._build_periodic_pattern_entry(
                frequencies[index],
                magnitudes[index],
                sample_count,
                min_meaningful_period,
                max_meaningful_period,
                min_amplitude_threshold,
            )
            if dominant_period is not None:
                top_periods_for_col.append(dominant_period)
        return top_periods_for_col

    @staticmethod
    def _build_periodic_pattern_entry(
            frequency: float,
            magnitude: float,
            sample_count: int,
            min_meaningful_period: float,
            max_meaningful_period: float,
            min_amplitude_threshold: float) -> Optional[Dict[str, Any]]:
        """Build a periodic pattern entry when a dominant FFT component is meaningful."""
        if frequency <= 1e-9:
            return None

        period_seconds = 1 / frequency
        amplitude = magnitude / (sample_count / 2)
        if not (
                period_seconds >= min_meaningful_period and
                period_seconds <= max_meaningful_period and
                amplitude >= min_amplitude_threshold):
            return None

        return {
            "period_seconds": round(period_seconds, 2),
            "amplitude": round(amplitude, 2),
            "frequency_hz": round(frequency, 4)
        }

    def _detect_correlations(self, df: pd.DataFrame) -> Dict[str, Any]:
        """Detect correlations between specified numerical columns in telemetry data."""
        try:
            self.logger.info("Detecting correlations...")
            # Initialize with default structure
            correlations_output = {"significant_pairs": []}
            if df.empty:
                self.logger.warning(
                    "DataFrame is empty for correlation detection.")
                return correlations_output

            correlation_feature_list = self.config.get(
                'correlation_features', [])
            if not correlation_feature_list:  # If empty, use all numerical columns
                numerical_df = df.select_dtypes(include=np.number)
            else:
                # Select only specified and existing numeric columns
                valid_cols = [
                    col for col in correlation_feature_list
                    if col in df.columns and pd.api.types.is_numeric_dtype(
                        df[col])]
                if not valid_cols:
                    self.logger.info(
                        "No valid numeric columns specified or found for correlation.")
                    return correlations_output
                numerical_df = df[valid_cols]

            if numerical_df.shape[1] < 2:
                self.logger.info(
                    f"Not enough numerical columns ({numerical_df.shape[1]}) to calculate correlations.")
                return correlations_output

            corr_matrix = numerical_df.corr(method='pearson')

            correlation_threshold = self.config.get(
                'correlation_threshold', 0.8)
            significant_corrs = []
            for i in range(len(corr_matrix.columns)):
                for j in range(i + 1, len(corr_matrix.columns)):
                    col1 = corr_matrix.columns[i]
                    col2 = corr_matrix.columns[j]
                    corr_value = corr_matrix.iloc[i, j]

                    if pd.notna(corr_value) and abs(
                            corr_value) >= correlation_threshold:
                        strength = "strong" if abs(corr_value) >= self.config.get(
                            'strong_correlation_threshold', 0.9) else "moderate"
                        significant_corrs.append({
                            "pair": (col1, col2),
                            "correlation_coefficient": round(corr_value, 3),
                            "strength": strength
                        })

            if significant_corrs:
                correlations_output["significant_pairs"] = significant_corrs
                self.logger.debug(
                    f"Detected significant correlations: {significant_corrs}")

            return correlations_output
        except Exception as e:
            self.logger.error(
                f"Correlation detection failed: {str(e)}", exc_info=True)
            return {"significant_pairs": []}  # Return default on error

    def _detect_anomalous_patterns(self, df: pd.DataFrame) -> Dict[str, Any]:
        """Detect anomalous patterns based on multi-metric rules defined in config."""
        try:
            self.logger.info("Detecting multi-metric anomalous patterns...")
            if df.empty:
                self.logger.warning(
                    "DataFrame is empty for anomalous pattern detection.")
                return {}

            rules = self.config.get('multi_metric_anomaly_rules', [])
            if not rules:
                self.logger.info(
                    "No multi-metric anomaly rules defined in config.")
                return {}

            detected_patterns = {}
            for rule in rules:
                rule_name, combined_condition = self._evaluate_anomalous_rule(
                    df,
                    rule,
                )
                if combined_condition is None:
                    continue

                if combined_condition.any():
                    detected_patterns[rule_name] = self._build_anomalous_pattern_result(
                        df,
                        rule,
                        rule_name,
                        combined_condition,
                    )
            return detected_patterns
        except Exception as e:
            self.logger.error(
                f"Anomalous pattern detection failed: {str(e)}", exc_info=True)
            return {}

    def _evaluate_anomalous_rule(
            self,
            df: pd.DataFrame,
            rule: Dict[str, Any]) -> Tuple[str, Optional[pd.Series]]:
        """Evaluate a configured multi-metric anomaly rule against the dataframe."""
        rule_name = rule.get('name', 'UnnamedRule')
        conditions = rule.get('conditions', [])
        if not conditions:
            self.logger.warning(
                f"Rule '{rule_name}' has no conditions. Skipping.")
            return rule_name, None

        combined_condition = pd.Series([True] * len(df), index=df.index)
        for condition in conditions:
            condition_met = self._evaluate_anomalous_condition(
                df,
                rule_name,
                condition,
            )
            if condition_met is None:
                continue
            if condition_met is False:
                return rule_name, pd.Series([False] * len(df), index=df.index)
            combined_condition &= condition_met

        return rule_name, combined_condition

    def _evaluate_anomalous_condition(
            self,
            df: pd.DataFrame,
            rule_name: str,
            condition: Dict[str, Any]) -> Optional[pd.Series]:
        """Evaluate one anomaly-rule condition and return a boolean mask."""
        metric = condition.get('metric')
        operator = condition.get('operator')
        threshold = condition.get('threshold')

        if not all([metric, operator, threshold is not None]):
            self.logger.warning(
                f"Invalid condition in rule '{rule_name}': {condition}. Skipping condition.")
            return None
        if metric not in df.columns:
            self.logger.warning(
                f"Metric '{metric}' in rule '{rule_name}' not found in DataFrame. Skipping condition.")
            return False

        series_metric = df[metric]
        operators = {
            '>': series_metric > threshold,
            '<': series_metric < threshold,
            '>=': series_metric >= threshold,
            '<=': series_metric <= threshold,
            '==': series_metric == threshold,
            '!=': series_metric != threshold,
        }
        if operator not in operators:
            self.logger.warning(
                f"Unsupported operator '{operator}' in rule '{rule_name}'. Skipping condition.")
            return None
        return operators[operator]

    def _build_anomalous_pattern_result(
            self,
            df: pd.DataFrame,
            rule: Dict[str, Any],
            rule_name: str,
            combined_condition: pd.Series) -> Dict[str, Any]:
        """Build the output payload for a detected anomalous pattern."""
        occurrences = df[combined_condition].copy()
        result = {
            "description": rule.get(
                'description', f"Pattern '{rule_name}' detected."
            ),
            "severity": rule.get('severity', 'medium'),
            "count": int(combined_condition.sum()),
        }
        if 'timestamp' in occurrences.columns:
            result["occurrences_timestamps"] = occurrences['timestamp'].apply(
                lambda dt: dt.isoformat()
            ).tolist()
            self.logger.info(
                f"Detected pattern '{rule_name}' at {len(occurrences)} locations."
            )
        return result

    def _identify_patterns(self, df: pd.DataFrame) -> Dict[str, Any]:
        """Identify various types of patterns in telemetry data."""
        """Identify patterns in telemetry data."""
        patterns = {
            'periodic': self._detect_periodic_patterns(df),
            'correlations': self._detect_correlations(df),
            'anomalous': self._detect_anomalous_patterns(df)
        }
        return patterns

    def _calculate_derived_features(self, df: pd.DataFrame) -> Dict[str, Any]:
        """Calculate derived features from the data."""
        try:
            self.logger.info("Calculating derived features...")
            derived = {}

            cpu_col = self._get_first_present_column(
                df, 'cpu_usage', 'cpu_usage_avg'
            )
            mem_col = self._get_first_present_column(
                df, 'memory_usage', 'memory_usage_avg'
            )
            err_col = self._get_first_present_column(
                df, 'error_count', 'error_count_sum'
            )

            derived['error_rate'] = self._calculate_error_rate(df, err_col)

            mean_cpu = float(df[cpu_col].mean()) if cpu_col else 0.0
            mean_memory = float(df[mem_col].mean()) if mem_col else 0.0

            if mean_memory > 1e-6:
                derived['cpu_to_memory_ratio'] = float(mean_cpu / mean_memory)
            else:
                derived['cpu_to_memory_ratio'] = 0.0

            # A generic utilization ratio for placeholder tests
            derived['resource_utilization_ratio'] = float(
                (mean_cpu + mean_memory) / 2.0) if (cpu_col or mem_col) else 0.0

            if cpu_col and len(df[cpu_col].dropna()) >= 2:
                derived['cpu_usage_volatility'] = float(df[cpu_col].std())
            else:
                derived['cpu_usage_volatility'] = 0.0

            derived['memory_usage_trend_slope'] = self._calculate_memory_usage_trend(
                df, mem_col
            )
            derived['requests_per_minute'] = self._calculate_requests_per_minute(
                df
            )

            return derived
        except Exception as e:
            self.logger.error(f"Derived feature calculation failed: {str(e)}")
            return {}  # Return empty dict on error

    @staticmethod
    def _get_first_present_column(
            df: pd.DataFrame, *names: str) -> Optional[str]:
        """Return the first candidate column that exists in the dataframe."""
        for name in names:
            if name in df.columns:
                return name
        return None

    @staticmethod
    def _calculate_error_rate(
            df: pd.DataFrame, err_col: Optional[str]) -> float:
        """Calculate a stable error-rate value from the available columns."""
        if 'request_count' in df.columns:
            total_requests = float(df['request_count'].sum())
            if total_requests <= 0:
                return 0.0
            if err_col:
                return float(df[err_col].sum() / total_requests)
        if 'error_rate' in df.columns:
            return float(df['error_rate'].mean())
        return 0.0

    def _calculate_memory_usage_trend(
            self,
            df: pd.DataFrame,
            mem_col: Optional[str]) -> float:
        """Calculate the memory-usage slope per second, or 0.0 when the rows with a memory value span no time."""
        if not mem_col or 'timestamp' not in df.columns or len(df) <= 1:
            return 0.0

        df_sorted = df.sort_values(by='timestamp')
        time_numeric = (
            df_sorted['timestamp'] - df_sorted['timestamp'].min()
        ).dt.total_seconds()
        valid_indices = time_numeric.notna() & df_sorted[mem_col].notna()
        if time_numeric[valid_indices].nunique() < 2:
            return 0.0

        slope = np.polyfit(
            time_numeric[valid_indices],
            df_sorted[mem_col][valid_indices],
            1,
        )[0]
        self.logger.debug(f"Calculated memory_usage_trend_slope: {slope}")
        return float(slope)

    def _calculate_requests_per_minute(
            self, df: pd.DataFrame) -> Optional[float]:
        """Calculate throughput in requests per minute; None when the rows span no time."""
        if 'request_count' not in df.columns or 'timestamp' not in df.columns or len(df) == 0:
            return 0.0

        df_sorted = df.sort_values(by='timestamp')
        duration_seconds = (
            df_sorted['timestamp'].max() - df_sorted['timestamp'].min()
        ).total_seconds()
        total_requests = df_sorted['request_count'].sum()
        if duration_seconds > 0:
            requests_per_minute = (total_requests / duration_seconds) * 60
            self.logger.debug(
                f"Calculated requests_per_minute: {requests_per_minute}")
            return requests_per_minute
        self.logger.debug(
            "requests_per_minute is None: the rows span no time.")
        return None

    def _generate_performance_insights(
            self, features: Dict[str, Any]) -> List[Dict[str, Any]]:
        """Generate insights related to performance metrics."""
        insights = []

        # Support both nested ({'cpu': {'average': ...}}) and flat
        # ({'cpu_average': ...}) feature shapes
        cpu_avg = None
        if isinstance(features.get('cpu'), dict):
            cpu_avg = features.get('cpu', {}).get('average')
        elif 'cpu_average' in features:
            cpu_avg = features.get('cpu_average')

        if isinstance(cpu_avg, (int, float)):
            cpu_pct = float(cpu_avg) * \
                100.0 if float(cpu_avg) <= 1.0 else float(cpu_avg)
        else:
            cpu_pct = 0.0

        if cpu_pct > 80:
            insights.append({
                'type': 'performance',
                'component': 'CPU',
                'priority': 'high',
                'message': 'High CPU utilization detected',
                'details': f"Average CPU usage: {cpu_pct:.2f}%"
            })

        # Memory insights
        # As for CPU, an average up to 1.0 is a fraction and a larger one a percentage
        memory_avg = features.get('memory', {}).get('average', 0)
        memory_pct = memory_avg * 100.0 if memory_avg <= 1.0 else memory_avg
        if memory_pct > 90:
            insights.append({
                'type': 'performance',
                'component': 'Memory',
                'priority': 'high',
                'message': 'High memory utilization detected',
                'details': f"Average memory usage: {memory_pct:.2f}%"
            })

        # Derived feature insights (example)
        derived_features = features.get(
            'derived', {}) if isinstance(
            features.get('derived'), dict) else {}
        # Example threshold
        if 'error_rate' in derived_features and derived_features['error_rate'] > 0.1:
            insights.append({
                'type': 'performance',
                'component': 'System',
                'priority': 'medium',
                'message': 'High error rate detected',
                'details': f"Overall error rate: {derived_features['error_rate']:.2%}"
            })

        return insights

    def _flatten_features_for_detection(
            self, features: Dict[str, Any], df: pd.DataFrame) -> Dict[str, float]:
        """Flatten nested feature output + raw df into a flat dict used by anomaly detection."""
        flattened: Dict[str, float] = {}

        # Provide means for common metric naming schemes
        for col in df.select_dtypes(include=np.number).columns:
            flattened[col] = float(df[col].mean())

        if isinstance(features, dict):
            if isinstance(features.get('derived'), dict):
                for k, v in features['derived'].items():
                    if isinstance(
                            v, (int, float)) and not (
                            np.isnan(v) or np.isinf(v)):
                        flattened[k] = float(v)

            # Add a couple of common aggregated aliases
            if isinstance(
                    features.get('cpu'), dict) and isinstance(
                    features['cpu'].get('average'), (int, float)):
                flattened['cpu_average'] = float(features['cpu']['average'])
            if isinstance(features.get('memory'), dict) and isinstance(
                    features['memory'].get('average'), (int, float)):
                flattened['memory_average'] = float(
                    features['memory']['average'])

        return flattened
