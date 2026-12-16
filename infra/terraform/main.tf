locals {
  cfg   = yamldecode(file("${path.module}/../../magento.infra.yaml"))
  name  = "magento-${var.environment}"
  maint = local.cfg.maintenance[var.environment]

  is_prod = var.environment == "production"

  # Subnets donde corren los recursos: solo la primera con single_az; si no, las dos primeras (zonas distintas).
  subnets_ab = var.single_az ? [var.private_subnet_ids[0]] : slice(var.private_subnet_ids, 0, 2)
  # Subnets para el ASG web y EFS
  run_subnets = var.single_az ? [var.private_subnet_ids[0]] : var.private_subnet_ids

  ssm_prefix = "/magento/${var.environment}"
}

data "aws_caller_identity" "current" {}
data "aws_region" "current" {}

data "aws_vpc" "this" {
  id = var.vpc_id
}

data "aws_subnet" "private" {
  for_each = toset(var.private_subnet_ids)
  id       = each.value
}

locals {
  primary_az = data.aws_subnet.private[var.private_subnet_ids[0]].availability_zone
}

check "single_az_coherente" {
  assert {
    condition     = !var.single_az || (var.varnish_count == 1 && var.opensearch_instance_count == 1 && var.db_instance_count == 1)
    error_message = "Con single_az = true usa varnish_count = 1, opensearch_instance_count = 1 y db_instance_count = 1."
  }
}

check "subnets_privadas" {
  assert {
    condition     = alltrue([for s in var.private_subnet_ids : !data.aws_subnet.private[s].map_public_ip_on_launch])
    error_message = "Alguna subnet asigna IP pública automáticamente: usa subnets privadas."
  }
}

check "subnets_en_zonas_distintas" {
  assert {
    condition     = length(distinct([for s in var.private_subnet_ids : data.aws_subnet.private[s].availability_zone])) >= 2
    error_message = "RDS y ElastiCache necesitan subnets en al menos 2 zonas distintas."
  }
}

data "aws_lb" "existing" {
  arn = var.alb_arn

  lifecycle {
    postcondition {
      condition     = self.load_balancer_type == "application" && !self.internal && self.vpc_id == var.vpc_id
      error_message = "alb_arn debe ser un ALB público (internet-facing) en vpc_id."
    }
    postcondition {
      condition     = contains(self.security_groups, var.alb_security_group_id)
      error_message = "alb_security_group_id no es un security group del ALB público."
    }
  }
}

data "aws_lb" "internal" {
  arn = var.internal_alb_arn

  lifecycle {
    postcondition {
      condition     = self.load_balancer_type == "application" && self.internal && self.vpc_id == var.vpc_id
      error_message = "internal_alb_arn debe ser un ALB interno en vpc_id."
    }
    postcondition {
      condition     = contains(self.security_groups, var.internal_alb_security_group_id)
      error_message = "internal_alb_security_group_id no es un security group del ALB interno."
    }
  }
}

# IPs de Varnish: las asigna AWS a la ENI de cada Varnish (sin riesgo de choque) y no cambian aunque se
# reemplace la instancia, porque la ENI es un recurso aparte. Magento las usa para purgar (http_cache_hosts).
locals {
  varnish_ips = aws_network_interface.varnish[*].private_ip
}
