# Ruta de una petición: ALB público existente → HAProxy :443 (TLS) → Varnish :6081 → HAProxy (TLS) → ALB interno existente :443 → ASG web :443
# No se crea ningún balanceador: se reutilizan los dos ALB existentes y solo se agregan target groups.

# ======================= ALB interno existente =======================
# Target group del ASG web. Se conecta al listener del ALB interno con la CLI (ver README),
# porque el listener es existente y no lo gestiona este Terraform.
resource "aws_lb_target_group" "web" {
  name                 = "${local.name}-web"
  port                 = 443
  protocol             = "HTTPS"
  vpc_id               = var.vpc_id
  target_type          = "instance"
  deregistration_delay = 30

  health_check {
    protocol            = "HTTPS"
    path                = "/health_check.php"
    port                = "traffic-port"
    matcher             = "200"
    healthy_threshold   = 2
    unhealthy_threshold = 2
    interval            = 10
  }
}

# ======================= Varnish =======================
data "aws_ami" "ubuntu" {
  most_recent = true
  owners      = ["099720109477"] # Canonical
  filter {
    name   = "name"
    values = ["ubuntu/images/hvm-ssd-gp3/ubuntu-*-${local.cfg.os.ubuntu}-arm64-server-*"]
  }
}

# La ENI conserva su IP privada aunque la instancia se reemplace (Magento purga a esa IP)
resource "aws_network_interface" "varnish" {
  count           = var.varnish_count
  subnet_id       = local.subnets_ab[count.index]
  security_groups = [aws_security_group.varnish.id]

  tags = {
    Name = "${local.name}-varnish-${count.index + 1}"
  }
}

resource "aws_instance" "varnish" {
  count                = var.varnish_count
  ami                  = var.varnish_ami_id != "" ? var.varnish_ami_id : data.aws_ami.ubuntu.id
  instance_type        = var.varnish_instance_type
  iam_instance_profile = aws_iam_instance_profile.this["varnish"].name

  primary_network_interface {
    network_interface_id = aws_network_interface.varnish[count.index].id
  }

  # IMDSv2 obligatorio (token), igual que en los launch templates.
  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
    http_protocol_ipv6          = "disabled"
  }

  root_block_device {
    volume_type           = "gp3"
    volume_size           = 20
    encrypted             = true # aws/ebs
    delete_on_termination = true
  }

  user_data = templatefile("${path.module}/templates/varnish-user-data.sh.tftpl", {
    package_repo    = var.varnish_package_repo
    cache_size      = var.varnish_cache_size
    backend_host    = data.aws_lb.internal.dns_name
    backend_port    = var.internal_alb_listener_port
    region          = var.aws_region
    ssm_prefix      = local.ssm_prefix
    artifact_bucket = aws_s3_bucket.artifacts.id
  })

  tags = {
    Name = "${local.name}-varnish-${count.index + 1}"
    Role = "varnish"
  }

  lifecycle {
    ignore_changes = [ami, user_data] # el VCL lo actualiza el deploy, no Terraform
  }
}

# ======================= ALB público existente =======================
resource "aws_lb_target_group" "varnish" {
  name                 = "${local.name}-varnish"
  port                 = 443
  protocol             = "HTTPS"
  vpc_id               = var.vpc_id
  target_type          = "instance"
  deregistration_delay = 30

  health_check {
    protocol            = "HTTPS"
    path                = "/health_check.php"
    port                = "traffic-port"
    matcher             = "200"
    healthy_threshold   = 2
    unhealthy_threshold = 3
    interval            = 15
  }
}

resource "aws_lb_target_group_attachment" "varnish" {
  count            = var.varnish_count
  target_group_arn = aws_lb_target_group.varnish.arn
  target_id        = aws_instance.varnish[count.index].id
  port             = 443
}
