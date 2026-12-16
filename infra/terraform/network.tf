# VPC endpoints: menos tráfico por NAT y acceso privado a S3, SSM, Secrets Manager y CloudWatch.
# Si la VPC ya los tiene, create_vpc_endpoints = false.

data "aws_route_table" "private" {
  for_each  = var.create_vpc_endpoints ? toset(var.private_subnet_ids) : toset([])
  subnet_id = each.value
}

resource "aws_vpc_endpoint" "s3" {
  count             = var.create_vpc_endpoints ? 1 : 0
  vpc_id            = var.vpc_id
  service_name      = "com.amazonaws.${var.aws_region}.s3"
  vpc_endpoint_type = "Gateway"
  route_table_ids   = distinct([for rt in data.aws_route_table.private : rt.id])

  tags = {
    Name = "${local.name}-s3"
  }
}

locals {
  interface_endpoints = var.create_interface_endpoints ? toset([
    "ssm", "ssmmessages", "ec2messages", "secretsmanager", "logs", "monitoring",
  ]) : toset([])
}

resource "aws_vpc_endpoint" "interface" {
  for_each            = local.interface_endpoints
  vpc_id              = var.vpc_id
  service_name        = "com.amazonaws.${var.aws_region}.${each.value}"
  vpc_endpoint_type   = "Interface"
  subnet_ids          = local.subnets_ab
  security_group_ids  = [aws_security_group.endpoints[0].id]
  private_dns_enabled = true

  tags = {
    Name = "${local.name}-${each.value}"
  }
}
