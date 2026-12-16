#!/bin/bash
# Rollback instantáneo a una release ya construida: no recompila ni toca la base de datos; cambia la
# release activa en todas las instancias web (segundos; si la release sigue en disco, sin descargarla)
# y, si hace falta, el VCL de Varnish que le corresponde.
#
# Uso:  scripts/rollback.sh <staging|production>              lista las releases disponibles
#       scripts/rollback.sh <staging|production> <sha> [--yes] activa esa release
# Región: AWS_REGION (por defecto us-east-1). Requiere AWS CLI v2 y jq.
#
# Seguridad:
#   - No corre si hay un deploy en curso.
#   - Tras el cambio verifica la base con `setup:db:status`. Si la release es incompatible con la base
#     actual (el deploy posterior corrió setup:upgrade o cambió módulos), vuelve sola a la release anterior.
#     En ese caso el rollback se hace con git (revert + push).
#   - Recuerda: el siguiente push a la rama vuelve a desplegar lo que haya en git. Haz el revert en git
#     para que el código malo no regrese.
set -euo pipefail
ENV=${1:?uso: scripts/rollback.sh <staging|production> [sha] [--yes]}
TARGET=${2:-}
YES=0
[ "${3:-}" = "--yes" ] && YES=1
REGION=${AWS_REGION:-us-east-1}
P="/magento/$ENV"
ASG="magento-$ENV-web"
SWITCH_DOC="magento-$ENV-switch-release"
VARNISH_DOC="magento-$ENV-varnish-vcl"

for bin in aws jq; do command -v "$bin" >/dev/null || { echo "Falta $bin en el PATH"; exit 1; }; done
aws_() { aws --region "$REGION" "$@"; }
param() { aws_ ssm get-parameter --name "$P/$1" --query Parameter.Value --output text 2>/dev/null || true; }
put_param() { aws_ ssm put-parameter --name "$P/$1" --value "$2" --type String --overwrite >/dev/null; }

BUCKET=$(param artifact_bucket)
[ -n "$BUCKET" ] || { echo "No existe $P/artifact_bucket: ¿terraform apply hecho?"; exit 1; }
CURRENT=$(param current_release)

# ---------- Listado ----------
if [ -z "$TARGET" ]; then
  echo "Releases de $ENV (más reciente primero):"
  aws_ s3api list-objects-v2 --bucket "$BUCKET" --prefix releases/ \
    --query 'reverse(sort_by(Contents, &LastModified))[].[Key, LastModified]' --output text |
    while read -r key fecha; do
      [ "$key" != "None" ] || continue
      sha=${key#releases/release-}; sha=${sha%.tar.gz}
      estado=""
      [ "$sha" = "$CURRENT" ] && estado="  ← activa"
      if aws_ s3api get-object-tagging --bucket "$BUCKET" --key "$key" --query 'TagSet[?Key==`retention`].Value' \
        --output text 2>/dev/null | grep -qx expire; then estado="$estado  (retirada: se borra pronto)"; fi
      printf '  %-24s %s%s\n' "$sha" "$fecha" "$estado"
    done
  echo
  echo "Para activar una: scripts/rollback.sh $ENV <sha>"
  exit 0
fi

# ---------- Validaciones ----------
[[ "$TARGET" =~ ^[a-zA-Z0-9._-]+$ ]] || { echo "sha inválido: $TARGET"; exit 1; }
[ "$TARGET" != "$CURRENT" ] || { echo "$TARGET ya es la release activa"; exit 0; }
KEY="releases/release-$TARGET.tar.gz"
META=$(aws_ s3api head-object --bucket "$BUCKET" --key "$KEY" --output json 2>/dev/null) ||
  { echo "No existe s3://$BUCKET/$KEY (lista las disponibles con: scripts/rollback.sh $ENV)"; exit 1; }
TARGET_VCL=$(jq -r '.Metadata.vcl // empty' <<<"$META")
CURRENT_VCL=$(param current_vcl)

case "$(param last_deploy_status)" in
  running*) echo "Hay un deploy en curso ($(param last_deploy_status)): espera a que termine"; exit 1 ;;
esac

INSTANCES=$(aws_ autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$ASG" \
  --query "AutoScalingGroups[0].Instances[?LifecycleState=='InService'].InstanceId" --output text)
[ -n "$INSTANCES" ] && [ "$INSTANCES" != "None" ] || { echo "No hay instancias web en servicio en $ASG"; exit 1; }
FIRST=${INSTANCES%%[[:space:]]*}

echo "Ambiente:   $ENV"
echo "Activa:     $CURRENT"
echo "Rollback a: $TARGET  ($(jq -r .LastModified <<<"$META"))"
if [ -z "$TARGET_VCL" ]; then
  echo "VCL:        sin registro en esa release; Varnish sigue con el actual ($CURRENT_VCL)"
elif [ "$TARGET_VCL" != "$CURRENT_VCL" ]; then
  echo "VCL:        se cambia a $TARGET_VCL"
else
  echo "VCL:        sin cambios"
fi
echo "Instancias: $INSTANCES"
echo "La base de datos NO se revierte."
if [ "$YES" != "1" ]; then
  read -r -p "¿Continuar? (s/N) " r
  [[ "$r" =~ ^[sSyY]$ ]] || { echo "Cancelado"; exit 1; }
fi

# ---------- Ejecución ----------
# ssm_wait <command-id>: espera y devuelve 0 si terminó bien; si no, imprime la salida de cada instancia
ssm_wait() {
  local cmd=$1 st
  while true; do
    st=$(aws_ ssm list-commands --command-id "$cmd" --query 'Commands[0].Status' --output text)
    case "$st" in
      Success) return 0 ;;
      Pending | InProgress | Delayed) sleep 4 ;;
      *) aws_ ssm list-command-invocations --command-id "$cmd" --details \
           --query 'CommandInvocations[].{i:InstanceId,s:Status,o:CommandPlugins[0].Output}' --output text || true
         return 1 ;;
    esac
  done
}
switch_to() {
  local cmd
  # shellcheck disable=SC2086
  cmd=$(aws_ ssm send-command --document-name "$SWITCH_DOC" --parameters "sha=$1" --instance-ids $INSTANCES \
    --max-concurrency 50% --max-errors 0 --timeout-seconds 600 --comment "rollback a $1" \
    --query Command.CommandId --output text)
  ssm_wait "$cmd"
}
on_first() { # on_first <comando como www-data en la release activa>: imprime la salida; código del comando
  local cmd out st
  cmd=$(aws_ ssm send-command --document-name AWS-RunShellScript --instance-ids "$FIRST" \
    --parameters "commands=[\"cd /var/www/current && runuser -u www-data -- php bin/magento $1\"]" \
    --query Command.CommandId --output text)
  ssm_wait "$cmd" >/dev/null 2>&1 || true
  out=$(aws_ ssm get-command-invocation --command-id "$cmd" --instance-id "$FIRST" --output json)
  jq -r '.StandardOutputContent, .StandardErrorContent' <<<"$out" | sed '/^$/d'
  st=$(jq -r .Status <<<"$out")
  [ "$st" = "Success" ]
}

echo "==> Activando $TARGET en las instancias web"
switch_to "$TARGET" || { echo "Falló el cambio de release; se vuelve a $CURRENT"; switch_to "$CURRENT"; exit 1; }

echo "==> Verificando compatibilidad con la base (setup:db:status)"
if ! on_first "setup:db:status"; then
  echo "La release $TARGET no es compatible con la base actual: se vuelve a $CURRENT."
  echo "Para este caso, haz el rollback con git (revert + push)."
  switch_to "$CURRENT"
  exit 1
fi
put_param current_release "$TARGET"

if [ -n "$TARGET_VCL" ] && [ "$TARGET_VCL" != "$CURRENT_VCL" ]; then
  echo "==> VCL $TARGET_VCL en Varnish"
  cmd=$(aws_ ssm send-command --document-name "$VARNISH_DOC" --parameters "sha=$TARGET_VCL" \
    --targets "Key=tag:Role,Values=varnish" "Key=tag:Environment,Values=$ENV" \
    --max-errors 0 --query Command.CommandId --output text)
  if ssm_wait "$cmd"; then put_param current_vcl "$TARGET_VCL"; else echo "AVISO: no se pudo cargar el VCL $TARGET_VCL"; fi
fi

# La release activa nunca debe expirar en S3
aws_ s3api put-object-tagging --bucket "$BUCKET" --key "$KEY" --tagging 'TagSet=[]'

echo "==> Limpiando caché"
on_first "cache:flush" >/dev/null || echo "AVISO: no se pudo limpiar la caché (córrelo a mano)"

echo
echo "Rollback listo: $ENV corre $TARGET (antes $CURRENT)."
echo "Importante: revierte el cambio en git; el próximo push a la rama vuelve a desplegar lo que haya allí."
