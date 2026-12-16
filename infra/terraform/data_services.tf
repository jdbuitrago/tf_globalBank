# ======================= Aurora MySQL (cluster) =======================
# Versión: la más reciente de la familia del YAML (aurora-mysql8.0 → 3.x), salvo que el YAML fije una.
data "aws_rds_engine_version" "aurora" {
  engine                 = "aurora-mysql"
  parameter_group_family = local.cfg.services.mysql.family
  version                = local.cfg.services.mysql.engine_version != "" ? local.cfg.services.mysql.engine_version : null
  latest                 = local.cfg.services.mysql.engine_version == ""

  lifecycle {
    postcondition {
      condition = try(
        tonumber(split(".", split("mysql_aurora.", self.version_actual)[1])[0]) > 3 ||
        tonumber(split(".", split("mysql_aurora.", self.version_actual)[1])[1]) >= 12,
      false)
      error_message = "Magento 2.4.9 pide Aurora MySQL 8.0.mysql_aurora.3.12 o más reciente; la región ofrece ${self.version_actual}."
    }
  }
}

resource "aws_db_subnet_group" "magento" {
  name       = local.name
  subnet_ids = var.private_subnet_ids
}

# Parámetros de cluster: juego de caracteres y TLS obligatorio
resource "aws_rds_cluster_parameter_group" "magento" {
  name   = "${local.name}-${replace(local.cfg.services.mysql.family, ".", "")}"
  family = local.cfg.services.mysql.family

  parameter {
    name  = "require_secure_transport"
    value = "ON" # Magento (env.php) y el deploy conectan verificando el CA de RDS
  }
  parameter {
    name  = "character_set_server"
    value = "utf8mb4"
  }
  parameter {
    name  = "collation_server"
    value = "utf8mb4_general_ci"
  }
  parameter {
    name  = "log_bin_trust_function_creators"
    value = "1"
  }

  lifecycle {
    create_before_destroy = true
  }
}

# Parámetros de instancia
resource "aws_db_parameter_group" "magento" {
  name   = "${local.name}-${replace(local.cfg.services.mysql.family, ".", "")}-instancia"
  family = local.cfg.services.mysql.family

  parameter {
    name  = "max_allowed_packet"
    value = "268435456"
  }
  parameter {
    name  = "slow_query_log"
    value = "1"
  }
  parameter {
    name  = "long_query_time"
    value = "2"
  }
  parameter {
    name         = "log_output"
    value        = "FILE"           # necesario para exportar slowquery a CloudWatch
    apply_method = "pending-reboot" # Aurora lo trata como estático; sin esto Terraform lo ve cambiado en cada plan
  }

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_rds_cluster" "magento" {
  cluster_identifier = local.name
  engine             = "aurora-mysql"
  engine_mode        = "provisioned"
  engine_version     = data.aws_rds_engine_version.aurora.version_actual

  database_name   = "magento"
  master_username = "magento"
  master_password = random_password.db.result

  db_subnet_group_name            = aws_db_subnet_group.magento.name
  vpc_security_group_ids          = [aws_security_group.rds.id]
  db_cluster_parameter_group_name = aws_rds_cluster_parameter_group.magento.name
  port                            = 3306

  storage_encrypted = true # aws/rds

  preferred_maintenance_window = local.maint.rds
  preferred_backup_window      = "05:00-06:00"
  backup_retention_period      = var.db_backup_retention_days
  copy_tags_to_snapshot        = true

  enabled_cloudwatch_logs_exports = ["error", "slowquery"]

  deletion_protection       = local.is_prod
  skip_final_snapshot       = !local.is_prod
  final_snapshot_identifier = local.is_prod ? "${local.name}-final" : null

  lifecycle {
    # La versión se fija al crear; los parches menores los aplica AWS en la ventana de mantenimiento.
    # La contraseña se rota fuera de Terraform.
    ignore_changes = [engine_version, master_password]
  }
}

# Instancias del cluster: la primera es la escritora; las demás, lectoras con failover automático.
resource "aws_rds_cluster_instance" "magento" {
  count              = var.db_instance_count
  identifier         = "${local.name}-${count.index + 1}"
  cluster_identifier = aws_rds_cluster.magento.id
  engine             = aws_rds_cluster.magento.engine
  engine_version     = aws_rds_cluster.magento.engine_version
  instance_class     = var.db_instance_class

  db_subnet_group_name    = aws_db_subnet_group.magento.name
  db_parameter_group_name = aws_db_parameter_group.magento.name
  availability_zone       = var.single_az ? local.primary_az : null
  publicly_accessible     = false
  promotion_tier          = count.index

  auto_minor_version_upgrade   = true
  preferred_maintenance_window = local.maint.rds
  copy_tags_to_snapshot        = true

  # Performance Insights no está disponible en todas las clases burstable (db.t*)
  performance_insights_enabled = !startswith(var.db_instance_class, "db.t") # aws/rds

  lifecycle {
    ignore_changes = [engine_version]
  }
}

# ======================= OpenSearch =======================
# Rol de servicio de OpenSearch: uno por cuenta. Si ya existe, Terraform no lo crea (create_opensearch_service_linked_role = false).
data "aws_iam_roles" "opensearch_slr" {
  name_regex  = "^AWSServiceRoleForAmazonOpenSearchService$"
  path_prefix = "/aws-service-role/opensearchservice.amazonaws.com/"
}

resource "aws_iam_service_linked_role" "opensearch" {
  count            = var.create_opensearch_service_linked_role ? 1 : 0
  aws_service_name = "opensearchservice.amazonaws.com"
}

data "aws_iam_policy_document" "opensearch_access" {
  statement {
    actions   = ["es:ESHttp*"]
    resources = ["arn:aws:es:${var.aws_region}:${data.aws_caller_identity.current.account_id}:domain/${local.name}/*"]
    principals {
      type        = "AWS"
      identifiers = ["*"]
    }
  }
}

resource "aws_cloudwatch_log_group" "opensearch" {
  name              = "/aws/opensearch/${local.name}/application"
  retention_in_days = var.log_retention_days
}

resource "aws_cloudwatch_log_resource_policy" "opensearch" {
  policy_name = "${local.name}-opensearch-logs"
  policy_document = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "es.amazonaws.com" }
      Action    = ["logs:PutLogEvents", "logs:CreateLogStream"]
      Resource  = "${aws_cloudwatch_log_group.opensearch.arn}:*"
      Condition = { StringEquals = { "aws:SourceAccount" = data.aws_caller_identity.current.account_id } }
    }]
  })
}

resource "aws_opensearch_domain" "magento" {
  domain_name    = local.name
  engine_version = "OpenSearch_${local.cfg.services.opensearch.version}"

  lifecycle {
    precondition {
      condition     = var.create_opensearch_service_linked_role || length(data.aws_iam_roles.opensearch_slr.names) > 0
      error_message = "La cuenta no tiene el rol AWSServiceRoleForAmazonOpenSearchService: pon create_opensearch_service_linked_role = true en este ambiente."
    }
  }

  cluster_config {
    instance_type          = var.opensearch_instance_type
    instance_count         = var.opensearch_instance_count
    zone_awareness_enabled = var.opensearch_instance_count > 1
    dynamic "zone_awareness_config" {
      for_each = var.opensearch_instance_count > 1 ? [1] : []
      content {
        availability_zone_count = 2
      }
    }
  }

  ebs_options {
    ebs_enabled = true
    volume_type = "gp3"
    volume_size = var.opensearch_volume_size
  }

  vpc_options {
    subnet_ids         = slice(local.subnets_ab, 0, var.opensearch_instance_count)
    security_group_ids = [aws_security_group.opensearch.id]
  }

  encrypt_at_rest {
    enabled = true # aws/es
  }

  node_to_node_encryption {
    enabled = true
  }

  domain_endpoint_options {
    enforce_https       = true
    tls_security_policy = "Policy-Min-TLS-1-2-PFS-2023-10"
  }

  # Acceso por la red (SG) + usuario y contraseña (Magento soporta autenticación básica)
  advanced_security_options {
    enabled                        = true
    internal_user_database_enabled = true
    master_user_options {
      master_user_name     = "magento"
      master_user_password = random_password.opensearch.result
    }
  }

  access_policies = data.aws_iam_policy_document.opensearch_access.json

  # Logs de error en CloudWatch (control Opensearch.4)
  log_publishing_options {
    log_type                 = "ES_APPLICATION_LOGS"
    cloudwatch_log_group_arn = aws_cloudwatch_log_group.opensearch.arn
  }

  software_update_options {
    auto_software_update_enabled = true
  }

  off_peak_window_options {
    enabled = true
    off_peak_window {
      window_start_time {
        hours   = local.maint.opensearch_off_peak_hour
        minutes = 0
      }
    }
  }

  depends_on = [aws_iam_service_linked_role.opensearch, aws_cloudwatch_log_resource_policy.opensearch]
}

# ======================= ElastiCache Valkey =======================
resource "aws_elasticache_subnet_group" "magento" {
  name       = local.name
  subnet_ids = var.private_subnet_ids
}

locals {
  valkey_family = "valkey${split(".", local.cfg.services.valkey.version)[0]}"
}

# Caché: se puede vaciar sin problema → allkeys-lru
resource "aws_elasticache_parameter_group" "cache" {
  name   = "${local.name}-cache-${local.valkey_family}"
  family = local.valkey_family

  parameter {
    name  = "maxmemory-policy"
    value = "allkeys-lru"
  }

  lifecycle {
    create_before_destroy = true
  }
}

# Sesiones: separadas de la caché para que un flush no cierre sesiones
resource "aws_elasticache_parameter_group" "session" {
  name   = "${local.name}-session-${local.valkey_family}"
  family = local.valkey_family

  parameter {
    name  = "maxmemory-policy"
    value = "volatile-lru"
  }

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_elasticache_replication_group" "cache" {
  replication_group_id = "${local.name}-cache"
  description          = "Magento cache y full page cache"
  engine               = "valkey"
  engine_version       = local.cfg.services.valkey.version
  node_type            = var.cache_node_type
  num_cache_clusters   = var.valkey_num_nodes
  port                 = 6379

  parameter_group_name = aws_elasticache_parameter_group.cache.name
  subnet_group_name    = aws_elasticache_subnet_group.magento.name
  security_group_ids   = [aws_security_group.valkey.id]

  preferred_cache_cluster_azs = var.single_az ? [for i in range(var.valkey_num_nodes) : local.primary_az] : null
  automatic_failover_enabled  = var.valkey_num_nodes > 1
  multi_az_enabled            = var.valkey_num_nodes > 1 && !var.single_az

  at_rest_encryption_enabled = true # llave de servicio de ElastiCache
  transit_encryption_enabled = true
  auth_token                 = random_password.cache.result

  auto_minor_version_upgrade = true
  maintenance_window         = local.maint.cache
  snapshot_retention_limit   = 0

  lifecycle {
    ignore_changes = [auth_token]
  }
}

resource "aws_elasticache_replication_group" "session" {
  replication_group_id = "${local.name}-session"
  description          = "Magento sesiones"
  engine               = "valkey"
  engine_version       = local.cfg.services.valkey.version
  node_type            = var.session_node_type
  num_cache_clusters   = var.valkey_num_nodes
  port                 = 6379

  parameter_group_name = aws_elasticache_parameter_group.session.name
  subnet_group_name    = aws_elasticache_subnet_group.magento.name
  security_group_ids   = [aws_security_group.valkey.id]

  preferred_cache_cluster_azs = var.single_az ? [for i in range(var.valkey_num_nodes) : local.primary_az] : null
  automatic_failover_enabled  = var.valkey_num_nodes > 1
  multi_az_enabled            = var.valkey_num_nodes > 1 && !var.single_az

  at_rest_encryption_enabled = true # llave de servicio de ElastiCache
  transit_encryption_enabled = true
  auth_token                 = random_password.session.result

  auto_minor_version_upgrade = true
  maintenance_window         = local.maint.cache
  snapshot_retention_limit   = 1

  lifecycle {
    ignore_changes = [auth_token]
  }
}

# ======================= EFS (solo pub/media) =======================
resource "aws_efs_file_system" "media" {
  creation_token = "${local.name}-media"
  encrypted      = true # aws/elasticfilesystem
  # One Zone (~47% más barato) cuando todo corre en una zona
  availability_zone_name = var.single_az ? local.primary_az : null
  performance_mode       = "generalPurpose"
  throughput_mode        = "elastic"

  lifecycle_policy {
    transition_to_ia = "AFTER_30_DAYS"
  }
  lifecycle_policy {
    transition_to_primary_storage_class = "AFTER_1_ACCESS"
  }

  tags = {
    Name = "${local.name}-media"
  }
}

resource "aws_efs_backup_policy" "media" {
  file_system_id = aws_efs_file_system.media.id
  backup_policy {
    status = var.efs_backup_enabled ? "ENABLED" : "DISABLED"
  }
}

# Un mount target por zona (las subnets deben estar en zonas distintas)
resource "aws_efs_mount_target" "media" {
  for_each        = toset(local.run_subnets)
  file_system_id  = aws_efs_file_system.media.id
  subnet_id       = each.value
  security_groups = [aws_security_group.efs.id]
}

# ======================= Amazon MQ (opcional) =======================
locals {
  mq_enabled = try(local.cfg.services.rabbitmq.enabled, false)
}

resource "aws_mq_broker" "rabbitmq" {
  count = local.mq_enabled ? 1 : 0

  broker_name        = local.name
  engine_type        = "RabbitMQ"
  engine_version     = local.cfg.services.rabbitmq.version
  host_instance_type = var.mq_instance_type
  deployment_mode    = "SINGLE_INSTANCE"

  subnet_ids          = [var.private_subnet_ids[0]]
  security_groups     = [aws_security_group.mq.id]
  publicly_accessible = false

  auto_minor_version_upgrade = true
  maintenance_window_start_time {
    day_of_week = local.maint.mq.day
    time_of_day = local.maint.mq.time
    time_zone   = "UTC"
  }

  # RabbitMQ en Amazon MQ cifra en reposo con una llave administrada por AWS (no admite llave propia)

  user {
    username = "magento"
    password = random_password.mq.result
  }

  logs {
    general = true
  }
}
