# ---------- General ----------
variable "aws_region" {
  type = string
}

variable "environment" {
  description = "staging o production"
  type        = string
  validation {
    condition     = contains(["staging", "production"], var.environment)
    error_message = "environment debe ser staging o production."
  }
}

variable "tags" {
  type    = map(string)
  default = {}
}

# ---------- Recursos existentes (se reutilizan) ----------
variable "vpc_id" {
  type = string
  validation {
    condition     = can(regex("^vpc-[0-9a-f]{8,17}$", var.vpc_id))
    error_message = "vpc_id debe ser un ID real de VPC (vpc- y 8 o 17 caracteres hexadecimales)."
  }
}

variable "private_subnet_ids" {
  description = "Subnets privadas, al menos 2 en zonas distintas. La primera define la zona cuando single_az = true."
  type        = list(string)
  validation {
    condition     = length(var.private_subnet_ids) >= 2
    error_message = "Se necesitan al menos 2 subnets privadas."
  }
  validation {
    condition     = alltrue([for s in var.private_subnet_ids : can(regex("^subnet-[0-9a-f]{8,17}$", s))])
    error_message = "Cada subnet debe ser un ID real (subnet- y 8 o 17 caracteres hexadecimales)."
  }
}

variable "single_az" {
  description = "true = todo corre en la zona de la primera subnet (staging). La segunda subnet solo se usa porque RDS y ElastiCache exigen subnet groups con 2 zonas. EFS pasa a One Zone."
  type        = bool
  default     = false
}

variable "alb_arn" {
  description = "ARN del ALB público existente (el que tiene los listeners 80/443 y envía a Varnish). Solo se lee."
  type        = string
  validation {
    condition     = can(regex("^arn:aws:elasticloadbalancing:[a-z0-9-]+:[0-9]{12}:loadbalancer/app/[^/]+/[0-9a-f]+$", var.alb_arn))
    error_message = "alb_arn debe ser el ARN real de un ALB (…:loadbalancer/app/<nombre>/<id hexadecimal>), no de un listener ni de un target group."
  }
}

variable "alb_security_group_id" {
  description = "Security group del ALB público existente. Solo se referencia, no se modifica."
  type        = string
  validation {
    condition     = can(regex("^sg-[0-9a-f]{8,17}$", var.alb_security_group_id))
    error_message = "alb_security_group_id debe ser un ID real de security group (sg- y 8 o 17 caracteres hexadecimales)."
  }
}

variable "internal_alb_arn" {
  description = "ARN del ALB interno existente (backend de Varnish, envía al ASG web). Solo se lee."
  type        = string
  validation {
    condition     = can(regex("^arn:aws:elasticloadbalancing:[a-z0-9-]+:[0-9]{12}:loadbalancer/app/[^/]+/[0-9a-f]+$", var.internal_alb_arn))
    error_message = "internal_alb_arn debe ser el ARN real de un ALB (…:loadbalancer/app/<nombre>/<id hexadecimal>)."
  }
}

variable "internal_alb_listener_port" {
  description = "Puerto del listener HTTPS del ALB interno al que llama Varnish (vía HAProxy)."
  type        = number
  default     = 443
  validation {
    condition     = var.internal_alb_listener_port >= 1 && var.internal_alb_listener_port <= 65535
    error_message = "internal_alb_listener_port debe ser un puerto válido."
  }
}

variable "internal_alb_security_group_id" {
  description = "Security group del ALB interno existente. Solo se referencia, no se modifica."
  type        = string
  validation {
    condition     = can(regex("^sg-[0-9a-f]{8,17}$", var.internal_alb_security_group_id))
    error_message = "internal_alb_security_group_id debe ser un ID real de security group (sg- y 8 o 17 caracteres hexadecimales)."
  }
}

# ---------- Interruptores ----------
variable "compute_enabled" {
  description = "false en el primer apply. true cuando scripts/build-ami.sh haya publicado la AMI en /magento/<env>/ami_id."
  type        = bool
  default     = false
}

variable "create_vpc_endpoints" {
  description = "Crea el endpoint gateway de S3 (gratis). Ponlo en false si la VPC ya lo tiene."
  type        = bool
  default     = true
}

variable "create_interface_endpoints" {
  description = "Crea endpoints de interfaz (SSM, Secrets Manager, CloudWatch): ~USD 7/mes cada uno por zona. false = ese tráfico sale por el NAT existente."
  type        = bool
  default     = true
}
variable "efs_backup_enabled" {
  description = "Backups automáticos de EFS con AWS Backup."
  type        = bool
  default     = true
}

variable "create_opensearch_service_linked_role" {
  description = "Rol de servicio AWSServiceRoleForAmazonOpenSearchService (uno por cuenta, lo necesita OpenSearch en VPC). true en el primer ambiente que se despliega en la cuenta; false en los demás de la misma cuenta."
  type        = bool
  default     = false
}

variable "alarm_email" {
  description = "Correo para las alarmas. Vacío = sin suscripción."
  type        = string
  default     = ""
}

# ---------- Tamaños ----------
variable "web_instance_type" {
  description = "Magento web: Graviton4 de propósito general (cómputo + memoria). m8g.xlarge = 4 vCPU / 16 GiB."
  type        = string
  default     = "m8g.xlarge"
}

variable "web_min_size" {
  type    = number
  default = 2
}

variable "web_max_size" {
  type    = number
  default = 6
}

variable "web_detailed_monitoring" {
  description = "Métricas EC2 cada 1 minuto (de pago). false = cada 5 minutos (gratis)."
  type        = bool
  default     = true
}

variable "web_cpu_target" {
  type    = number
  default = 60
}

variable "deploy_instance_type" {
  description = "EC2 temporal de deploy (compila): Graviton4 optimizada en cómputo. Solo corre durante el deploy."
  type        = string
  default     = "c8g.2xlarge"
}

variable "varnish_instance_type" {
  description = "Varnish: Graviton4 optimizada en memoria (la caché vive en RAM). r8g.large = 2 vCPU / 16 GiB."
  type        = string
  default     = "r8g.large"
}

variable "varnish_count" {
  description = "EC2 de Varnish: 2 = una por zona (alta disponibilidad), 1 = una sola (staging)."
  type        = number
  default     = 2
  validation {
    condition     = contains([1, 2], var.varnish_count)
    error_message = "varnish_count debe ser 1 o 2."
  }
}

variable "varnish_ami_id" {
  description = "AMI para las instancias de Varnish (por ejemplo Ubuntu 24.04 ARM). Vacío = la última Ubuntu 24.04 oficial."
  type        = string
  default     = ""
}

variable "varnish_package_repo" {
  description = "Repositorio de packagecloud de Varnish. Verifica el vigente para la versión que pide Magento 2.4.9."
  type        = string
  default     = "varnish80"
}

variable "varnish_cache_size" {
  description = "Memoria para la caché de Varnish. Deja ~1.5 GiB libres para el SO, HAProxy y el overhead de Varnish (r8g.large: 16 GiB → 13G; r8g.medium: 8 GiB → 6G)."
  type        = string
  default     = "13G"
}

variable "db_instance_class" {
  type    = string
  default = "db.r7g.large"
}

variable "db_instance_count" {
  description = "Instancias del cluster Aurora: 1 = solo escritora; 2 o más = escritora + lectoras con failover automático."
  type        = number
  default     = 2
  validation {
    condition     = var.db_instance_count >= 1 && var.db_instance_count <= 15
    error_message = "db_instance_count debe estar entre 1 y 15."
  }
}

variable "db_backup_retention_days" {
  type    = number
  default = 14
}

variable "opensearch_instance_type" {
  type    = string
  default = "r7g.large.search"
}

variable "opensearch_instance_count" {
  description = "Nodos de OpenSearch: 2 = dos zonas, 1 = un nodo (staging)."
  type        = number
  default     = 2
  validation {
    condition     = contains([1, 2], var.opensearch_instance_count)
    error_message = "opensearch_instance_count debe ser 1 o 2."
  }
}

variable "opensearch_volume_size" {
  type    = number
  default = 50
}

variable "cache_node_type" {
  type    = string
  default = "cache.r7g.large"
}

variable "valkey_num_nodes" {
  description = "Nodos por cluster de Valkey (caché y sesiones): 2 = primario + réplica con failover, 1 = sin réplica (staging)."
  type        = number
  default     = 2
  validation {
    condition     = contains([1, 2], var.valkey_num_nodes)
    error_message = "valkey_num_nodes debe ser 1 o 2."
  }
}

variable "session_node_type" {
  type    = string
  default = "cache.r7g.large"
}

variable "mq_instance_type" {
  type    = string
  default = "mq.m5.large"
}

variable "log_retention_days" {
  type    = number
  default = 30
}

variable "root_device_name" {
  description = "Disco raíz de la AMI base: /dev/sda1 en Ubuntu, /dev/xvda en Amazon Linux 2023."
  type        = string
  default     = "/dev/sda1"
}

# Validaciones entre variables
check "albs_distintos" {
  assert {
    condition     = var.alb_arn != var.internal_alb_arn
    error_message = "alb_arn e internal_alb_arn apuntan al mismo ALB."
  }
}

check "misma_region_y_cuenta" {
  assert {
    condition = (
      split(":", var.alb_arn)[3] == var.aws_region &&
      split(":", var.internal_alb_arn)[3] == var.aws_region &&
      split(":", var.alb_arn)[4] == split(":", var.internal_alb_arn)[4]
    )
    error_message = "Los dos ALB deben estar en aws_region y en la misma cuenta."
  }
}

# ---------- Magento: sitio, código y credenciales ----------
variable "base_url" {
  description = "URL pública del sitio (https://.../). Queda fijada en env.php."
  type        = string
  validation {
    condition     = can(regex("^https://[a-z0-9.-]+\\.[a-z]{2,}/?$", var.base_url))
    error_message = "base_url debe ser una URL https real, por ejemplo https://stg.midominio.com/."
  }
}

variable "admin_frontname" {
  description = "Ruta del admin (no usar admin)."
  type        = string
  validation {
    condition     = can(regex("^[a-zA-Z0-9_]{6,}$", var.admin_frontname)) && lower(var.admin_frontname) != "admin"
    error_message = "admin_frontname: mínimo 6 caracteres alfanuméricos y distinto de admin."
  }
}

variable "admin_email" {
  description = "Correo del usuario admin inicial (solo si se instala desde cero)."
  type        = string
}

variable "magento_locales" {
  description = "Idiomas para el static content (separados por espacio)."
  type        = string
  default     = "es_CO en_US"
}

variable "install_language" {
  description = "Solo instalación desde cero."
  type        = string
  default     = "en_US"
}

variable "install_currency" {
  description = "Solo instalación desde cero."
  type        = string
  default     = "USD"
}

variable "install_timezone" {
  description = "Solo instalación desde cero."
  type        = string
  default     = "UTC"
}

variable "code_repo_url" {
  description = "Repositorio git del código de Magento (repo aparte de esta infraestructura), https. Vacío = composer create-project de Magento (magento.infra.yaml)."
  type        = string
  default     = ""
}

variable "code_repo_ref" {
  description = "Rama, tag o commit por defecto para el deploy (scripts/deploy.sh puede indicar otro)."
  type        = string
  default     = "main"
}

# Credenciales: se pasan como variables de entorno (TF_VAR_...), nunca en los tfvars.
variable "composer_public_key" {
  description = "Public key de repo.magento.com (commercemarketplace.adobe.com → Access Keys). TF_VAR_composer_public_key."
  type        = string
  sensitive   = true
  default     = ""
}

variable "composer_private_key" {
  description = "Private key de repo.magento.com. TF_VAR_composer_private_key."
  type        = string
  sensitive   = true
  default     = ""
}

variable "composer_auth_extra_json" {
  description = "auth.json adicional para repositorios Composer de terceros (Amasty, Mageplaza...), en JSON. Se combina con repo.magento.com. TF_VAR_composer_auth_extra_json."
  type        = string
  sensitive   = true
  default     = "{}"
  validation {
    condition     = can(jsondecode(var.composer_auth_extra_json))
    error_message = "composer_auth_extra_json debe ser JSON válido, por ejemplo {\"http-basic\": {\"composer.amasty.com\": {\"username\": \"...\", \"password\": \"...\"}}}."
  }
}

variable "git_username" {
  description = "Usuario para el token de git (GitHub: x-access-token; GitLab: oauth2; Bitbucket: tu usuario)."
  type        = string
  default     = "x-access-token"
}

variable "git_token" {
  description = "Token de solo lectura del repositorio. TF_VAR_git_token."
  type        = string
  sensitive   = true
  default     = ""
}

variable "magento_crypt_key" {
  description = "Llave de cifrado del ambiente anterior (app/etc/env.php) para leer la base importada; el deploy la rota después. Vacío = llave nueva. TF_VAR_magento_crypt_key."
  type        = string
  sensitive   = true
  default     = ""
}

variable "github_repository" {
  description = "Repositorio del código de Magento en GitHub (org/repo). Vacío = sin rol para GitHub Actions."
  type        = string
  default     = ""
  validation {
    condition     = var.github_repository == "" || can(regex("^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$", var.github_repository))
    error_message = "github_repository debe tener el formato org/repo."
  }
}

variable "github_deploy_branch" {
  description = "Rama del repositorio de Magento que despliega en este ambiente (solo ella puede asumir el rol)."
  type        = string
  default     = "main"
}

variable "create_github_oidc_provider" {
  description = "Crea el proveedor OIDC de GitHub (uno por cuenta). false si la cuenta ya lo tiene."
  type        = bool
  default     = false
}

variable "github_enterprise_slug" {
  description = "Slug de la empresa si GitHub Enterprise usa issuer OIDC propio (iss = https://token.actions.githubusercontent.com/<slug>). Vacío = issuer estándar."
  type        = string
  default     = ""
}

variable "github_owner_id" {
  description = "ID numérico de la organización, si el claim sub del token incluye IDs (repo:<org>@<id>/<repo>@<id>:...). Vacío = sub estándar."
  type        = string
  default     = ""
}

variable "github_repository_id" {
  description = "ID numérico del repositorio, si el claim sub del token incluye IDs. Vacío = sub estándar."
  type        = string
  default     = ""
}

variable "deployer_role_names" {
  description = "Roles IAM existentes (por ejemplo el del CI del repositorio de Magento) que pueden lanzar deploys."
  type        = list(string)
  default     = []
}

variable "operator_role_names" {
  description = "Roles IAM existentes (por ejemplo de SSO) a los que se les adjunta la política para entrar por SSM como www-data."
  type        = list(string)
  default     = []
}
