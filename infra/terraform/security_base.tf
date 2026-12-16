# Cifrado: cada servicio usa su llave administrada por AWS (aws/ebs, aws/rds, aws/es,
# aws/elasticfilesystem, aws/secretsmanager, aws/sns); S3 usa SSE-S3 y ElastiCache su llave de servicio.
# No se crea ninguna llave KMS propia.

# ---------- Secretos generados ----------
# Caracteres especiales compatibles con RDS, OpenSearch y la URL de Valkey.
resource "random_password" "db" {
  length           = 32
  override_special = "-_.+="
}

# Usuario de la aplicación (Magento). El maestro de Aurora solo lo usa el deploy para administrar.
resource "random_password" "db_app" {
  length           = 32
  override_special = "-_.+="
}

resource "random_password" "opensearch" {
  length           = 32
  min_upper        = 1
  min_lower        = 1
  min_numeric      = 1
  min_special      = 1
  override_special = "-_.+="
}

resource "random_password" "cache" {
  length  = 48
  special = false # el auth token de ElastiCache admite pocos caracteres especiales
}

resource "random_password" "session" {
  length  = 48
  special = false
}

resource "random_password" "admin" {
  length           = 24
  min_upper        = 1
  min_lower        = 1
  min_numeric      = 1
  min_special      = 1
  override_special = "-_.+"
}

resource "random_password" "mq" {
  length           = 32
  override_special = "-_.+"
}

# Un solo secreto con todo lo que necesita env.php. La llave de cifrado de Magento
# se agrega aquí después de importar la base (Fase 5, encryption:key:change).
resource "aws_secretsmanager_secret" "app" {
  name = "${local.name}/app" # aws/secretsmanager
}

resource "aws_secretsmanager_secret_version" "app" {
  secret_id = aws_secretsmanager_secret.app.id
  secret_string = jsonencode({
    db_host             = aws_rds_cluster.magento.endpoint
    db_name             = aws_rds_cluster.magento.database_name
    db_user             = "magento_app" # permisos explícitos sobre la base (los crea el deploy)
    db_password         = random_password.db_app.result
    db_admin_user       = aws_rds_cluster.magento.master_username # solo para el deploy
    db_admin_password   = random_password.db.result
    opensearch_host     = aws_opensearch_domain.magento.endpoint
    opensearch_user     = "magento"
    opensearch_password = random_password.opensearch.result
    cache_host          = aws_elasticache_replication_group.cache.primary_endpoint_address
    cache_password      = random_password.cache.result
    session_host        = aws_elasticache_replication_group.session.primary_endpoint_address
    session_password    = random_password.session.result
    mq_host             = local.mq_enabled ? aws_mq_broker.rabbitmq[0].instances[0].endpoints[0] : ""
    mq_user             = local.mq_enabled ? "magento" : ""
    mq_password         = local.mq_enabled ? random_password.mq.result : ""
    varnish_hosts       = join(",", [for ip in local.varnish_ips : "${ip}:6081"])
    crypt_key           = var.magento_crypt_key # solo siembra env.php; después env.php (EFS) es la fuente
    admin_user          = "admin_${var.environment}"
    admin_password      = random_password.admin.result
    admin_email         = var.admin_email
  })
}

# Credenciales del build: solo las lee la EC2 de deploy. Nunca llegan a la AMI, al artefacto ni a las instancias web.
resource "aws_secretsmanager_secret" "build" {
  name = "${local.name}/build" # aws/secretsmanager
}

resource "aws_secretsmanager_secret_version" "build" {
  secret_id = aws_secretsmanager_secret.build.id
  secret_string = jsonencode({
    composer_public_key  = var.composer_public_key
    composer_private_key = var.composer_private_key
    composer_auth_extra  = jsondecode(var.composer_auth_extra_json)
    git_username         = var.git_username
    git_token            = var.git_token
  })
}
