variable "project_id" {
  description = "GCP 프로젝트 ID"
  type        = string
}

variable "region" {
  description = "Cloud Run 배포 리전"
  type        = string
  default     = "us-central1"
}

variable "otel_collector_image" {
  description = "OTel Collector Docker 이미지 경로"
  type        = string
}

variable "bigquery_dataset_id" {
  description = "BigQuery 데이터셋 ID"
  type        = string
  default     = "vertex_ai_logs"
}

variable "bigquery_location" {
  description = "BigQuery 데이터셋 위치"
  type        = string
  default     = "US"
}

variable "min_instances" {
  description = "Cloud Run 최소 인스턴스 수"
  type        = number
  default     = 1
}

variable "max_instances" {
  description = "Cloud Run 최대 인스턴스 수"
  type        = number
  default     = 5
}
