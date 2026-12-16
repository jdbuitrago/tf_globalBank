#!/bin/bash
# Arma el primer commit del repositorio de código de Magento a partir de lo que hoy corre en el ambiente:
#   - composer.json y composer.lock de la release activa (s3://<artifacts>/releases/release-<current_release>.tar.gz)
#   - app/etc/config.php de EFS (módulos, scopes y temas reales del ambiente), leído por SSM de una instancia web
#   - config de Composer del ambiente (avisos de seguridad aceptados) mezclada en composer.json
#   - plantilla magento-repo-template/ (.gitignore, README, workflow de GitHub Actions) + scripts/deploy.sh
# Crea las ramas main y staging. No hace push: eso lo haces tú (el push a staging dispara el deploy).
#
# Uso:      scripts/init-magento-repo.sh <staging|production> <directorio-destino> [url-remoto]
# Requiere: AWS CLI v2, jq, git, terraform (init hecho) y credenciales AWS con lectura de S3/SSM y ssm:SendCommand.
set -euo pipefail
ENV=${1:?uso: scripts/init-magento-repo.sh <staging|production> <destino> [url-remoto]}
DEST=${2:?uso: scripts/init-magento-repo.sh <staging|production> <destino> [url-remoto]}
REMOTE=${3:-}
ROOT=$(cd "$(dirname "$0")/.." && pwd)
TF="$ROOT/infra/terraform"
TEMPLATE="$ROOT/magento-repo-template"

for bin in aws jq git terraform; do
  command -v "$bin" >/dev/null || { echo "Falta $bin en el PATH"; exit 1; }
done
if [ -e "$DEST" ] && [ -n "$(ls -A "$DEST" 2>/dev/null)" ]; then
  echo "$DEST ya existe y no está vacío: usa un directorio nuevo"; exit 1
fi

echo "==> Leyendo outputs de Terraform ($ENV)"
OUT=$(terraform -chdir="$TF" output -json)
REGION=$(jq -r '.aws_region.value' <<<"$OUT")
BUCKET=$(jq -r '.artifact_bucket.value' <<<"$OUT")
ASG=$(jq -r '.web_asg_name.value // empty' <<<"$OUT")
COMPOSER_CONFIG=$(jq -r '.composer_config.value // "{}"' <<<"$OUT")
[ -n "$ASG" ] || { echo "Sin ASG web en los outputs: ¿compute_enabled = true y apply hecho?"; exit 1; }
aws_() { aws --region "$REGION" "$@"; }

REL=$(aws_ ssm get-parameter --name "/magento/$ENV/current_release" --query Parameter.Value --output text)
echo "==> Release activa: $REL"

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

echo "==> composer.json y composer.lock de la release"
aws_ s3 cp "s3://$BUCKET/releases/release-$REL.tar.gz" "$WORK/release.tar.gz" --only-show-errors
tar -xzf "$WORK/release.tar.gz" -C "$WORK" ./composer.json ./composer.lock

echo "==> app/etc/config.php de EFS (por SSM)"
IID=$(aws_ autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$ASG" \
  --query 'AutoScalingGroups[0].Instances[?LifecycleState==`InService`].InstanceId | [0]' --output text)
[ -n "$IID" ] && [ "$IID" != "None" ] || { echo "No hay instancias web InService en $ASG"; exit 1; }
CMD=$(aws_ ssm send-command --instance-ids "$IID" --document-name AWS-RunShellScript \
  --comment "init-magento-repo: leer config.php" \
  --parameters 'commands=["gzip -9c /mnt/efs/shared/app/etc/config.php | base64 -w0"]' \
  --query Command.CommandId --output text)
for _ in $(seq 1 30); do
  STATUS=$(aws_ ssm get-command-invocation --command-id "$CMD" --instance-id "$IID" \
    --query Status --output text 2>/dev/null || echo Pending)
  case "$STATUS" in Success | Failed | Cancelled | TimedOut) break ;; esac
  sleep 2
done
[ "$STATUS" = "Success" ] || { echo "Falló la lectura de config.php en $IID ($STATUS)"; exit 1; }
aws_ ssm get-command-invocation --command-id "$CMD" --instance-id "$IID" \
  --query StandardOutputContent --output text | base64 -d | gunzip >"$WORK/config.php"
grep -q "'modules'" "$WORK/config.php" || { echo "config.php leído no tiene sección modules"; exit 1; }

echo "==> Armando $DEST"
mkdir -p "$DEST"
cp -R "$TEMPLATE/." "$DEST/"
install -d "$DEST/app/etc" "$DEST/scripts"
cp "$WORK/config.php" "$DEST/app/etc/config.php"
cp "$WORK/composer.lock" "$DEST/composer.lock"
cp "$ROOT/scripts/deploy.sh" "$DEST/scripts/deploy.sh"
chmod +x "$DEST/scripts/deploy.sh"
# config del ambiente (avisos aceptados) dentro de composer.json; no altera el content-hash del lock
jq --indent 4 --argjson cc "$COMPOSER_CONFIG" '.config = ((.config // {}) * ($cc.config // {}))' \
  "$WORK/composer.json" >"$DEST/composer.json"
# content-hash del lock al día con composer.json (lo exige el control `composer validate` del CI). Mismo
# algoritmo que `composer update --lock`, sin cambiar paquetes ni necesitar credenciales de repo.magento.com.
COMPOSER_PHAR=$(command -v composer 2>/dev/null || true)
if [ -n "$COMPOSER_PHAR" ] && command -v php >/dev/null; then
  COMPOSER_PHAR=$(php -r 'echo realpath($argv[1]);' "$COMPOSER_PHAR")
  HASH=$(cd "$DEST" && php -r 'require "phar://" . $argv[1] . "/vendor/autoload.php";
    echo Composer\Package\Locker::getContentHash(file_get_contents("composer.json"));' "$COMPOSER_PHAR")
  OLD=$(jq -r '."content-hash"' "$DEST/composer.lock")
  if [ "$HASH" != "$OLD" ]; then
    sed -i.bak "s/\"content-hash\": \"$OLD\"/\"content-hash\": \"$HASH\"/" "$DEST/composer.lock"
    rm -f "$DEST/composer.lock.bak"
    echo "    composer.lock: content-hash actualizado"
  fi
else
  echo "AVISO: sin php/composer locales; si el CI marca el lock desactualizado, corre 'composer update --lock'"
fi

cd "$DEST"
git init -q -b main
git add -A
if git ls-files | grep -E '(^|/)(auth\.json|env\.php)$' >/dev/null; then
  echo "auth.json o env.php quedaron en el índice: revisa .gitignore"; exit 1
fi
git commit -q -m "Magento $(jq -r '.require["magento/product-community-edition"] // .version // ""' composer.json) desde la release $REL de $ENV"
git branch staging
[ -z "$REMOTE" ] || git remote add origin "$REMOTE"

echo
echo "==> Listo: $DEST (ramas main y staging)"
git ls-files | sed 's/^/    /'
echo
echo "Siguiente:"
echo "  cd $DEST"
echo "  git push -u origin main       # no despliega"
echo "  git push -u origin staging    # dispara el deploy de staging en GitHub Actions"
