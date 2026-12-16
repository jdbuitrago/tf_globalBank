#!/bin/bash
# Abre una shell en una instancia web de Magento como www-data (SSM Session Manager, sin SSH).
#
# Uso: scripts/session.sh <staging|production> [instance-id]
# Requiere: AWS CLI v2, session-manager-plugin y la política magento-<env>-operator.
set -euo pipefail
ENV=${1:?uso: scripts/session.sh <staging|production> [instance-id]}
ID=${2:-}
REGION=${AWS_REGION:-us-east-1}

if [ -z "$ID" ]; then
  ID=$(aws autoscaling describe-auto-scaling-groups --region "$REGION" --auto-scaling-group-names "magento-$ENV-web" \
    --query "AutoScalingGroups[0].Instances[?LifecycleState=='InService'].InstanceId | [0]" --output text)
fi
[ -n "$ID" ] && [ "$ID" != "None" ] || { echo "No hay instancias web en servicio"; exit 1; }

exec aws ssm start-session --region "$REGION" --target "$ID" --document-name "magento-$ENV-session"
