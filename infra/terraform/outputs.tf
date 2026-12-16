output "rds_endpoint" {
  value = aws_rds_cluster.magento.endpoint
}

output "opensearch_endpoint" {
  value = aws_opensearch_domain.magento.endpoint
}

output "valkey_cache_endpoint" {
  value = aws_elasticache_replication_group.cache.primary_endpoint_address
}

output "valkey_session_endpoint" {
  value = aws_elasticache_replication_group.session.primary_endpoint_address
}

output "efs_id" {
  value = aws_efs_file_system.media.id
}

output "mq_endpoint" {
  value = local.mq_enabled ? aws_mq_broker.rabbitmq[0].instances[0].endpoints[0] : null
}

output "app_secret_arn" {
  description = "Secreto con credenciales para env.php"
  value       = aws_secretsmanager_secret.app.arn
}

output "artifact_bucket" {
  value = aws_s3_bucket.artifacts.id
}

output "backup_bucket" {
  value = aws_s3_bucket.backups.id
}

output "varnish_private_ips" {
  description = "IPs estables de Varnish (http_cache_hosts en env.php; las asigna AWS)"
  value       = local.varnish_ips
}

output "internal_alb_dns_name" {
  description = "Backend de Varnish (vía HAProxy local en cada EC2 de Varnish)"
  value       = data.aws_lb.internal.dns_name
}

output "varnish_target_group_arn" {
  description = "Target group al que se cambia la acción por defecto del listener el día de salida"
  value       = aws_lb_target_group.varnish.arn
}

output "web_target_group_arn" {
  description = "Target group al que se cambia la acción por defecto del listener del ALB interno"
  value       = aws_lb_target_group.web.arn
}

output "deploy_launch_template_id" {
  value = var.compute_enabled ? aws_launch_template.deploy[0].id : null
}

output "web_asg_name" {
  value = var.compute_enabled ? aws_autoscaling_group.web[0].name : null
}

output "instance_profiles" {
  value = { for k, v in aws_iam_instance_profile.this : k => v.name }
}

output "security_group_ids" {
  value = {
    web    = aws_security_group.web.id
    deploy = aws_security_group.deploy.id
    packer = aws_security_group.packer.id
  }
}

# ---------- Para scripts/build-ami.sh y scripts/deploy.sh ----------
output "aws_region" {
  value = var.aws_region
}

output "packer_subnet_id" {
  value = var.private_subnet_ids[0]
}

output "packer_instance_profile" {
  value = aws_iam_instance_profile.this["packer"].name
}

output "deploy_launch_template_name" {
  value = var.compute_enabled ? aws_launch_template.deploy[0].name : null
}

output "ssm_session_document" {
  description = "aws ssm start-session --target <instancia> --document-name <este>"
  value       = aws_ssm_document.session.name
}

output "operator_policy_arn" {
  value = aws_iam_policy.operator.arn
}

output "build_secret_arn" {
  value = aws_secretsmanager_secret.build.arn
}

output "deployer_policy_arn" {
  description = "Política para el rol del CI del repositorio de Magento"
  value       = var.compute_enabled ? aws_iam_policy.deployer[0].arn : null
}

output "rds_reader_endpoint" {
  value = aws_rds_cluster.magento.reader_endpoint
}

output "github_deploy_role_arn" {
  description = "Rol que asume GitHub Actions (variable AWS_DEPLOY_ROLE_ARN del repositorio de Magento)"
  value       = local.github_enabled ? aws_iam_role.github_deploy[0].arn : null
}

output "composer_config" {
  description = "Config de Composer del ambiente (avisos de seguridad aceptados) para el composer.json del repositorio de Magento"
  value       = local.bootstrap_vars.composer_config
}
