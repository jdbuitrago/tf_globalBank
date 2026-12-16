aws_region  = "us-east-1" # ajustar
environment = "production"

# Recursos existentes
vpc_id                = "vpc-xxxxxxxx"
private_subnet_ids    = ["subnet-aaaaaaaa", "subnet-bbbbbbbb"] # una por zona
alb_arn               = "arn:aws:elasticloadbalancing:us-east-1:111111111111:loadbalancer/app/mi-alb/xxxxxxxx"
alb_security_group_id = "sg-xxxxxxxx"

# ALB interno existente (backend de Varnish → ASG web)
internal_alb_arn               = "arn:aws:elasticloadbalancing:us-east-1:111111111111:loadbalancer/app/mi-alb-interno/zzzzzzzz"
internal_alb_listener_port     = 443
internal_alb_security_group_id = "sg-yyyyyyyy"

# Primer apply: false. Después de scripts/build-ami.sh: true.
compute_enabled = false

alarm_email = "ops@tudominio.com"

web_instance_type        = "m8g.xlarge" # 4 vCPU / 16 GiB (antes c7g.xlarge, 8 GiB)
web_min_size             = 2
web_max_size             = 6
varnish_instance_type    = "r8g.large" # 2 vCPU / 16 GiB (antes m6g.large, 8 GiB)
varnish_cache_size       = "13G"
db_instance_class        = "db.r7g.large"
db_instance_count        = 2 # escritora + lectora en otra zona (failover)
db_backup_retention_days = 14
opensearch_instance_type = "r7g.large.search"
opensearch_volume_size   = 50
cache_node_type          = "cache.r7g.large"
session_node_type        = "cache.r7g.large"

# ---------- Magento ----------
base_url        = "https://CAMBIAR.midominio.com/"
admin_frontname = "CAMBIAR_panel"
admin_email     = "CAMBIAR@midominio.com"
magento_locales = "es_CO en_US"
code_repo_url   = "" # repo del CÓDIGO de Magento (aparte de este): https://github.com/<org>/<repo>.git ; vacío = Magento limpio del YAML
code_repo_ref   = "main"
# Credenciales: NO van aquí. Antes del apply:
#   export TF_VAR_composer_public_key=...  TF_VAR_composer_private_key=...
#   export TF_VAR_git_token=...            (si hay repositorio privado)
#   export TF_VAR_magento_crypt_key=...    (llave del 2.4.3 si se importa su base)
# Roles IAM existentes que pueden lanzar deploys (CI del repo de Magento) y entrar por SSM como www-data
deployer_role_names = []
operator_role_names = []
