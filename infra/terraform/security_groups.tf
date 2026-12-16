# Un security group por capa. Nada abierto a internet salvo el ALB (existente). Sin SSH: acceso por SSM.

resource "aws_security_group" "varnish" {
  name        = "${local.name}-varnish"
  description = "Varnish: recibe del ALB"
  vpc_id      = var.vpc_id
}

resource "aws_security_group" "web" {
  name        = "${local.name}-web"
  description = "ASG web (nginx + PHP + cron)"
  vpc_id      = var.vpc_id
}

resource "aws_security_group" "deploy" {
  name        = "${local.name}-deploy"
  description = "EC2 temporal de deploy"
  vpc_id      = var.vpc_id
}

resource "aws_security_group" "packer" {
  name        = "${local.name}-packer"
  description = "Instancia temporal de Packer: sin entrada (acceso por SSM)"
  vpc_id      = var.vpc_id
}

resource "aws_security_group" "rds" {
  name        = "${local.name}-rds"
  description = "RDS MySQL"
  vpc_id      = var.vpc_id
}

resource "aws_security_group" "opensearch" {
  name        = "${local.name}-opensearch"
  description = "OpenSearch"
  vpc_id      = var.vpc_id
}

resource "aws_security_group" "valkey" {
  name        = "${local.name}-valkey"
  description = "ElastiCache Valkey"
  vpc_id      = var.vpc_id
}

resource "aws_security_group" "efs" {
  name        = "${local.name}-efs"
  description = "EFS media"
  vpc_id      = var.vpc_id
}

resource "aws_security_group" "mq" {
  name        = "${local.name}-mq"
  description = "Amazon MQ RabbitMQ"
  vpc_id      = var.vpc_id
}

resource "aws_security_group" "endpoints" {
  count       = var.create_interface_endpoints ? 1 : 0
  name        = "${local.name}-vpce"
  description = "VPC interface endpoints"
  vpc_id      = var.vpc_id
}

# ---------- Reglas de entrada ----------
locals {
  ingress_rules = {
    varnish_from_alb   = { sg = aws_security_group.varnish.id, from = var.alb_security_group_id, port = 443 }
    web_from_ialb      = { sg = aws_security_group.web.id, from = var.internal_alb_security_group_id, port = 443 }
    rds_from_web       = { sg = aws_security_group.rds.id, from = aws_security_group.web.id, port = 3306 }
    rds_from_deploy    = { sg = aws_security_group.rds.id, from = aws_security_group.deploy.id, port = 3306 }
    os_from_web        = { sg = aws_security_group.opensearch.id, from = aws_security_group.web.id, port = 443 }
    os_from_deploy     = { sg = aws_security_group.opensearch.id, from = aws_security_group.deploy.id, port = 443 }
    valkey_from_web    = { sg = aws_security_group.valkey.id, from = aws_security_group.web.id, port = 6379 }
    valkey_from_deploy = { sg = aws_security_group.valkey.id, from = aws_security_group.deploy.id, port = 6379 }
    efs_from_web       = { sg = aws_security_group.efs.id, from = aws_security_group.web.id, port = 2049 }
    efs_from_deploy    = { sg = aws_security_group.efs.id, from = aws_security_group.deploy.id, port = 2049 }
    mq_from_web        = { sg = aws_security_group.mq.id, from = aws_security_group.web.id, port = 5671 }
    mq_from_deploy     = { sg = aws_security_group.mq.id, from = aws_security_group.deploy.id, port = 5671 }
    varnish_purge_web  = { sg = aws_security_group.varnish.id, from = aws_security_group.web.id, port = 6081 }    # PURGE desde Magento
    varnish_purge_dep  = { sg = aws_security_group.varnish.id, from = aws_security_group.deploy.id, port = 6081 } # cache:flush en deploy
  }
}

resource "aws_vpc_security_group_ingress_rule" "this" {
  for_each                     = local.ingress_rules
  security_group_id            = each.value.sg
  referenced_security_group_id = each.value.from
  ip_protocol                  = "tcp"
  from_port                    = each.value.port
  to_port                      = each.value.port
  description                  = each.key
}

resource "aws_vpc_security_group_ingress_rule" "endpoints_from_vpc" {
  count             = var.create_interface_endpoints ? 1 : 0
  security_group_id = aws_security_group.endpoints[0].id
  cidr_ipv4         = data.aws_vpc.this.cidr_block
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
  description       = "HTTPS desde la VPC"
}

# ---------- Reglas de salida ----------
# Las capas de cómputo salen a todo (NAT, S3, APIs externas, servicios de datos).
resource "aws_vpc_security_group_egress_rule" "all" {
  for_each = {
    varnish = aws_security_group.varnish.id
    web     = aws_security_group.web.id
    deploy  = aws_security_group.deploy.id
    packer  = aws_security_group.packer.id
  }
  security_group_id = each.value
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "-1"
  description       = "salida general"
}
