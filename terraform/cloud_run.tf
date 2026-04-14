# -----------------------------------------
# 필수 API 활성화
# -----------------------------------------
resource "google_project_service" "required_apis" {
  for_each = toset([
    "run.googleapis.com",
    "artifactregistry.googleapis.com",
    "logging.googleapis.com",
    "cloudtrace.googleapis.com",
    "monitoring.googleapis.com",
    "bigquery.googleapis.com",
  ])

  project            = var.project_id
  service            = each.value
  disable_on_destroy = false
}

# -----------------------------------------
# Service Account
# -----------------------------------------
resource "google_service_account" "otel_collector" {
  account_id   = "otel-collector"
  display_name = "OTel Collector for GenAI Monitoring"
  project      = var.project_id
}

# -----------------------------------------
# Cloud Run Service
# -----------------------------------------
resource "google_cloud_run_v2_service" "otel_collector" {
  name     = "otel-collector"
  location = var.region
  project  = var.project_id

  template {
    scaling {
      min_instance_count = var.min_instances
      max_instance_count = var.max_instances
    }

    containers {
      image = var.otel_collector_image

      ports {
        container_port = 4318
      }

      resources {
        limits = {
          cpu    = "1"
          memory = "512Mi"
        }
      }

      env {
        name  = "GOMAXPROCS"
        value = "1"
      }

      startup_probe {
        http_get {
          path = "/"
          port = 13133
        }
        initial_delay_seconds = 5
        period_seconds        = 10
        failure_threshold     = 3
      }

      liveness_probe {
        http_get {
          path = "/"
          port = 13133
        }
        period_seconds = 30
      }
    }

    service_account = google_service_account.otel_collector.email
  }

  depends_on = [google_project_service.required_apis]
}
