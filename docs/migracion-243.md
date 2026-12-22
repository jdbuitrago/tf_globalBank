# Migración desde el ambiente 2.4.3 (media y base de datos)

Procedimiento manual usado para traer la media y la base del ambiente 2.4.3 a staging (diciembre 2026).
Sirve igual para producción cambiando `staging` por `production` y el origen por el servidor de producción.

Buckets (cuenta 397983432148): `magento-<env>-backups-<cuenta>`. Todo lo de la migración va bajo `migracion/`:

```
s3://magento-staging-backups-397983432148/
├── migracion/media/   ← media de Magento (las instancias web pueden leerla: política ReadMigrationMedia)
└── migracion/db/      ← dump de la base (solo lectura con URL prefirmada)
```

> **No dejes el dump en `import/magento.sql.gz`** salvo que quieras que lo importe el deploy: si la base está
> vacía, el deploy lo importa solo y rota la llave de cifrado. Si eso pasa sin la llave vieja cargada, los
> datos cifrados (SMTP, pasarelas, Duo) se pierden.

La regla de lifecycle del bucket de backups pasa todo a Glacier IR a los 30 días y lo borra a los 365.
Al terminar la migración, borra `migracion/`.

## 1. Media

Solo se migra media de Magento. En el 2.4.3 `pub/media` tenía ~126 GB, de los cuales ~20 GB eran media real;
el resto eran archivos de integraciones (`procesado`, `inventory_files`, `import`, `delta`, `log`, `analytics`)
que **no** van al EFS: en `pub/media` son descargables por cualquiera. Si una integración los necesita, en el
código nuevo deben vivir en `var/`.

No se copian (se regeneran): `catalog/product/cache`, `tmp`, `captcha`, `.thumbswysiwyg`, `*/.thumbs`.

**Servidor viejo → S3** (credenciales temporales en variables de entorno; tarda horas por la cantidad de
archivos, `sync` es reanudable):
```bash
cd /ruta/magento/pub/media
nohup aws s3 sync . s3://magento-staging-backups-397983432148/migracion/media/ \
  --exclude "catalog/product/cache/*" --exclude "tmp/*" --exclude "captcha/*" \
  --exclude "procesado/*" --exclude "inventory_files/*" --exclude "import/*" \
  --exclude "delta/*" --exclude "log/*" --exclude "analytics/*" \
  --exclude ".thumbswysiwyg/*" --exclude "*/.thumbs/*" \
  --no-follow-symlinks --only-show-errors > /root/media-upload.log 2>&1 &
```

**S3 → EFS** (instancia web, sesión SSM como www-data; los archivos quedan con el dueño correcto):
```bash
aws configure set default.s3.max_concurrent_requests 64
nohup aws s3 sync s3://magento-staging-backups-397983432148/migracion/media/ /mnt/efs/media/ \
  --only-show-errors > /var/www/shared/var/log/media-sync.log 2>&1 &
```
No lances deploys ni instance refresh mientras corre. Al terminar la subida, repite este paso para traer el resto.

**Verificar:** `aws s3 sync ... --dryrun | wc -l` en el origen debe dar `0`, y los conteos coinciden:
```bash
# origen
find . \( -path ./catalog/product/cache -o -path ./tmp -o -path ./captcha -o -path ./procesado \
  -o -path ./inventory_files -o -path ./import -o -path ./delta -o -path ./log -o -path ./analytics \
  -o -path ./.thumbswysiwyg -o -name .thumbs \) -prune -o -type f -print | wc -l
# instancia web
find /mnt/efs/media -type f -not -path '*/catalog/product/cache/*' | wc -l
```

**Día del corte:** repetir los dos `sync` (solo copian el delta).

## 2. Base de datos

### Preparar el dump

El dump del 2.4.3 (MySQL 8.0) traía sentencias que Aurora rechaza por falta de privilegios de superusuario.
Revisar y limpiar antes de subir:
```bash
gzip -dc dump.sql.gz | tail -1                              # "-- Dump completed on ..."
gzip -dc dump.sql.gz | grep -m5 -E '^(CREATE DATABASE|USE )' # no debe haber: lo mandaría a otra base
gzip -dc dump.sql.gz | sed -E \
  -e 's/DEFINER=`[^`]+`@`[^`]+`//g' \
  -e '/^SET @@GLOBAL.GTID_PURGED/,/;$/d' \
  -e '/SQL_LOG_BIN/d' -e '/^USE `/d' -e '/^CREATE DATABASE/d' \
  | gzip -6 > magento.sql.gz
aws s3 cp magento.sql.gz s3://magento-staging-backups-397983432148/migracion/db/magento.sql.gz
```

### Importar (a mano)

**Desde tu máquina:**
```bash
aws rds create-db-cluster-snapshot --db-cluster-identifier magento-staging \
  --db-cluster-snapshot-identifier magento-staging-antes-import
aws ssm put-parameter --name /magento/staging/cron_paused --value 1 --overwrite
aws s3 presign s3://magento-staging-backups-397983432148/migracion/db/magento.sql.gz --expires-in 7200
```

**En la instancia web** (como www-data, o como root anteponiendo `sudo -u www-data` a todo `php`):
```bash
umask 077
php -r '$c=(include "/mnt/efs/shared/app/etc/env.php")["db"]["connection"]["default"];
  printf("[client]\nhost=%s\nuser=%s\npassword=\"%s\"\nssl-ca=/etc/ssl/certs/rds-global-bundle.pem\nssl-mode=VERIFY_IDENTITY\n",
  $c["host"], $c["username"], $c["password"]);' > /tmp/db.cnf

# Vaciar la base (borra la instalación actual)
mysql --defaults-extra-file=/tmp/db.cnf -e \
  "DROP DATABASE magento; CREATE DATABASE magento CHARACTER SET utf8mb4 COLLATE utf8mb4_general_ci;"

# Importar en segundo plano (pegar la URL prefirmada en el read)
cat > /tmp/import.sh <<'EOF'
#!/bin/bash
set -o pipefail
curl -fsS "$URL" | gunzip | mysql --defaults-extra-file=/tmp/db.cnf --max_allowed_packet=256M magento
echo "fin: $?"
EOF
chmod 700 /tmp/import.sh
read URL
URL="$URL" nohup /tmp/import.sh > /tmp/import.log 2>&1 &
```

**Llave de cifrado del 2.4.3.** Se pasa en base64 (conserva varias llaves separadas por saltos de línea).
Nunca pegarla en chats ni tickets.
```bash
# servidor viejo
php -r 'echo base64_encode((include "/ruta/magento/app/etc/env.php")["crypt"]["key"]), "\n";'
# instancia web
stty -echo; printf 'llave (base64): '; read B; stty echo; echo
B="$B" php -r '$f="/mnt/efs/shared/app/etc/env.php"; $e=include $f;
  $e["crypt"]["key"]=base64_decode(getenv("B"), true) ?: exit("base64 inválido\n");
  $t="$f.tmp"; file_put_contents($t, "<?php\nreturn ".var_export($e, true).";\n"); chmod($t, 0660); rename($t, $f);'
unset B
```
Los deploys conservan la llave que haya en `env.php`.

**Quitar `scopes` y `themes` del `config.php` del EFS antes del upgrade** (ver "Problemas conocidos"):
```bash
php -r '$f="/mnt/efs/shared/app/etc/config.php"; copy($f, "$f.bak-".date("YmdHis"));
  $c=include $f; unset($c["scopes"], $c["themes"]);
  $t="$f.tmp"; file_put_contents($t, "<?php\nreturn ".var_export($c, true).";\n"); rename($t, $f);'
```

**Recargar PHP-FPM** (como root; OPcache no relee archivos, ver "Problemas conocidos"):
```bash
systemctl restart php8.5-fpm
```

**Actualizar a 2.4.9:**
```bash
cd /var/www/current
php bin/magento maintenance:enable
php bin/magento setup:upgrade --keep-generated     # --keep-generated: sin él se borra el código compilado
php bin/magento app:config:status                  # "Config files are up to date."
php bin/magento indexer:set-mode schedule          # recrea los triggers con el formato de 2.4.9
nohup php bin/magento indexer:reindex > /var/www/shared/var/log/reindex.log 2>&1 &
# al terminar el reindex:
php bin/magento cache:flush                        # limpia también Varnish
php bin/magento maintenance:disable
rm -f /tmp/db.cnf /tmp/import.sh /tmp/import.log
```
```bash
# desde tu máquina
aws ssm put-parameter --name /magento/staging/cron_paused --value 0 --overwrite
```

**Verificar que la llave descifra** (no muestra el valor):
```bash
php -r 'require "app/bootstrap.php";
  $om=\Magento\Framework\App\Bootstrap::create(BP, $_SERVER)->getObjectManager();
  $v=$om->get(\Magento\Framework\App\Config\ScopeConfigInterface::class)->getValue("smtp/configuration_option/password");
  echo $om->get(\Magento\Framework\Encryption\EncryptorInterface::class)->decrypt((string)$v) !== "" ? "llave OK\n" : "NO descifra\n";'
```

**Rollback:** restaurar el snapshot `magento-staging-antes-import`.

### Después de importar

- El admin usa los usuarios del 2.4.3 (los creados por el instalador ya no existen).
- URLs base, motor de búsqueda (OpenSearch) y Varnish no hace falta tocarlos: los fija `env.php` y prevalecen
  sobre la base. `cookie_domain` del 2.4.3 es el mismo dominio de staging.
- Errores de "clase no existe" son esperables hasta migrar los módulos custom (Omnipro, Mageplaza, Amasty,
  WeltPixel, Bss, Sm…). Revisar `var/log/exception.log` y `var/report/`.
- El SMTP del 2.4.3 es `Mageplaza_Smtp` contra Office 365 con usuario y contraseña: no funciona hasta migrar
  el módulo, y hay que confirmar que esa cuenta siga aceptando SMTP AUTH.

## Problemas conocidos

**`setup:upgrade` pregunta si borrar stores o temas → responder `no`.**
El `config.php` del repositorio se generó con la instalación limpia y trae `scopes` (solo `admin` y
`default`) y `themes` (Luma/Blank). El deploy siembra el `config.php` del EFS con él, y al importar una base
con otros stores (Premium, Standard) y otro tema (`Omnipro/globalbank`), Magento quiere sincronizar la base con
el archivo borrando los que no aparecen. Si se responde `no` sin quitar esas secciones, el sitio queda con
*"The configuration file has changed. Run app:config:import"* hasta corregirlo y correr
`app:config:import`. Cuando se migre el tema, correr `php bin/magento app:config:dump scopes themes` y llevar
esas secciones al `config.php` del repo con un PR.

**Cambios a mano en `env.php` o `config.php` no se ven en la web.**
PHP-FPM corre con `opcache.validate_timestamps = 0`: no relee archivos PHP ya compilados. El deploy lo resuelve
recargando FPM al cambiar la release; tras una edición manual hay que hacerlo a mano en **todas** las
instancias web (`systemctl restart php8.5-fpm`). Síntoma: la consola (`bin/magento`) ve el cambio y la web no.

**`bin/magento` como root.** Deja archivos de root en `var/`, `generated/` o `pub/static` que la web luego no
puede escribir. Usar siempre `sudo -u www-data php bin/magento ...`. Para corregir:
`chown -R www-data:www-data /var/www/current/{var,generated,pub/static}`.
