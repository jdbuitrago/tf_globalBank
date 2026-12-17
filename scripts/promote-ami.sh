#!/bin/bash
# Promueve a producción la MISMA AMI que se probó en staging (no se vuelve a hornear).
# Copia /magento/staging/ami_id → /magento/production/ami_id y, si el ASG de producción existe,
# hace instance refresh.
#
# Uso: scripts/promote-ami.sh [ami-id]      (sin argumento: la AMI vigente de staging)
# Requisito: staging y producción en la MISMA cuenta y región. Las AMI cifradas con la llave administrada
# aws/ebs no se pueden compartir entre cuentas; si producción está en otra cuenta, hornea allí con build-ami.sh.
set -euo pipefail
REGION=${AWS_REGION:-us-east-1}
aws_() { aws --region "$REGION" "$@"; }

AMI=${1:-$(aws_ ssm get-parameter --name /magento/staging/ami_id --query Parameter.Value --output text)}
read -r STATE NAME <<<"$(aws_ ec2 describe-images --image-ids "$AMI" --query 'Images[0].[State,Name]' --output text)"
[ "$STATE" = "available" ] || { echo "La AMI $AMI no está disponible en esta cuenta/región ($STATE)"; exit 1; }

CURRENT=$(aws_ ssm get-parameter --name /magento/production/ami_id --query Parameter.Value --output text 2>/dev/null || echo ninguna)
echo "==> producción: $CURRENT → $AMI ($NAME)"
read -r -p "¿Promover? [s/N] " OK
[ "$OK" = "s" ] || { echo "Cancelado"; exit 1; }

aws_ ssm put-parameter --name /magento/production/ami_id --type String --data-type aws:ec2:image \
  --value "$AMI" --overwrite >/dev/null
aws_ ec2 create-tags --resources "$AMI" --tags "Key=PromotedToProduction,Value=$(date -u +%FT%TZ)"
# Etiqueta también los snapshots de la AMI (para saber que producción depende de ellos)
SNAPS=$(aws_ ec2 describe-images --image-ids "$AMI" --query 'Images[0].BlockDeviceMappings[].Ebs.SnapshotId' --output text)
# shellcheck disable=SC2086
[ -z "$SNAPS" ] || aws_ ec2 create-tags --resources $SNAPS --tags "Key=PromotedToProduction,Value=$(date -u +%FT%TZ)"
echo "==> Publicada en /magento/production/ami_id (rollback: scripts/promote-ami.sh $CURRENT)"

if aws_ autoscaling describe-auto-scaling-groups --auto-scaling-group-names magento-production-web \
  --query 'AutoScalingGroups[0].AutoScalingGroupName' --output text 2>/dev/null | grep magento-production-web >/dev/null; then
  aws_ autoscaling start-instance-refresh --auto-scaling-group-name magento-production-web \
    --preferences '{"MinHealthyPercentage":100,"MaxHealthyPercentage":200,"InstanceWarmup":120}' >/dev/null
  echo "==> Instance refresh de magento-production-web en curso"
fi
