# -----------------------------------------
# OTel Collector SA -> GCP 서비스 권한
# -----------------------------------------
resource "google_project_iam_member" "otel_log_writer" {
  project = var.project_id
  role    = "roles/logging.logWriter"
  member  = "serviceAccount:${google_service_account.otel_collector.email}"
}

resource "google_project_iam_member" "otel_trace_agent" {
  project = var.project_id
  role    = "roles/cloudtrace.agent"
  member  = "serviceAccount:${google_service_account.otel_collector.email}"
}

resource "google_project_iam_member" "otel_metric_writer" {
  project = var.project_id
  role    = "roles/monitoring.metricWriter"
  member  = "serviceAccount:${google_service_account.otel_collector.email}"
}

# -----------------------------------------
# Log Sink SA -> BigQuery 쓰기 권한
# -----------------------------------------
resource "google_bigquery_dataset_iam_member" "sink_writer" {
  project    = var.project_id
  dataset_id = google_bigquery_dataset.otel_logs.dataset_id
  role       = "roles/bigquery.dataEditor"
  member     = google_logging_project_sink.otel_genai.writer_identity
}
