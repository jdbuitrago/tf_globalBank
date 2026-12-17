# AMI base de Magento (web y deploy). Lleva el sistema operativo y el runtime, nunca el código.
# Versiones: magento.infra.yaml. Instalación: ami/install.sh (un solo script).
# Uso: scripts/build-ami.sh <staging|production>  (lee los datos de red de los outputs de Terraform)

packer {
  required_plugins {
    amazon = {
      source  = "github.com/hashicorp/amazon"
      version = ">= 1.3.0"
    }
  }
}

variable "env" {
  type = string
  validation {
    condition     = contains(["staging", "production"], var.env)
    error_message = "El valor de env debe ser staging o production."
  }
}

variable "region" {
  type = string
}

variable "subnet_id" {
  description = "Subnet privada (output packer_subnet_id de Terraform)"
  type        = string
}

variable "security_group_id" {
  description = "SG magento-<env>-packer (sin entrada; acceso por SSM)"
  type        = string
}

variable "iam_instance_profile" {
  description = "Instance profile magento-<env>-packer"
  type        = string
}

variable "instance_type" {
  description = "Instancia temporal de Packer (Graviton). 8 GiB: compilar efs-utils (Rust + AWS-LC FIPS) no cabe en 4 GiB."
  type        = string
  default     = "c8g.xlarge"
}

locals {
  cfg        = yamldecode(file("${path.root}/../magento.infra.yaml"))
  ubuntu     = local.cfg.os.ubuntu
  php        = local.cfg.php.version
  build_time = formatdate("YYYYMMDD-hhmm", timestamp())
  # La AMI es una sola para todos los ambientes (staging la prueba; producción usa la misma con
  # scripts/promote-ami.sh): nombre y etiquetas neutrales. BuiltIn dice dónde se horneó; los ambientes
  # que la usan quedan en las etiquetas PromotedTo<Ambiente> que pone promote-ami.sh.
  ami_tags = {
    Name        = "magento-base"
    Project     = "magento"
    ManagedBy   = "packer"
    BuiltIn     = var.env
    ubuntu      = local.ubuntu
    php_minor   = local.php
    nginx_minor = local.cfg.nginx.version
  }
  # La instancia temporal de Packer sí es del ambiente donde corre (red, costos)
  run_tags = merge(local.ami_tags, {
    Name        = "magento-${var.env}-packer"
    Environment = var.env
  })
}

source "amazon-ebs" "magento" {
  region        = var.region
  ami_name      = "magento-base-ubuntu${local.ubuntu}-php${local.php}-${local.build_time}"
  instance_type = var.instance_type

  # Última Ubuntu LTS oficial de Canonical, arm64, de la versión fijada en el YAML
  source_ami_filter {
    filters = {
      name                = "ubuntu/images/hvm-ssd-gp3/ubuntu-*-${local.ubuntu}-arm64-server-*"
      virtualization-type = "hvm"
      root-device-type    = "ebs"
      architecture        = "arm64"
    }
    owners      = ["099720109477"] # Canonical
    most_recent = true
  }

  # Red privada, sin IP pública, sin puertos abiertos: Packer entra por SSM Session Manager
  subnet_id                   = var.subnet_id
  security_group_id           = var.security_group_id
  associate_public_ip_address = false
  iam_instance_profile        = var.iam_instance_profile
  communicator                = "ssh"
  ssh_username                = "ubuntu"
  ssh_interface               = "session_manager"
  temporary_key_pair_type     = "ed25519"

  # IMDSv2 obligatorio en la instancia de Packer y en la AMI resultante
  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }
  imds_support = "v2.0"

  # Disco cifrado (aws/ebs): la AMI y sus snapshots quedan cifrados
  launch_block_device_mappings {
    device_name           = "/dev/sda1"
    volume_size           = 20
    volume_type           = "gp3"
    encrypted             = true
    delete_on_termination = true
  }

  # El rol de deploy solo puede manejar instancias con este tag
  run_tags        = local.run_tags
  run_volume_tags = local.run_tags
  tags            = local.ami_tags
  snapshot_tags   = local.ami_tags
}

build {
  sources = ["source.amazon-ebs.magento"]

  provisioner "shell" {
    inline = ["mkdir -p /tmp/ami"]
  }

  provisioner "file" {
    source      = "${path.root}/../ami/"
    destination = "/tmp/ami"
  }

  provisioner "shell" {
    # Las variables se pasan con env (no sudo -E): funciona en 24.04 y en 26.04, que trae sudo-rs sin -E
    execute_command = "chmod +x {{ .Path }}; sudo env {{ .Vars }} bash '{{ .Path }}'"
    environment_vars = [
      "PHP_VERSION=${local.php}",
      "PHP_EXTENSIONS_JSON=${jsonencode(local.cfg.php.extensions)}",
      "PHP_INI_JSON=${jsonencode(local.cfg.php.ini)}",
      "NGINX_VERSION=${local.cfg.nginx.version}",
      "COMPOSER_MIN=${trimprefix(local.cfg.composer.version, "^")}",
    ]
    script = "${path.root}/../ami/install.sh"
  }

  post-processor "manifest" {
    output     = "${path.root}/manifest.json"
    strip_path = true
  }
}
