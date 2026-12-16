aws_region  = "us-east-1"
environment = "staging"

# Recursos existentes
vpc_id                = "vpc-0449d5c55b3802a7a"
private_subnet_ids    = ["subnet-0cfd2121d7484b0b0", "subnet-0561318a1c7074a0e"] # la 1.ª define la zona; la 2.ª en otra zona (solo para subnet groups)
alb_arn               = "arn:aws:elasticloadbalancing:us-east-1:397983432148:loadbalancer/app/gb-stg-public/6fdabd5c1ff531d2"
alb_security_group_id = "sg-04637bbcfa232352b"

# ALB interno existente (backend de Varnish → ASG web)
internal_alb_arn               = "arn:aws:elasticloadbalancing:us-east-1:397983432148:loadbalancer/app/gb-stg-app/a57fca12f81e42ad"
internal_alb_listener_port     = 443
internal_alb_security_group_id = "sg-07199e73cfa0724ed"

# El rol de servicio de OpenSearch ya existe en la cuenta (397983432148): no se crea
create_opensearch_service_linked_role = false

# Primer apply: false. Después de scripts/build-ami.sh: true.
compute_enabled = true

alarm_email = ""

# ---------- Staging: costo mínimo (prod usa los valores por defecto) ----------
# Todo en la zona de la primera subnet; la segunda solo completa los subnet groups de RDS y ElastiCache.
single_az = true

# Web: Graviton4 de propósito general, bajo demanda
web_instance_type       = "m8g.large" # 2 vCPU / 8 GiB
web_min_size            = 1
web_max_size            = 2
web_detailed_monitoring = false

# Varnish: una sola instancia
varnish_count         = 1
varnish_instance_type = "r8g.medium" # Graviton4 optimizada en memoria: 1 vCPU / 8 GiB
varnish_cache_size    = "6G"

# Aurora MySQL: cluster con una sola instancia (escritora) burstable; el almacenamiento crece solo
db_instance_class        = "db.t4g.medium"
db_instance_count        = 1
db_backup_retention_days = 1

# OpenSearch: un nodo
opensearch_instance_type  = "t3.medium.search"
opensearch_instance_count = 1
opensearch_volume_size    = 10

# Valkey: un nodo por cluster, sin réplica
valkey_num_nodes  = 1
cache_node_type   = "cache.t4g.small"
session_node_type = "cache.t4g.micro"

# Extras de pago que staging no necesita
create_interface_endpoints = false # requiere NAT en la VPC (el S3 gateway sí se crea: es gratis)
efs_backup_enabled         = false
log_retention_days         = 7

# EC2 temporal de deploy (solo corre durante el deploy)
deploy_instance_type = "c8g.xlarge"

# ---------- Magento ----------
base_url        = "https://link.gbstagepanama.com/"
admin_frontname = "admin_bgvni3"
admin_email     = "linkpromo@globalbank.com.pa"
magento_locales = "es_PA en_US"
# Sin code_repo_url: GitHub Actions sube el código del commit a S3 (deploy.sh --source) y la EC2 de deploy
# lo toma de ahí. No hay token de git ni dependencia de un usuario de GitHub.
code_repo_url = ""

# CI/CD: GitHub Actions despliega staging al hacer push a la rama staging (OIDC, sin llaves)
github_repository           = "A7-OMN986-K3/Martech-Magento-GlobalBank"
github_deploy_branch        = "staging"
create_github_oidc_provider = true # false si la cuenta ya tiene el proveedor de ese issuer
# Valores del token real (iss/sub) de GitHub Enterprise Globant EMU:
#   iss = https://token.actions.githubusercontent.com/globant-emu
#   sub = repo:A7-OMN986-K3@281618070/Martech-Magento-GlobalBank@1491466122:ref:refs/heads/staging
github_enterprise_slug = "globant-emu"
github_owner_id        = "281618070"
github_repository_id   = "1491466122"
# Credenciales: NO van aquí. Antes del apply:
#   export TF_VAR_composer_public_key=...  TF_VAR_composer_private_key=...
#   export TF_VAR_magento_crypt_key=...    (llave del 2.4.3 si se importa su base)
# Roles IAM existentes que pueden lanzar deploys (CI del repo de Magento) y entrar por SSM como www-data
deployer_role_names = []
operator_role_names = []
