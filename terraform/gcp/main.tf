# ═══════════════════════════════════════════════════════════════
#  GCP — Infraestructura del laboratorio integrador
#  Modulos A, C y parte de B
# ═══════════════════════════════════════════════════════════════
terraform {
  required_version = ">= 1.5"
  required_providers {
    google = { source = "hashicorp/google", version = "~> 6.0" }
  }
}

provider "google" {
  project = var.project_id
  region  = var.region
}

variable "project_id" { type = string }
variable "region"     { type = string, default = "us-central1" }
variable "zone"       { type = string, default = "us-central1-a" }

# ───────────────────────────────────────────────────────────────
# MODULO C · Red con VPC Flow Logs habilitados
# ───────────────────────────────────────────────────────────────
resource "google_compute_network" "vpc" {
  name                    = "otel-integrador-vpc"
  auto_create_subnetworks = false
}

resource "google_compute_subnetwork" "subnet" {
  name          = "otel-integrador-subnet"
  ip_cidr_range = "10.10.0.0/20"
  region        = var.region
  network       = google_compute_network.vpc.id

  # Flow Logs: registran cada flujo de red para analisis de trafico
  log_config {
    aggregation_interval = "INTERVAL_30_SEC"
    flow_sampling        = 0.5
    metadata             = "INCLUDE_ALL_METADATA"
  }

  secondary_ip_range {
    range_name    = "pods"
    ip_cidr_range = "10.20.0.0/16"
  }
  secondary_ip_range {
    range_name    = "services"
    ip_cidr_range = "10.30.0.0/20"
  }
}

# Regla que solo permite trafico interno entre los servicios
resource "google_compute_firewall" "interno" {
  name    = "otel-permitir-interno"
  network = google_compute_network.vpc.name

  allow { protocol = "tcp", ports = ["8000-8003", "4317", "4318", "5432", "9090"] }
  source_ranges = ["10.10.0.0/20", "10.20.0.0/16"]

  log_config { metadata = "INCLUDE_ALL_METADATA" }
}

# ───────────────────────────────────────────────────────────────
# MODULO A · GKE con Cloud Service Mesh habilitado
# ───────────────────────────────────────────────────────────────
resource "google_container_cluster" "gke" {
  name     = "otel-integrador"
  location = var.zone

  network    = google_compute_network.vpc.id
  subnetwork = google_compute_subnetwork.subnet.id

  remove_default_node_pool = true
  initial_node_count       = 1

  ip_allocation_policy {
    cluster_secondary_range_name  = "pods"
    services_secondary_range_name = "services"
  }

  # Cloud Service Mesh — observabilidad de red en capa 7
  mesh_certificates { enable_certificates = true }

  monitoring_config {
    enable_components = ["SYSTEM_COMPONENTS", "APISERVER", "CONTROLLER_MANAGER", "SCHEDULER"]
    managed_prometheus { enabled = true }
  }

  logging_config {
    enable_components = ["SYSTEM_COMPONENTS", "WORKLOADS"]
  }
}

resource "google_container_node_pool" "nodos" {
  name       = "default-pool"
  cluster    = google_container_cluster.gke.id
  node_count = 3

  node_config {
    machine_type = "e2-standard-2"
    disk_size_gb = 50
    oauth_scopes = ["https://www.googleapis.com/auth/cloud-platform"]
    workload_metadata_config { mode = "GKE_METADATA" }
  }

  autoscaling { min_node_count = 2, max_node_count = 6 }
}

# Habilita Cloud Service Mesh sobre el cluster
resource "google_gke_hub_membership" "mesh" {
  membership_id = "otel-integrador-membership"
  endpoint {
    gke_cluster { resource_link = google_container_cluster.gke.id }
  }
}

resource "google_gke_hub_feature" "servicemesh" {
  name     = "servicemesh"
  location = "global"
}

# ───────────────────────────────────────────────────────────────
# MODULO A · Cloud SQL para data-service
# ───────────────────────────────────────────────────────────────
resource "google_sql_database_instance" "postgres" {
  name             = "otel-integrador-db"
  database_version = "POSTGRES_16"
  region           = var.region

  settings {
    tier = "db-f1-micro"

    ip_configuration {
      ipv4_enabled    = false
      private_network = google_compute_network.vpc.id
    }

    # Query Insights: observabilidad a nivel de motor de base de datos
    insights_config {
      query_insights_enabled  = true
      query_string_length     = 1024
      record_application_tags = true
      record_client_address   = true
    }

    backup_configuration {
      enabled    = true
      start_time = "03:00"
    }
  }

  deletion_protection = false
}

resource "google_sql_database" "ecommerce" {
  name     = "ecommerce"
  instance = google_sql_database_instance.postgres.name
}

resource "google_sql_user" "otel" {
  name     = "otel"
  instance = google_sql_database_instance.postgres.name
  password = var.db_password
}

variable "db_password" { type = string, sensitive = true }

# ───────────────────────────────────────────────────────────────
# MODULO B · Politica de alerta con deteccion de anomalias
# ───────────────────────────────────────────────────────────────
resource "google_monitoring_alert_policy" "anomalia_correlacionada" {
  display_name = "AIOps - Anomalia correlacionada en data-service"
  combiner     = "AND"

  conditions {
    display_name = "Tasa de error sobre el baseline dinamico"
    condition_threshold {
      filter          = "metric.type=\"prometheus.googleapis.com/svc_error_rate_current/gauge\""
      comparison      = "COMPARISON_GT"
      threshold_value = 0.01
      duration        = "60s"
      aggregations {
        alignment_period   = "60s"
        per_series_aligner = "ALIGN_MEAN"
      }
    }
  }

  conditions {
    display_name = "Latencia p99 sobre el SLO"
    condition_threshold {
      filter          = "metric.type=\"prometheus.googleapis.com/svc_latency_p99_current/gauge\""
      comparison      = "COMPARISON_GT"
      threshold_value = 250
      duration        = "60s"
      aggregations {
        alignment_period   = "60s"
        per_series_aligner = "ALIGN_PERCENTILE_99"
      }
    }
  }

  alert_strategy {
    auto_close = "1800s"
    notification_rate_limit { period = "300s" }
  }

  documentation {
    content = "Ambas condiciones simultaneas. Buscar el trace_id en Cloud Trace."
  }
}

# ───────────────────────────────────────────────────────────────
# MODULO C · Security Command Center
# ───────────────────────────────────────────────────────────────
resource "google_scc_notification_config" "hallazgos" {
  config_id    = "otel-integrador-findings"
  organization = var.organization_id
  description  = "Hallazgos de seguridad del laboratorio integrador"
  pubsub_topic = google_pubsub_topic.scc.id

  streaming_config {
    filter = "state = \"ACTIVE\" AND severity = \"HIGH\""
  }
}

resource "google_pubsub_topic" "scc" {
  name = "scc-hallazgos"
}

variable "organization_id" { type = string, default = "" }

# ───────────────────────────────────────────────────────────────
output "cluster_endpoint" { value = google_container_cluster.gke.endpoint, sensitive = true }
output "db_private_ip"    { value = google_sql_database_instance.postgres.private_ip_address }
output "vpc_name"         { value = google_compute_network.vpc.name }
