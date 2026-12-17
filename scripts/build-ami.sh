#!/bin/bash
# Hornea la AMI base de Magento y la publica en /magento/<env>/ami_id.
# Si el ASG web ya existe, hace un instance refresh para que las instancias tomen la AMI nueva.
#
# Uso: scripts/build-ami.sh <staging|production>
# Requiere: packer >= 1.10, AWS CLI v2, session-manager-plugin, jq, terraform (con init hecho)
#           y credenciales AWS con permisos de EC2 (lanzar la instancia temporal y crear la AMI).
set -euo pipefail
ENV=${1:?uso: scripts/build-ami.sh <staging|production>}
ROOT=$(cd "$(dirname "$0")/.." && pwd)
TF="$ROOT/infra/terraform"

for bin in packer aws jq terraform session-manager-plugin; do
  command -v "$bin" >/dev/null || { echo "Falta $bin en el PATH"; exit 1; }
done

echo "==> Leyendo outputs de Terraform ($ENV)"
OUT=$(terraform -chdir="$TF" output -json)
REGION=$(jq -r '.aws_region.value' <<<"$OUT")
SUBNET=$(jq -r '.packer_subnet_id.value' <<<"$OUT")
SG=$(jq -r '.security_group_ids.value.packer' <<<"$OUT")
PROFILE=$(jq -r '.packer_instance_profile.value' <<<"$OUT")
ASG=$(jq -r '.web_asg_name.value // empty' <<<"$OUT")
[ "$SUBNET" != "null" ] || { echo "Sin outputs: corre primero terraform apply en $ENV"; exit 1; }

echo "==> Packer: AMI base en $REGION (subnet $SUBNET)"
cd "$ROOT/packer"
packer init .
packer build -color=false \
  -var "env=$ENV" -var "region=$REGION" -var "subnet_id=$SUBNET" \
  -var "security_group_id=$SG" -var "iam_instance_profile=$PROFILE" \
  ami.pkr.hcl

AMI=$(jq -r '.builds[-1].artifact_id' manifest.json | cut -d: -f2)
echo "==> AMI creada: $AMI"

aws ssm put-parameter --region "$REGION" --name "/magento/$ENV/ami_id" \
  --type String --data-type aws:ec2:image --value "$AMI" --overwrite >/dev/null
# Mismas etiquetas que promote-ami.sh: qué ambientes usan esta AMI
ENV_TAG="PromotedTo$(tr '[:lower:]' '[:upper:]' <<<"${ENV:0:1}")${ENV:1}"
aws ec2 create-tags --region "$REGION" --resources "$AMI" --tags "Key=$ENV_TAG,Value=$(date -u +%FT%TZ)"
echo "==> Publicada en /magento/$ENV/ami_id"

if [ -n "$ASG" ]; then
  echo "==> Instance refresh de $ASG"
  aws autoscaling start-instance-refresh --region "$REGION" --auto-scaling-group-name "$ASG" \
    --preferences '{"MinHealthyPercentage":100,"MaxHealthyPercentage":200,"InstanceWarmup":120}' >/dev/null
  # 100/200: lanza la instancia nueva y espera a que esté sana antes de terminar la vieja (sin caída
  # aunque el ASG tenga una sola instancia)
else
  echo "==> Siguiente paso: compute_enabled = true en envs/$ENV.tfvars y terraform apply"
fi
