output "otel_collector_url" {
  description = "OTel Collector Cloud Run URL (OTLP HTTP endpoint)"
  value       = google_cloud_run_v2_service.otel_collector.uri
}

output "otel_collector_sa" {
  description = "OTel Collector Service Account"
  value       = google_service_account.otel_collector.email
}

output "log_sink_name" {
  description = "Log Sink 이름"
  value       = google_logging_project_sink.otel_genai.name
}

output "log_sink_writer_identity" {
  description = "Log Sink SA"
  value       = google_logging_project_sink.otel_genai.writer_identity
}

output "bigquery_dataset" {
  description = "BigQuery 데이터셋"
  value       = google_bigquery_dataset.otel_logs.dataset_id
}

output "cloud_logging_query" {
  description = "Cloud Logging 쿼리 URL"
  value       = "https://console.cloud.google.com/logs/query;query=logName%3D%22projects%2F${var.project_id}%2Flogs%2Fotel-genai-traces%22?project=${var.project_id}"
}

output "claude_code_settings" {
  description = "Claude Code settings.json에 추가할 env 설정"
  value = jsonencode({
    "OTEL_EXPORTER_OTLP_ENDPOINT" = google_cloud_run_v2_service.otel_collector.uri
    "OTEL_EXPORTER_OTLP_PROTOCOL" = "http/protobuf"
    "OTEL_LOG_TOOL_DETAILS"       = "1"
  })
}
