# Cómputo: se activa con compute_enabled = true cuando scripts/build-ami.sh haya publicado la AMI.
# La AMI se lee de SSM (/magento/<env>/ami_id) al lanzar cada instancia: build-ami.sh cambia
# el parámetro y hace instance refresh, sin tocar Terraform.

locals {
  compute = var.compute_enabled ? 1 : 0
  ami_ref = "resolve:ssm:${local.ssm_prefix}/ami_id"

  # Scripts de Magento que las instancias toman de S3 (sobrescriben los de la AMI): al arrancar (user-data)
  # y antes de cada cambio de release (documento SSM). Una corrección solo requiere terraform apply.
  # clave: ruta dentro de ami/  →  valor: destino y permisos en la instancia
  deploy_tooling = {
    "bin/magento-deploy"          = { dest = "/usr/local/bin/magento-deploy", mode = "755" }
    "bin/magento-render-env"      = { dest = "/usr/local/bin/magento-render-env", mode = "755" }
    "bin/magento-bootstrap"       = { dest = "/usr/local/bin/magento-bootstrap", mode = "755" }
    "bin/magento-switch-release"  = { dest = "/usr/local/bin/magento-switch-release", mode = "755" }
    "bin/magento-cron"            = { dest = "/usr/local/bin/magento-cron", mode = "755" }
    "bin/magento-lifecycle-watch" = { dest = "/usr/local/bin/magento-lifecycle-watch", mode = "755" }
    "lib/common.sh"               = { dest = "/usr/local/lib/magento/common.sh", mode = "644" }
  }
  # Comandos de shell que bajan esos scripts (los usan el user-data y el documento SSM de cambio de release)
  tooling_sync = [
    for src, f in local.deploy_tooling :
    "aws s3 cp --region ${var.aws_region} --only-show-errors s3://${aws_s3_bucket.artifacts.id}/tooling/${src} ${f.dest} && chmod ${f.mode} ${f.dest}"
  ]

  # Datos del ambiente (sin secretos) que el user-data escribe en /etc/magento.env
  bootstrap_vars = {
    environment      = var.environment
    region           = var.aws_region
    ssm_prefix       = local.ssm_prefix
    app_secret_arn   = aws_secretsmanager_secret.app.arn
    build_secret_arn = aws_secretsmanager_secret.build.arn
    artifact_bucket  = aws_s3_bucket.artifacts.id
    backup_bucket    = aws_s3_bucket.backups.id
    efs_id           = aws_efs_file_system.media.id
    asg_name         = "${local.name}-web"
    log_prefix       = "/${local.name}"
    base_url         = var.base_url
    admin_frontname  = var.admin_frontname
    magento_locales  = var.magento_locales
    magento_edition  = local.cfg.magento.edition
    magento_version  = local.cfg.magento.version
    install_language = var.install_language
    install_currency = var.install_currency
    install_timezone = var.install_timezone
    switch_doc       = "${local.name}-switch-release"
    varnish_doc      = "${local.name}-varnish-vcl"
    deploy_tooling   = local.deploy_tooling
    cache_host       = aws_elasticache_replication_group.cache.primary_endpoint_address
    # Config global de Composer para la EC2 de deploy (avisos aceptados en magento.infra.yaml)
    composer_config = jsonencode({
      config = {
        policy = {
          advisories = {
            ignore-id = {
              for id, reason in try(local.cfg.composer.ignore_advisories, {}) :
              id => { reason = reason, on-audit = false }
            }
          }
        }
      }
    })
  }
}

# La AMI la publica scripts/build-ami.sh en /magento/<env>/ami_id (no la gestiona Terraform)
data "aws_ssm_parameters_by_path" "env" {
  count = local.compute
  path  = local.ssm_prefix
}

# ======================= Parámetros SSM =======================
resource "aws_ssm_parameter" "deploy_ref" {
  name  = "${local.ssm_prefix}/deploy_ref"
  type  = "String"
  value = "none" # lo escribe scripts/deploy.sh (s3://<artifacts>/source/<sha>.tar.gz)

  lifecycle {
    ignore_changes = [value] # lo cambia scripts/deploy.sh
  }
}

# Bucket donde scripts/deploy.sh --source sube el código (lo lee el CI, que no conoce Terraform)
resource "aws_ssm_parameter" "artifact_bucket" {
  name  = "${local.ssm_prefix}/artifact_bucket"
  type  = "String"
  value = aws_s3_bucket.artifacts.id
}

resource "aws_ssm_parameter" "current_vcl" {
  name  = "${local.ssm_prefix}/current_vcl"
  type  = "String"
  value = "none"

  lifecycle {
    ignore_changes = [value] # lo actualiza el deploy
  }
}

resource "aws_ssm_parameter" "current_release" {
  name  = "${local.ssm_prefix}/current_release"
  type  = "String"
  value = "none"

  lifecycle {
    ignore_changes = [value] # lo actualiza el deploy
  }
}

resource "aws_ssm_parameter" "cron_paused" {
  name  = "${local.ssm_prefix}/cron_paused"
  type  = "String"
  value = "0"

  lifecycle {
    ignore_changes = [value]
  }
}

# ======================= Launch templates =======================
resource "aws_launch_template" "web" {
  count                  = local.compute
  name                   = "${local.name}-web"
  image_id               = local.ami_ref
  instance_type          = var.web_instance_type
  update_default_version = true

  iam_instance_profile {
    arn = aws_iam_instance_profile.this["web"].arn
  }

  network_interfaces {
    device_index                = 0
    associate_public_ip_address = false
    security_groups             = [aws_security_group.web.id]
    delete_on_termination       = true
  }

  # IMDSv2 obligatorio (token). hop_limit 1: el token no sale de la instancia (no hay contenedores).
  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
    http_protocol_ipv6          = "disabled"
    instance_metadata_tags      = "enabled"
  }

  block_device_mappings {
    device_name = var.root_device_name
    ebs {
      volume_type           = "gp3"
      volume_size           = 40
      encrypted             = true # aws/ebs
      delete_on_termination = true
    }
  }

  monitoring {
    enabled = var.web_detailed_monitoring
  }

  user_data = base64encode(templatefile("${path.module}/templates/web-user-data.sh.tftpl", merge(local.bootstrap_vars, { role = "web" })))

  tag_specifications {
    resource_type = "instance"
    tags = {
      Name        = "${local.name}-web"
      Role        = "web"
      Project     = "magento"
      Environment = var.environment
    }
  }

  tag_specifications {
    resource_type = "volume"
    tags = {
      Name        = "${local.name}-web"
      Project     = "magento"
      Environment = var.environment
    }
  }

  lifecycle {
    precondition {
      condition     = contains(data.aws_ssm_parameters_by_path.env[0].names, "${local.ssm_prefix}/ami_id")
      error_message = "compute_enabled = true requiere la AMI base: corre primero scripts/build-ami.sh <env>."
    }
  }
}

resource "aws_s3_object" "deploy_tooling" {
  for_each    = local.deploy_tooling
  bucket      = aws_s3_bucket.artifacts.id
  key         = "tooling/${each.key}"
  source      = "${path.module}/../../ami/${each.key}"
  source_hash = filemd5("${path.module}/../../ami/${each.key}")
}

resource "aws_launch_template" "deploy" {
  count                                = local.compute
  name                                 = "${local.name}-deploy"
  image_id                             = local.ami_ref
  instance_type                        = var.deploy_instance_type
  instance_initiated_shutdown_behavior = "terminate"
  update_default_version               = true

  iam_instance_profile {
    arn = aws_iam_instance_profile.this["deploy"].arn
  }

  network_interfaces {
    device_index                = 0
    associate_public_ip_address = false
    security_groups             = [aws_security_group.deploy.id]
    subnet_id                   = var.private_subnet_ids[0]
    delete_on_termination       = true
  }

  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
    http_protocol_ipv6          = "disabled"
  }

  block_device_mappings {
    device_name = var.root_device_name
    ebs {
      volume_type           = "gp3"
      volume_size           = 80
      encrypted             = true # aws/ebs
      delete_on_termination = true
    }
  }

  tag_specifications {
    resource_type = "instance"
    tags = {
      Name        = "${local.name}-deploy"
      Role        = "deploy"
      Project     = "magento"
      Environment = var.environment
    }
  }

  tag_specifications {
    resource_type = "volume"
    tags = {
      Name        = "${local.name}-deploy"
      Project     = "magento"
      Environment = var.environment
    }
  }

  user_data = base64encode(templatefile("${path.module}/templates/web-user-data.sh.tftpl", merge(local.bootstrap_vars, { role = "deploy" })))

  lifecycle {
    precondition {
      condition     = contains(data.aws_ssm_parameters_by_path.env[0].names, "${local.ssm_prefix}/ami_id")
      error_message = "compute_enabled = true requiere la AMI base: corre primero scripts/build-ami.sh <env>."
    }
  }
}

# ======================= ASG web (sirve tráfico y corre cron) =======================
resource "aws_autoscaling_group" "web" {
  count               = local.compute
  name                = "${local.name}-web"
  vpc_zone_identifier = local.run_subnets
  min_size            = var.web_min_size
  max_size            = var.web_max_size
  desired_capacity    = var.web_min_size

  target_group_arns         = [aws_lb_target_group.web.arn]
  health_check_type         = "ELB"
  health_check_grace_period = 300
  default_instance_warmup   = 120

  # Solo instancias bajo demanda (sin Spot)
  launch_template {
    id      = aws_launch_template.web[0].id
    version = "$Latest"
  }

  instance_refresh {
    strategy = "Rolling"
    preferences {
      min_healthy_percentage = 66
      instance_warmup        = 120
    }
  }

  # No cortar trabajos de cron al reducir capacidad: la instancia espera (máx. 10 min)
  # a que no haya procesos bin/magento y completa el hook (script en la AMI, Fase 2).
  initial_lifecycle_hook {
    name                 = "wait-for-cron"
    lifecycle_transition = "autoscaling:EC2_INSTANCE_TERMINATING"
    heartbeat_timeout    = 600
    default_result       = "CONTINUE"
  }

  enabled_metrics = [
    "GroupDesiredCapacity", "GroupInServiceInstances", "GroupMinSize", "GroupMaxSize",
    "GroupPendingInstances", "GroupTerminatingInstances",
  ]

  tag {
    key                 = "Name"
    value               = "${local.name}-web"
    propagate_at_launch = true
  }

  lifecycle {
    ignore_changes = [desired_capacity]
  }
}

resource "aws_autoscaling_policy" "web_cpu" {
  count                  = local.compute
  name                   = "cpu-${var.web_cpu_target}"
  autoscaling_group_name = aws_autoscaling_group.web[0].name
  policy_type            = "TargetTrackingScaling"

  target_tracking_configuration {
    predefined_metric_specification {
      predefined_metric_type = "ASGAverageCPUUtilization"
    }
    target_value = var.web_cpu_target
  }
}

# ======================= Documentos SSM =======================
# Cambio de release en las instancias web (la lógica vive en la AMI: /usr/local/bin/magento-switch-release)
resource "aws_ssm_document" "switch_release" {
  name            = "${local.name}-switch-release"
  document_type   = "Command"
  document_format = "YAML"

  content = yamlencode({
    schemaVersion = "2.2"
    description   = "Activa una release de Magento (S3 → /var/www/current)"
    parameters = {
      sha = {
        type           = "String"
        allowedPattern = "^[a-zA-Z0-9._-]+$"
      }
    }
    mainSteps = [{
      action = "aws:runShellScript"
      name   = "switch"
      inputs = {
        timeoutSeconds = "900"
        runCommand     = concat(["set -e"], local.tooling_sync, ["/usr/local/bin/magento-switch-release '{{ sha }}'"])
      }
    }]
  })
}

# VCL de Magento en Varnish (en caliente, sin perder la caché)
resource "aws_ssm_document" "varnish_vcl" {
  name            = "${local.name}-varnish-vcl"
  document_type   = "Command"
  document_format = "YAML"

  content = yamlencode({
    schemaVersion = "2.2"
    description   = "Carga el VCL de una release en Varnish"
    parameters = {
      sha = {
        type           = "String"
        allowedPattern = "^[a-zA-Z0-9._-]+$"
      }
    }
    mainSteps = [{
      action = "aws:runShellScript"
      name   = "vcl"
      inputs = {
        timeoutSeconds = "120"
        runCommand     = ["/usr/local/bin/varnish-apply-vcl '{{ sha }}'"]
      }
    }]
  })
}

# Sesiones SSM como www-data (dueño de Magento), con registro en CloudWatch
resource "aws_ssm_document" "session" {
  name            = "${local.name}-session"
  document_type   = "Session"
  document_format = "JSON"

  content = jsonencode({
    schemaVersion = "1.0"
    description   = "Shell de Magento como www-data"
    sessionType   = "Standard_Stream"
    inputs = {
      runAsEnabled                = true
      runAsDefaultUser            = "www-data"
      idleSessionTimeout          = "30"
      maxSessionDuration          = "240"
      cloudWatchLogGroupName      = aws_cloudwatch_log_group.this["ssm-sessions"].name
      cloudWatchStreamingEnabled  = true
      cloudWatchEncryptionEnabled = false
      s3EncryptionEnabled         = false
      shellProfile = {
        linux = "cd /var/www/current 2>/dev/null || cd /var/www; umask 0002"
      }
    }
  })
}
