# -----------------------------------------
# BigQuery 데이터셋
# -----------------------------------------
resource "google_bigquery_dataset" "otel_logs" {
  dataset_id    = var.bigquery_dataset_id
  project       = var.project_id
  location      = var.bigquery_location
  friendly_name = "OTel GenAI Traces"
  description   = "OpenTelemetry GenAI traces via Cloud Logging"

  default_table_expiration_ms = 90 * 24 * 60 * 60 * 1000 # 90일

  labels = {
    env     = "monitoring"
    purpose = "genai-observability"
  }

  depends_on = [google_project_service.required_apis]
}

# -----------------------------------------
# Log Sink: OTel -> BigQuery
# -----------------------------------------
resource "google_logging_project_sink" "otel_genai" {
  name        = "otel-genai-to-bq"
  project     = var.project_id
  destination = "bigquery.googleapis.com/projects/${var.project_id}/datasets/${google_bigquery_dataset.otel_logs.dataset_id}"

  filter = "logName=\"projects/${var.project_id}/logs/otel-genai-traces\""

  bigquery_options {
    use_partitioned_tables = true
  }

  unique_writer_identity = true
}
