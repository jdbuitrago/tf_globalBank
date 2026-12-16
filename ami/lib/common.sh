# Funciones compartidas por los scripts de Magento. Se carga con: . /usr/local/lib/magento/common.sh
# Requiere /etc/magento-ami.env (lo escribe la AMI) y /etc/magento.env (lo escribe el user-data de Terraform).

# shellcheck disable=SC1091
. /etc/magento-ami.env
# shellcheck disable=SC1091
. /etc/magento.env
export AWS_REGION AWS_DEFAULT_REGION="$AWS_REGION"

EFS_ROOT=/mnt/efs
EFS_MEDIA="$EFS_ROOT/media"
EFS_ETC="$EFS_ROOT/shared/app/etc"
SHARED_LOCAL=/var/www/shared
FPM_SERVICE="php${PHP_VERSION}-fpm"

log() { echo "[$(date -u +%H:%M:%S)] $*"; }

imds() {
  local token
  token=$(curl -fsS -X PUT http://169.254.169.254/latest/api/token -H "X-aws-ec2-metadata-token-ttl-seconds: 300")
  curl -fsS -H "X-aws-ec2-metadata-token: $token" "http://169.254.169.254/latest/$1"
}

# Lee un parámetro de /magento/<env>/<nombre>; vacío si no existe
param() {
  aws ssm get-parameter --name "$SSM_PREFIX/$1" --query Parameter.Value --output text 2>/dev/null || true
}

put_param() {
  aws ssm put-parameter --name "$SSM_PREFIX/$1" --value "$2" --type String --overwrite >/dev/null
}

as_www() {
  runuser -u www-data -- env HOME=/var/www COMPOSER_HOME=/var/www/.composer "$@"
}

vpc_cidr() {
  local mac
  mac=$(imds meta-data/mac)
  imds "meta-data/network/interfaces/macs/$mac/vpc-ipv4-cidr-blocks" | awk 'NR==1'
}

# EFS con TLS, montado en /mnt/efs (persistente en fstab)
mount_efs() {
  install -d "$EFS_ROOT"
  if ! grep -q " $EFS_ROOT " /etc/fstab; then
    echo "$EFS_ID:/ $EFS_ROOT efs _netdev,noresvport,tls 0 0" >>/etc/fstab
  fi
  local i
  for i in $(seq 1 30); do
    mountpoint -q "$EFS_ROOT" && break
    mount "$EFS_ROOT" && break
    log "EFS no disponible todavía (intento $i)"; sleep 10
  done
  mountpoint -q "$EFS_ROOT" || { log "ERROR: no se pudo montar EFS"; return 1; }
  install -d -o www-data -g www-data -m 2775 "$EFS_MEDIA" "$EFS_ROOT/shared" "$EFS_ROOT/shared/app" "$EFS_ETC"
}

# Enlaza en una release lo compartido: media y app/etc en EFS; var/log y var/report en disco local
link_shared() {
  local rel=$1
  as_www mkdir -p "$rel/pub" "$rel/app/etc" "$rel/var"
  rm -rf "$rel/pub/media" "$rel/app/etc/env.php" "$rel/app/etc/config.php" "$rel/var/log" "$rel/var/report"
  as_www ln -sfn "$EFS_MEDIA" "$rel/pub/media"
  as_www ln -sfn "$EFS_ETC/env.php" "$rel/app/etc/env.php"
  as_www ln -sfn "$EFS_ETC/config.php" "$rel/app/etc/config.php"
  as_www ln -sfn "$SHARED_LOCAL/var/log" "$rel/var/log"
  as_www ln -sfn "$SHARED_LOCAL/var/report" "$rel/var/report"
}

# CloudWatch Agent: logs al grupo /magento-<env>/<tipo>; métricas de memoria y disco solo por ASG (barato)
configure_cloudwatch() {
  local metrics=""
  if [ "$MAGENTO_ROLE" = "web" ]; then
    metrics=$(cat <<'JSON'
,"metrics": {
  "namespace": "Magento",
  "append_dimensions": { "AutoScalingGroupName": "${aws:AutoScalingGroupName}" },
  "aggregation_dimensions": [["AutoScalingGroupName"]],
  "metrics_collected": {
    "mem":  { "measurement": ["mem_used_percent"] },
    "disk": { "measurement": ["used_percent"], "resources": ["/"] }
  }
}
JSON
)
  fi
  cat >/opt/aws/amazon-cloudwatch-agent/etc/amazon-cloudwatch-agent.json <<JSON
{
  "agent": { "omit_hostname": true, "run_as_user": "root" },
  "logs": { "logs_collected": { "files": { "collect_list": [
    { "file_path": "/var/log/nginx/error.log",            "log_group_name": "$LOG_PREFIX/nginx",     "log_stream_name": "{instance_id}-error" },
    { "file_path": "/var/log/nginx/access.log",           "log_group_name": "$LOG_PREFIX/nginx",     "log_stream_name": "{instance_id}-access" },
    { "file_path": "/var/log/php-fpm/*.log",              "log_group_name": "$LOG_PREFIX/php-fpm",   "log_stream_name": "{instance_id}" },
    { "file_path": "/var/www/shared/var/log/*.log",       "log_group_name": "$LOG_PREFIX/magento",   "log_stream_name": "{instance_id}" },
    { "file_path": "/var/log/magento-bootstrap.log",      "log_group_name": "$LOG_PREFIX/bootstrap", "log_stream_name": "{instance_id}" },
    { "file_path": "/var/log/magento-deploy.log",         "log_group_name": "$LOG_PREFIX/deploy",    "log_stream_name": "{instance_id}" }
  ] } } }$metrics
}
JSON
  /opt/aws/amazon-cloudwatch-agent/bin/amazon-cloudwatch-agent-ctl -a fetch-config -m ec2 -s \
    -c file:/opt/aws/amazon-cloudwatch-agent/etc/amazon-cloudwatch-agent.json
}
