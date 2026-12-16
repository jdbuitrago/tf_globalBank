resource "aws_cloudwatch_log_group" "this" {
  for_each          = toset(["nginx", "php-fpm", "magento", "varnish", "deploy", "bootstrap", "ssm-sessions"])
  name              = "/${local.name}/${each.value}"
  retention_in_days = var.log_retention_days
}

# Sin kms_master_key_id: CloudWatch no puede publicar en un topic cifrado con la llave administrada aws/sns
# (su política no admite cloudwatch.amazonaws.com). Las alarmas no llevan datos sensibles.
resource "aws_sns_topic" "alarms" {
  name = "${local.name}-alarms"
}

resource "aws_sns_topic_policy" "alarms" {
  arn = aws_sns_topic.alarms.arn
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "CloudWatchAlarms"
        Effect    = "Allow"
        Principal = { Service = "cloudwatch.amazonaws.com" }
        Action    = "sns:Publish"
        Resource  = aws_sns_topic.alarms.arn
        Condition = { StringEquals = { "aws:SourceAccount" = data.aws_caller_identity.current.account_id } }
      },
      {
        Sid       = "DenyInsecureTransport"
        Effect    = "Deny"
        Principal = "*"
        Action    = "sns:Publish"
        Resource  = aws_sns_topic.alarms.arn
        Condition = { Bool = { "aws:SecureTransport" = "false" } }
      },
    ]
  })
}

resource "aws_sns_topic_subscription" "email" {
  count     = var.alarm_email != "" ? 1 : 0
  topic_arn = aws_sns_topic.alarms.arn
  protocol  = "email"
  endpoint  = var.alarm_email
}

locals {
  alarm_actions = [aws_sns_topic.alarms.arn]
}

# ---------- Entrada (ALB → Varnish) ----------
resource "aws_cloudwatch_metric_alarm" "alb_5xx" {
  alarm_name          = "${local.name}-5xx"
  namespace           = "AWS/ApplicationELB"
  metric_name         = "HTTPCode_Target_5XX_Count"
  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 50
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  dimensions = {
    LoadBalancer = data.aws_lb.existing.arn_suffix
    TargetGroup  = aws_lb_target_group.varnish.arn_suffix
  }
  alarm_actions = local.alarm_actions
  ok_actions    = local.alarm_actions
}

resource "aws_cloudwatch_metric_alarm" "alb_latency" {
  alarm_name          = "${local.name}-latencia-p95"
  namespace           = "AWS/ApplicationELB"
  metric_name         = "TargetResponseTime"
  extended_statistic  = "p95"
  period              = 300
  evaluation_periods  = 2
  threshold           = 3
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  dimensions = {
    LoadBalancer = data.aws_lb.existing.arn_suffix
    TargetGroup  = aws_lb_target_group.varnish.arn_suffix
  }
  alarm_actions = local.alarm_actions
  ok_actions    = local.alarm_actions
}

resource "aws_cloudwatch_metric_alarm" "varnish_unhealthy" {
  alarm_name          = "${local.name}-varnish-caido"
  namespace           = "AWS/ApplicationELB"
  metric_name         = "UnHealthyHostCount"
  statistic           = "Maximum"
  period              = 60
  evaluation_periods  = 3
  threshold           = 0
  comparison_operator = "GreaterThanThreshold"
  dimensions = {
    LoadBalancer = data.aws_lb.existing.arn_suffix
    TargetGroup  = aws_lb_target_group.varnish.arn_suffix
  }
  alarm_actions = local.alarm_actions
  ok_actions    = local.alarm_actions
}

resource "aws_cloudwatch_metric_alarm" "web_unhealthy" {
  alarm_name          = "${local.name}-web-caido"
  namespace           = "AWS/ApplicationELB"
  metric_name         = "UnHealthyHostCount"
  statistic           = "Maximum"
  period              = 60
  evaluation_periods  = 3
  threshold           = 0
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  dimensions = {
    LoadBalancer = data.aws_lb.internal.arn_suffix
    TargetGroup  = aws_lb_target_group.web.arn_suffix
  }
  alarm_actions = local.alarm_actions
  ok_actions    = local.alarm_actions
}

# ---------- RDS ----------
resource "aws_cloudwatch_metric_alarm" "rds_cpu" {
  alarm_name          = "${local.name}-rds-cpu"
  namespace           = "AWS/RDS"
  metric_name         = "CPUUtilization"
  statistic           = "Average"
  period              = 300
  evaluation_periods  = 3
  threshold           = 80
  comparison_operator = "GreaterThanThreshold"
  dimensions = {
    DBClusterIdentifier = aws_rds_cluster.magento.cluster_identifier
  }
  alarm_actions = local.alarm_actions
  ok_actions    = local.alarm_actions
}

# Aurora crece el almacenamiento solo; lo que se vigila es la memoria libre de la escritora
resource "aws_cloudwatch_metric_alarm" "rds_memoria" {
  alarm_name          = "${local.name}-rds-memoria"
  namespace           = "AWS/RDS"
  metric_name         = "FreeableMemory"
  statistic           = "Minimum"
  period              = 300
  evaluation_periods  = 3
  threshold           = 256 * 1024 * 1024 # 256 MB
  comparison_operator = "LessThanThreshold"
  dimensions = {
    DBInstanceIdentifier = aws_rds_cluster_instance.magento[0].identifier
  }
  alarm_actions = local.alarm_actions
  ok_actions    = local.alarm_actions
}

# ---------- OpenSearch ----------
resource "aws_cloudwatch_metric_alarm" "opensearch_red" {
  alarm_name          = "${local.name}-opensearch-rojo"
  namespace           = "AWS/ES"
  metric_name         = "ClusterStatus.red"
  statistic           = "Maximum"
  period              = 60
  evaluation_periods  = 1
  threshold           = 1
  comparison_operator = "GreaterThanOrEqualToThreshold"
  dimensions = {
    DomainName = aws_opensearch_domain.magento.domain_name
    ClientId   = data.aws_caller_identity.current.account_id
  }
  alarm_actions = local.alarm_actions
  ok_actions    = local.alarm_actions
}

# ---------- Valkey ----------
resource "aws_cloudwatch_metric_alarm" "valkey_memory" {
  for_each = {
    cache   = aws_elasticache_replication_group.cache.id
    session = aws_elasticache_replication_group.session.id
  }
  alarm_name          = "${local.name}-valkey-${each.key}-memoria"
  namespace           = "AWS/ElastiCache"
  metric_name         = "DatabaseMemoryUsagePercentage"
  statistic           = "Maximum"
  period              = 300
  evaluation_periods  = 2
  threshold           = 85
  comparison_operator = "GreaterThanThreshold"
  dimensions = {
    CacheClusterId = "${each.value}-001" # nodo primario
  }
  alarm_actions = local.alarm_actions
  ok_actions    = local.alarm_actions
}
