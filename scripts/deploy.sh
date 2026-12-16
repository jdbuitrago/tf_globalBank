#!/bin/bash
# Lanza un deploy de Magento y espera el resultado. Lo usa GitHub Actions en el repositorio de Magento
# (copia en su scripts/deploy.sh); no depende de Terraform.
#
# Sube el código del commit (tarball de `git archive`) a s3://<artifacts>/source/<sha>.tar.gz y lanza la EC2
# temporal de deploy (launch template magento-<env>-deploy), que construye la release desde ahí, actualiza la
# base, cambia la release en todo el ASG y en Varnish, y se apaga sola.
#
# Uso:    deploy.sh <staging|production> <sha> --source <codigo.tar.gz> [--no-wait]
#         deploy.sh <staging|production> [--no-wait]   repite el último deploy (mismo código ya subido)
# Región: AWS_REGION (por defecto us-east-1)
# Permisos: política magento-<env>-deployer (Terraform la crea; ver deployer_role_names)
# Sale con código 0 si el deploy terminó bien, 1 si falló o se pasó del tiempo.
set -euo pipefail
ENV=${1:?uso: deploy.sh <staging|production> <sha> --source <codigo.tar.gz> [--no-wait]}
shift
REF=""
WAIT=1
SOURCE=""
while [ $# -gt 0 ]; do
  case "$1" in
    --no-wait) WAIT=0 ;;
    --source) SOURCE=${2:?--source necesita un archivo}; shift ;;
    *) REF=$1 ;;
  esac
  shift
done
REGION=${AWS_REGION:-us-east-1}
P="/magento/$ENV"
TIMEOUT_MIN=${DEPLOY_TIMEOUT_MIN:-60}

aws_() { aws --region "$REGION" "$@"; }

if [ -n "$REF" ] && [ -z "$SOURCE" ]; then
  echo "Con <sha> hace falta --source <codigo.tar.gz> (el deploy solo toma código subido a S3)"; exit 1
fi
if [ -n "$SOURCE" ]; then
  [ -f "$SOURCE" ] || { echo "No existe $SOURCE"; exit 1; }
  [[ "$REF" =~ ^[A-Za-z0-9._-]+$ ]] || { echo "Con --source, ref debe ser el SHA del commit"; exit 1; }
  BUCKET=$(aws_ ssm get-parameter --name "$P/artifact_bucket" --query Parameter.Value --output text)
  REF="s3://$BUCKET/source/$REF.tar.gz"
  echo "==> Subiendo código a $REF"
  aws_ s3 cp "$SOURCE" "$REF" --only-show-errors
  aws_ ssm put-parameter --name "$P/deploy_ref" --value "$REF" --type String --overwrite >/dev/null
fi
echo "==> $ENV ref: $(aws_ ssm get-parameter --name "$P/deploy_ref" --query Parameter.Value --output text)"

ID=$(aws_ ec2 run-instances --launch-template "LaunchTemplateName=magento-$ENV-deploy,Version=\$Latest" \
  --query 'Instances[0].InstanceId' --output text)
aws_ ssm put-parameter --name "$P/last_deploy_status" --value "running $ID" --type String --overwrite >/dev/null
echo "==> EC2 de deploy: $ID"
echo "    log: aws logs tail /magento-$ENV/deploy --region $REGION --follow --log-stream-name-prefix $ID"

[ "$WAIT" = "1" ] || exit 0

echo "==> Esperando a que termine (máx. ${TIMEOUT_MIN} min)"
for _ in $(seq 1 $((TIMEOUT_MIN * 2))); do
  STATE=$(aws_ ec2 describe-instances --instance-ids "$ID" \
    --query 'Reservations[0].Instances[0].State.Name' --output text 2>/dev/null || echo unknown)
  case "$STATE" in shutting-down | terminated | stopped) break ;; esac
  sleep 30
done

STATUS=$(aws_ ssm get-parameter --name "$P/last_deploy_status" --query Parameter.Value --output text)
echo "==> Resultado: $STATUS"
aws_ logs filter-log-events --log-group-name "/magento-$ENV/deploy" --log-stream-name-prefix "$ID" \
  --query 'events[-25:].message' --output text 2>/dev/null | tr '\t' '\n' || true
case "$STATUS" in
  ok*) exit 0 ;;
  *) echo "Deploy con error o sin terminar"; exit 1 ;;
esac
