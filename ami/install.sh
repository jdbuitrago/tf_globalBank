#!/bin/bash
# Instalación completa de la AMI base de Magento (la corre Packer, una vez por AMI).
# Deja todo instalado y configurado; lo que depende del ambiente (EFS, release, env.php)
# lo hace /usr/local/bin/magento-bootstrap al arrancar cada instancia.
#
# Variables (Packer las toma de magento.infra.yaml):
#   PHP_VERSION, PHP_EXTENSIONS_JSON, PHP_INI_JSON, NGINX_VERSION, COMPOSER_MIN
set -euxo pipefail
export DEBIAN_FRONTEND=noninteractive
: "${PHP_VERSION:?}" "${PHP_EXTENSIONS_JSON:?}" "${PHP_INI_JSON:?}" "${NGINX_VERSION:?}" "${COMPOSER_MIN:?}"

SRC=/tmp/ami
ARCH=$(dpkg --print-architecture)          # arm64
CODENAME=$(. /etc/os-release && echo "$VERSION_CODENAME")

cloud-init status --wait || true

# ---------- 1. Sistema base y parches ----------
# Los mirrors de Ubuntu a veces publican el índice antes que los .deb (404 por unos minutos):
# reintentos de descarga y, si un parche sigue sin estar, se reintenta el upgrade con índice fresco.
echo 'Acquire::Retries "5";' >/etc/apt/apt.conf.d/80-retries
apt-get update -y
upgrade_ok=0
for intento in 1 2 3; do
  if apt-get -o Dpkg::Options::=--force-confold upgrade -y; then upgrade_ok=1; break; fi
  echo "upgrade falló (intento $intento): reintento en 60 s con índice nuevo"
  sleep 60
  apt-get update -y
done
if [ "$upgrade_ok" = 0 ]; then
  # Último recurso: aplica todos los parches disponibles y omite los que el mirror aún no tiene
  apt-get -o Dpkg::Options::=--force-confold upgrade -y --fix-missing
  echo "AVISO: algunos parches no estaban en el mirror; quedan para la próxima AMI (apt list --upgradable)"
fi
apt-get install -y ca-certificates curl gnupg unzip jq git rsync acl lsb-release \
  software-properties-common mysql-client nfs-common cron logrotate util-linux openssl stunnel4

# ---------- 2. PHP (PPA de Ondřej Surý: siempre el último parche de la versión menor) ----------
add-apt-repository -y ppa:ondrej/php
apt-get update -y

# PHP tiene que venir del PPA. Si el PPA no publica PHP para esta versión de Ubuntu (pasó con 26.04),
# apt toma en silencio el PHP de Ubuntu, que se queda en un parche viejo: mejor fallar aquí.
PHP_CANDIDATE=$(apt-cache policy "php${PHP_VERSION}-fpm" | awk '/Candidate:/ {print $2}')
case "$PHP_CANDIDATE" in
  *deb.sury.org*) echo "PHP ${PHP_VERSION} desde ppa:ondrej/php: $PHP_CANDIDATE" ;;
  *)
    echo "ERROR: php${PHP_VERSION}-fpm no viene de ppa:ondrej/php para ${CODENAME} (candidato: ${PHP_CANDIDATE:-ninguno})."
    echo "       Use un os.ubuntu que el PPA soporte (magento.infra.yaml)."
    exit 1
    ;;
esac

PKGS=("php${PHP_VERSION}-cli" "php${PHP_VERSION}-fpm" "php${PHP_VERSION}-common")
for ext in $(jq -r '.[]' <<<"$PHP_EXTENSIONS_JSON"); do
  case "$ext" in
    mysql | pdo_mysql) pkg="php${PHP_VERSION}-mysql" ;;
    dom | simplexml | xsl | xml) pkg="php${PHP_VERSION}-xml" ;;
    *) pkg="php${PHP_VERSION}-${ext}" ;;
  esac
  # Las extensiones sin paquete propio (ctype, fileinfo, sockets, sodium, opcache...) vienen en php-common o en el núcleo
  if apt-cache show "$pkg" >/dev/null 2>&1; then PKGS+=("$pkg"); fi
done
apt-get install -y $(printf '%s\n' "${PKGS[@]}" | sort -u)
update-alternatives --set php "/usr/bin/php${PHP_VERSION}"

# Verificación: cada extensión del YAML debe estar cargada
for ext in $(jq -r '.[]' <<<"$PHP_EXTENSIONS_JSON"); do
  case "$ext" in
    mysql) mod="pdo_mysql" ;;
    opcache) mod="Zend OPcache" ;;
    *) mod="$ext" ;;
  esac
  grep -qix "$mod" <<<"$(php -m)" || { echo "ERROR: falta la extensión PHP $ext"; exit 1; }
done

# php.ini de Magento (desde el YAML) para CLI y FPM
INI="/etc/php/${PHP_VERSION}/mods-available/zz-magento.ini"
jq -r 'to_entries[] | "\(.key) = \(.value)"' <<<"$PHP_INI_JSON" >"$INI"
cat >>"$INI" <<'EOF'
expose_php = Off
date.timezone = UTC
max_execution_time = 1800
max_input_vars = 10000
upload_max_filesize = 64M
post_max_size = 64M
opcache.enable = 1
opcache.save_comments = 1
opcache.interned_strings_buffer = 32
zend.assertions = -1
EOF
phpenmod -v "$PHP_VERSION" -s ALL zz-magento
echo "memory_limit = 2G" >"/etc/php/${PHP_VERSION}/cli/conf.d/99-magento-cli.ini"

# Pool de PHP-FPM: corre como www-data. El bootstrap ajusta max_children según la RAM.
install -d -o www-data -g www-data /var/log/php-fpm
cat >"/etc/php/${PHP_VERSION}/fpm/pool.d/www.conf" <<'EOF'
[www]
user = www-data
group = www-data
listen = /run/php/php-fpm.sock
listen.owner = www-data
listen.group = www-data
listen.mode = 0660
pm = static
pm.max_children = 8
pm.max_requests = 1000
request_terminate_timeout = 600
catch_workers_output = yes
php_admin_value[error_log] = /var/log/php-fpm/www-error.log
php_admin_flag[log_errors] = on
EOF
sed -i "s#^;*error_log = .*#error_log = /var/log/php-fpm/fpm.log#" "/etc/php/${PHP_VERSION}/fpm/php-fpm.conf"

# ---------- 3. nginx (repositorio oficial nginx.org, versión menor fijada) ----------
curl -fsSL https://nginx.org/keys/nginx_signing.key | gpg --dearmor -o /usr/share/keyrings/nginx-archive-keyring.gpg
NGINX_PKG=""
for channel in "packages" "packages/mainline"; do
  echo "deb [signed-by=/usr/share/keyrings/nginx-archive-keyring.gpg] https://nginx.org/${channel}/ubuntu ${CODENAME} nginx" \
    >/etc/apt/sources.list.d/nginx.list
  apt-get update -y || continue
  # Sin "exit" ni "head": con pipefail, cortar la tubería da SIGPIPE y aborta el script
  NGINX_PKG=$(apt-cache madison nginx | awk -v v="$NGINX_VERSION" '$3 ~ "^"v"\\." && !f {print $3; f=1}')
  [ -n "$NGINX_PKG" ] && break
done
[ -n "$NGINX_PKG" ] || { echo "ERROR: nginx ${NGINX_VERSION}.x no disponible para ${CODENAME}"; exit 1; }
cat >/etc/apt/preferences.d/99-nginx <<EOF
Package: nginx*
Pin: version ${NGINX_VERSION}.*
Pin-Priority: 1001
EOF
apt-get install -y "nginx=${NGINX_PKG}"
rm -f /etc/nginx/conf.d/default.conf
install -d /etc/nginx/magento /etc/nginx/ssl
install -m 644 "$SRC/files/nginx/nginx.conf" /etc/nginx/nginx.conf
install -m 644 "$SRC/files/nginx/magento-site.conf" /etc/nginx/conf.d/magento.conf
install -m 644 "$SRC/files/nginx/placeholder.conf" /etc/nginx/magento/placeholder.conf
cp /etc/nginx/magento/placeholder.conf /etc/nginx/magento/app.conf
echo "set_real_ip_from 10.0.0.0/8;" >/etc/nginx/magento/realip.conf   # el bootstrap pone el CIDR real de la VPC

# ---------- 4. Composer 2 (instalador verificado con su firma) ----------
EXPECTED=$(curl -fsSL https://composer.github.io/installer.sig)
curl -fsSL https://getcomposer.org/installer -o /tmp/composer-setup.php
ACTUAL=$(php -r "echo hash_file('sha384', '/tmp/composer-setup.php');")
[ "$EXPECTED" = "$ACTUAL" ] || { echo "ERROR: firma del instalador de Composer inválida"; exit 1; }
php /tmp/composer-setup.php --2 --install-dir=/usr/local/bin --filename=composer
rm -f /tmp/composer-setup.php
CV=$(composer --version --no-ansi 2>/dev/null | awk '{print $3}')
php -r "exit(version_compare('$CV', '$COMPOSER_MIN', '>=') ? 0 : 1);" || { echo "ERROR: Composer $CV < $COMPOSER_MIN"; exit 1; }

# ---------- 5. AWS CLI v2, CloudWatch Agent, SSM Agent ----------
case "$ARCH" in arm64) AWSARCH=aarch64 ;; *) AWSARCH=x86_64 ;; esac
curl -fsSL "https://awscli.amazonaws.com/awscli-exe-linux-${AWSARCH}.zip" -o /tmp/awscliv2.zip
unzip -q /tmp/awscliv2.zip -d /tmp && /tmp/aws/install --update && rm -rf /tmp/aws /tmp/awscliv2.zip

curl -fsSL "https://amazoncloudwatch-agent.s3.amazonaws.com/ubuntu/${ARCH}/latest/amazon-cloudwatch-agent.deb" -o /tmp/cwagent.deb
apt-get install -y /tmp/cwagent.deb && rm -f /tmp/cwagent.deb

# Ubuntu oficial trae el SSM Agent como snap; se asegura que esté activo
snap list amazon-ssm-agent >/dev/null 2>&1 || snap install amazon-ssm-agent --classic
systemctl enable snap.amazon-ssm-agent.amazon-ssm-agent.service

# ---------- 6. amazon-efs-utils (montaje de EFS con TLS) ----------
# build-essential (gcc/cc: linker de Rust), cmake + golang + perl (AWS-LC en modo FIPS); se quitan al terminar
BUILD_DEPS="build-essential cmake golang-go pkg-config libssl-dev"
apt-get install -y binutils gettext python3 make perl $BUILD_DEPS
# Swap temporal y 2 compilaciones en paralelo: rustc con aws-sdk-s3 usa varios GiB por proceso
if ! swapon --show | grep /swap-build >/dev/null; then
  fallocate -l 4G /swap-build && chmod 600 /swap-build && mkswap /swap-build && swapon /swap-build
fi
export CARGO_BUILD_JOBS=2
curl -fsSL https://sh.rustup.rs | sh -s -- -y --profile minimal
# shellcheck disable=SC1091
. "$HOME/.cargo/env"
EFS_TAG=$(git ls-remote --tags --sort=-v:refname https://github.com/aws/efs-utils 'v*' | awk '!/\^\{\}/ && !f {sub(".*/", "", $2); print $2; f=1}')
git clone --depth 1 --branch "$EFS_TAG" https://github.com/aws/efs-utils /tmp/efs-utils
(cd /tmp/efs-utils && ./build-deb.sh)
apt-get install -y /tmp/efs-utils/build/amazon-efs-utils*.deb
rm -rf /tmp/efs-utils "$HOME/.cargo" "$HOME/.rustup" "$HOME/go" "$HOME/.cache/go-build"
apt-get purge -y $BUILD_DEPS   # sin compiladores en la AMI final (menos superficie de ataque)
swapoff /swap-build && rm -f /swap-build
unset CARGO_BUILD_JOBS

# ---------- 7. CA de RDS (MySQL por TLS) ----------
curl -fsSL https://truststore.pki.rds.amazonaws.com/global/global-bundle.pem -o /etc/ssl/certs/rds-global-bundle.pem
chmod 644 /etc/ssl/certs/rds-global-bundle.pem

# ---------- 8. Usuario www-data: dueño de Magento y usuario de las sesiones SSM ----------
usermod -d /var/www -s /bin/bash www-data
install -d -o www-data -g www-data -m 2775 /var/www /var/www/releases /var/www/shared /var/www/shared/var \
  /var/www/shared/var/log /var/www/shared/var/report /var/www/.composer
install -m 644 -o www-data -g www-data "$SRC/files/www-data.bash_profile" /var/www/.bash_profile
install -d /mnt/efs

# ---------- 9. Scripts de Magento, servicios y logrotate ----------
install -d /usr/local/lib/magento
install -m 644 "$SRC/lib/common.sh" /usr/local/lib/magento/common.sh
for f in "$SRC"/bin/*; do install -m 755 "$f" "/usr/local/bin/$(basename "$f")"; done
install -m 644 "$SRC/files/systemd/magento-lifecycle-watch.service" /etc/systemd/system/
install -m 644 "$SRC/files/logrotate-magento" /etc/logrotate.d/magento
systemctl daemon-reload

cat >/etc/magento-ami.env <<EOF
PHP_VERSION=${PHP_VERSION}
UBUNTU_VERSION=$(. /etc/os-release && echo "$VERSION_ID")
AMI_BUILT=$(date -u +%Y-%m-%dT%H:%M:%SZ)
EOF

# Placeholder: nginx responde 200 en /health_check.php y 503 en el resto hasta el primer deploy
openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj "/CN=magento.internal" \
  -keyout /etc/nginx/ssl/self.key -out /etc/nginx/ssl/self.crt
nginx -t
systemctl enable nginx "php${PHP_VERSION}-fpm" cron

# ---------- 10. Limpieza ----------
apt-get autoremove -y
apt-get clean
rm -rf /tmp/ami /var/lib/apt/lists/*
rm -f /etc/nginx/ssl/self.key /etc/nginx/ssl/self.crt   # cada instancia genera su propio certificado
cloud-init clean --logs
echo "AMI base lista: PHP $(php -r 'echo PHP_VERSION;'), $(nginx -v 2>&1), $(COMPOSER_ALLOW_SUPERUSER=1 composer --version --no-ansi 2>/dev/null | awk 'NR==1')"
