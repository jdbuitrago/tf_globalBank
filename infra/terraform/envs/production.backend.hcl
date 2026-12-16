bucket       = "tfstate-globalbank"   # bucket de estado (crear a mano, con versionado)
key          = "magento/production/terraform.tfstate"
region       = "us-east-1"
encrypt      = true
use_lockfile = true                         # bloqueo nativo en S3 (Terraform >= 1.10)
