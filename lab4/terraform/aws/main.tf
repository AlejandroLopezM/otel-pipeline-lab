# ═══════════════════════════════════════════════════════════════
#  AWS — Infraestructura del laboratorio integrador
#  Modulos A, B y C
# ═══════════════════════════════════════════════════════════════
terraform {
  required_version = ">= 1.5"
  required_providers {
    aws = { source = "hashicorp/aws", version = "~> 5.0" }
  }
}

provider "aws" { region = var.region }

variable "region"      { type = string, default = "us-east-1" }
variable "db_password" { type = string, sensitive = true }

# ───────────────────────────────────────────────────────────────
# MODULO C · VPC con Flow Logs
# ───────────────────────────────────────────────────────────────
resource "aws_vpc" "main" {
  cidr_block           = "10.40.0.0/16"
  enable_dns_hostnames = true
  enable_dns_support   = true
  tags = { Name = "otel-integrador-vpc" }
}

resource "aws_subnet" "privada" {
  count             = 2
  vpc_id            = aws_vpc.main.id
  cidr_block        = "10.40.${count.index + 1}.0/24"
  availability_zone = data.aws_availability_zones.disponibles.names[count.index]
  tags = { Name = "otel-privada-${count.index + 1}" }
}

data "aws_availability_zones" "disponibles" { state = "available" }

resource "aws_cloudwatch_log_group" "flow_logs" {
  name              = "/aws/vpc/otel-integrador-flowlogs"
  retention_in_days = 7
}

# Flow Logs: registra cada flujo aceptado y rechazado
resource "aws_flow_log" "vpc" {
  log_destination = aws_cloudwatch_log_group.flow_logs.arn
  iam_role_arn    = aws_iam_role.flow_logs.arn
  traffic_type    = "ALL"
  vpc_id          = aws_vpc.main.id

  max_aggregation_interval = 60

  log_format = join(" ", [
    "$${version}", "$${account-id}", "$${interface-id}",
    "$${srcaddr}", "$${dstaddr}", "$${srcport}", "$${dstport}",
    "$${protocol}", "$${packets}", "$${bytes}",
    "$${start}", "$${end}", "$${action}", "$${log-status}",
  ])
}

resource "aws_iam_role" "flow_logs" {
  name = "otel-flow-logs-role"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "vpc-flow-logs.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

# Metrica derivada de los Flow Logs para detectar trafico rechazado
resource "aws_cloudwatch_log_metric_filter" "trafico_rechazado" {
  name           = "otel-trafico-rechazado"
  log_group_name = aws_cloudwatch_log_group.flow_logs.name
  pattern        = "[version, account, eni, source, destination, srcport, destport, protocol, packets, bytes, windowstart, windowend, action=REJECT, flowlogstatus]"

  metric_transformation {
    name      = "TraficoRechazado"
    namespace = "OTelIntegrador/Red"
    value     = "1"
  }
}

resource "aws_cloudwatch_metric_alarm" "trafico_anomalo" {
  alarm_name          = "otel-trafico-rechazado-anomalo"
  comparison_operator = "GreaterThanUpperThreshold"
  evaluation_periods  = 2
  threshold_metric_id = "e1"
  alarm_description   = "Deteccion de anomalias sobre el volumen de trafico rechazado"

  metric_query {
    id          = "e1"
    expression  = "ANOMALY_DETECTION_BAND(m1, 2)"
    label       = "Banda de deteccion de anomalias"
    return_data = true
  }

  metric_query {
    id          = "m1"
    return_data = true
    metric {
      metric_name = "TraficoRechazado"
      namespace   = "OTelIntegrador/Red"
      period      = 300
      stat        = "Sum"
    }
  }
}

# ───────────────────────────────────────────────────────────────
# MODULO A · ECS Fargate y RDS
# ───────────────────────────────────────────────────────────────
resource "aws_ecs_cluster" "main" {
  name = "otel-integrador"
  setting { name = "containerInsights", value = "enabled" }
}

resource "aws_db_subnet_group" "rds" {
  name       = "otel-integrador-subnets"
  subnet_ids = aws_subnet.privada[*].id
}

resource "aws_db_instance" "postgres" {
  identifier     = "otel-integrador-db"
  engine         = "postgres"
  engine_version = "16"
  instance_class = "db.t4g.micro"

  allocated_storage = 20
  db_name           = "ecommerce"
  username          = "otel"
  password          = var.db_password

  db_subnet_group_name = aws_db_subnet_group.rds.name
  skip_final_snapshot  = true

  # Observabilidad a nivel de motor
  performance_insights_enabled    = true
  monitoring_interval             = 60
  monitoring_role_arn             = aws_iam_role.rds_monitoring.arn
  enabled_cloudwatch_logs_exports = ["postgresql", "upgrade"]
}

resource "aws_iam_role" "rds_monitoring" {
  name = "otel-rds-monitoring"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "monitoring.rds.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

# ───────────────────────────────────────────────────────────────
# MODULO A · App Mesh para observabilidad L7
# ───────────────────────────────────────────────────────────────
resource "aws_appmesh_mesh" "main" {
  name = "otel-integrador-mesh"
  spec {
    egress_filter { type = "ALLOW_ALL" }
  }
}

resource "aws_appmesh_virtual_node" "data_service" {
  name      = "data-service-node"
  mesh_name = aws_appmesh_mesh.main.id

  spec {
    listener {
      port_mapping { port = 8000, protocol = "http" }
      health_check {
        protocol            = "http"
        path                = "/healthz"
        healthy_threshold   = 2
        unhealthy_threshold = 3
        timeout_millis      = 2000
        interval_millis     = 10000
      }
    }
    logging {
      access_log {
        file { path = "/dev/stdout" }
      }
    }
  }
}

# ───────────────────────────────────────────────────────────────
# MODULO B · DevOps Guru sobre el stack
# ───────────────────────────────────────────────────────────────
resource "aws_devopsguru_resource_collection" "integrador" {
  type = "AWS_TAGS"
  tags {
    app_boundary_key = "devops-guru-otel-integrador"
    tag_values       = ["otel-integrador"]
  }
}

# ───────────────────────────────────────────────────────────────
# MODULO C · Security Hub
# ───────────────────────────────────────────────────────────────
resource "aws_securityhub_account" "main" {
  enable_default_standards = true
}

resource "aws_securityhub_standards_subscription" "cis" {
  depends_on    = [aws_securityhub_account.main]
  standards_arn = "arn:aws:securityhub:${var.region}::standards/cis-aws-foundations-benchmark/v/1.4.0"
}

# ───────────────────────────────────────────────────────────────
output "cluster_name"  { value = aws_ecs_cluster.main.name }
output "db_endpoint"   { value = aws_db_instance.postgres.endpoint, sensitive = true }
output "mesh_name"     { value = aws_appmesh_mesh.main.name }
output "flow_logs_arn" { value = aws_cloudwatch_log_group.flow_logs.arn }
