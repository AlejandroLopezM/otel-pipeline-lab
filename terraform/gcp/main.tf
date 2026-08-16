# ═══════════════════════════════════════════════════════════
# Despliegue en GCP — Cloud Run + Artifact Registry
# ═══════════════════════════════════════════════════════════
terraform {
  required_version = ">= 1.5"
  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "~> 6.0"
    }
  }
}

provider "google" {
  project = var.project_id
  region  = var.region
}

variable "project_id" {
  type        = string
  description = "ID del proyecto de GCP"
}

variable "region" {
  type    = string
  default = "us-central1"
}

# ── Registro de imagenes ──
resource "google_artifact_registry_repository" "otel_lab" {
  location      = var.region
  repository_id = "otel-lab"
  format        = "DOCKER"
  description   = "Imagenes del laboratorio de observabilidad"
}

# ── Service Account con los permisos minimos para telemetria ──
resource "google_service_account" "otel_collector" {
  account_id   = "otel-collector-sa"
  display_name = "OTel Collector"
}

resource "google_project_iam_member" "trace_agent" {
  project = var.project_id
  role    = "roles/cloudtrace.agent"
  member  = "serviceAccount:${google_service_account.otel_collector.email}"
}

resource "google_project_iam_member" "metric_writer" {
  project = var.project_id
  role    = "roles/monitoring.metricWriter"
  member  = "serviceAccount:${google_service_account.otel_collector.email}"
}

resource "google_project_iam_member" "log_writer" {
  project = var.project_id
  role    = "roles/logging.logWriter"
  member  = "serviceAccount:${google_service_account.otel_collector.email}"
}

# ── service-a con sidecar del Collector ──
resource "google_cloud_run_v2_service" "service_a" {
  name     = "service-a"
  location = var.region
  ingress  = "INGRESS_TRAFFIC_ALL"

  template {
    service_account = google_service_account.otel_collector.email

    # Contenedor de aplicacion
    containers {
      name  = "app"
      image = "${var.region}-docker.pkg.dev/${var.project_id}/otel-lab/service-a:latest"

      ports { container_port = 8000 }

      env {
        name  = "OTEL_EXPORTER_OTLP_ENDPOINT"
        value = "http://localhost:4317"
      }
      env {
        name  = "CLOUD_PROVIDER"
        value = "gcp"
      }
      env {
        name  = "CLOUD_REGION"
        value = var.region
      }
      env {
        name  = "ENVIRONMENT"
        value = "production"
      }

      resources {
        limits = {
          cpu    = "1000m"
          memory = "512Mi"
        }
      }
    }

    # Sidecar del Collector, patron de agente local
    containers {
      name  = "otel-collector"
      image = "otel/opentelemetry-collector-contrib:0.116.0"

      resources {
        limits = {
          cpu    = "500m"
          memory = "512Mi"
        }
      }
    }

    scaling {
      min_instance_count = 1
      max_instance_count = 5
    }
  }

  traffic {
    type    = "TRAFFIC_TARGET_ALLOCATION_TYPE_LATEST"
    percent = 100
  }
}

output "service_a_url" {
  value = google_cloud_run_v2_service.service_a.uri
}
