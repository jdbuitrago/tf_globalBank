# Magento 2.4.9 en AWS

Infraestructura (Terraform), AMI base (Packer) y deploy automatizado para Magento 2.4.9.
Reutiliza la VPC y los dos ALB existentes sin modificarlos. Las versiones salen de `magento.infra.yaml`.

**Dos repositorios:** este tiene la infraestructura, la AMI y el mecanismo de deploy. El **código de Magento** vive en
un repositorio aparte (GitHub, rama `staging`); en cada merge, GitHub Actions sube el código del commit a S3 y lanza
la EC2 de deploy, sin tokens de git. Qué debe tener ese repositorio y cómo funciona su CI:
[docs/repo-magento.md](docs/repo-magento.md).

```
magento.infra.yaml          versiones (fuente única): Ubuntu, Magento, PHP, nginx, Composer, servicios
infra/terraform/            infraestructura (staging y production con los mismos archivos)
  envs/*.tfvars             valores por ambiente
  templates/                user-data de web/deploy y de Varnish
packer/ami.pkr.hcl          AMI base (Ubuntu LTS arm64 + runtime de Magento)
ami/install.sh              único script de instalación de la AMI
ami/bin/                    scripts que quedan en la AMI (/usr/local/bin)
  magento-bootstrap           arranque de cada instancia (web o deploy)
  magento-deploy              deploy completo (corre en la EC2 temporal de deploy)
  magento-switch-release      activa una release en una instancia (lo llama SSM)
  magento-render-env          genera el env.php único del ambiente en EFS
  magento-cron                cron de Magento (respeta la pausa del deploy)
  magento-lifecycle-watch     espera al cron antes de que el ASG apague la instancia
docs/repo-magento.md        guía para el repositorio de código de Magento
scripts/                    se corren desde tu máquina o CI
  build-ami.sh                hornea la AMI y la publica
  deploy.sh                   lanza un deploy y espera el resultado (independiente de Terraform: se copia al repo de Magento)
  rollback.sh                 rollback instantáneo a una release ya construida (sin recompilar)
  session.sh                  shell como www-data en una instancia web
  promote-ami.sh              lleva a producción la misma AMI probada en staging
```

## Arquitectura

```
Imperva → ALB público :443 → TG varnish → HAProxy (TLS) → Varnish :6081 → HAProxy → ALB interno :443 → TG web → ASG web (nginx :443 + PHP-FPM)
                                                                                                            │
                          EFS (TLS): pub/media + app/etc/env.php + app/etc/config.php  ◄────────────────────┤
                          Aurora MySQL 3 en cluster (TLS obligatorio) · OpenSearch 3 · Valkey (caché y sesiones, TLS) ◄─┘
```

- **Escalable:** las instancias web no guardan estado. El código viene de un artefacto en S3; media, `env.php` y `config.php` viven en EFS; las sesiones y la caché, en Valkey. Una instancia nueva arranca, baja la release activa, enlaza EFS y entra al balanceador sin intervención.
- **Un solo `env.php` y un solo `config.php` por ambiente**, en EFS (`/mnt/efs/shared/app/etc`). Cada release los enlaza por symlink. Solo los escribe la EC2 de deploy (un único escritor):
  - `env.php` lo genera `magento-render-env` desde el secreto `magento-<env>/app`. Sobrescribe solo lo que administra la infraestructura (DB, Valkey, OpenSearch, Varnish, URLs, admin) y conserva lo que escribe Magento (llave de cifrado y su rotación, `install.date`, `cache_types`).
  - `config.php`: el de EFS manda. Se siembra con el del repositorio la primera vez; `setup:upgrade` agrega los módulos nuevos.
- **www-data** es dueño de todo Magento: nginx, PHP-FPM, el cron, el build y las sesiones SSM corren como www-data.
- **Cron de Magento:** cada minuto desde `/etc/cron.d/magento` (no en el crontab de www-data), con `magento-cron`, que se
  pausa durante el deploy y al apagar la instancia. `bin/magento cron:install` está bloqueado a propósito (www-data está
  en `/etc/cron.deny`): crearía un segundo cron con jobs duplicados contra una release fija.

### Tamaño de headers de respuesta (X-Magento-Tags)

Con Varnish, Magento manda en `X-Magento-Tags` un tag por cada producto, categoría y bloque de la página, y Varnish
los usa para purgar. Ese header viaja desde PHP hasta Varnish por cada salto, y cada uno tiene su propio límite:

| Salto | Límite | Dónde se configura |
|---|---|---|
| nginx ← PHP-FPM | `fastcgi_buffer_size 64k`, `fastcgi_buffers 16 32k` | `magento-switch-release` (ajusta el `nginx.conf.sample` de la release, que trae 32k) |
| **ALB interno** | **32 KB en total de headers de respuesta. Límite fijo de AWS, no se puede cambiar** | — |
| HAProxy (Varnish → ALB interno) | `tune.bufsize 81920` (por defecto 16k) | `varnish-user-data.sh.tftpl` |
| Varnish | `http_resp_hdr_len=65536`, `http_resp_size=98304`, `workspace_backend=256k` | `varnish-user-data.sh.tftpl` |

nginx, HAProxy y Varnish aceptan hasta unos 64 KB. **El límite real es el del ALB interno: 32 KB.** Una página que lo
pase responde 502. Si el corte es en nginx, aparece en `/var/log/nginx/error.log` como
`upstream sent too big header`. Si el corte es en el ALB, aparece como 502 sin rastro en nginx.

Una página normal queda por debajo de 7 KB. Si una pasa de 32 KB, la causa es un bloque que declara demasiados tags y
no se arregla subiendo límites. El caso típico es un bloque o widget que hereda de
`Magento\Catalog\Block\Product\ListProduct` fuera de una página de categoría. Su `getIdentities()` recorre la
colección de la categoría raíz y genera un `cat_p_*` por cada producto del catálogo. Así pasó con
`Omnipro\Widget\Block\Widget\CountDown` (2.600 tags, 34 KB) hasta la versión 1.0.5 del módulo. Para diagnosticar, en una
instancia web:

```bash
curl -sk -o /dev/null -D /tmp/h.txt -H 'Host: <dominio>' https://127.0.0.1/<ruta> && wc -c /tmp/h.txt
grep -i '^x-magento-tags' /tmp/h.txt | cut -d' ' -f2- | tr -d '\r' | tr ',' '\n' | sed -E 's/_[0-9]+$//' | sort | uniq -c | sort -rn | head
```

## Credenciales: dónde va cada una

| Credencial | Dónde | Quién la usa |
| --- | --- | --- |
| Llaves de repo.magento.com (Composer) | `TF_VAR_composer_public_key` / `TF_VAR_composer_private_key` → secreto `magento-<env>/build` | Solo la EC2 de deploy, en `auth.json` temporal (600) que se borra al terminar. Nunca llegan a la AMI, al artefacto ni a las instancias web. |
| Repositorios Composer de terceros (Amasty, Mageplaza...) | `TF_VAR_composer_auth_extra_json` → secreto `magento-<env>/build` | Solo la EC2 de deploy (se combina en el mismo `auth.json` temporal) |
| Llave de cifrado del 2.4.3 (si se importa su base) | `TF_VAR_magento_crypt_key` → secreto `magento-<env>/app` | Siembra `env.php`; el deploy la rota después de importar |
| DB, OpenSearch, Valkey, admin | Generadas por Terraform → secreto `magento-<env>/app` | `magento-render-env` (deploy) |

Las llaves de Composer se crean en commercemarketplace.adobe.com → My profile → Access Keys.

## Paso a paso

### 0. Una sola vez
- Herramientas locales: Terraform ≥ 1.10, Packer ≥ 1.10, AWS CLI v2, `session-manager-plugin`, `jq`.
- Bucket de estado con versionado (`envs/<env>.backend.hcl`).
- Completar `envs/staging.tfvars`: red, ALB, `base_url`, `admin_frontname`, `admin_email`, `github_*` (repositorio, rama e IDs del token OIDC).
- SG del ALB interno: entrada 443 desde la VPC (o desde el SG `magento-staging-varnish`).
- La zona de la primera subnet debe estar habilitada en los dos ALB.

### 1. Infraestructura base
```bash
export TF_VAR_composer_public_key=...  TF_VAR_composer_private_key=...
export TF_VAR_magento_crypt_key=...    # si se importa la base del 2.4.3

cd infra/terraform
terraform init -backend-config=envs/staging.backend.hcl
terraform plan  -var-file=envs/staging.tfvars -out=plan
terraform apply plan                   # OpenSearch y RDS tardan 20–40 min
```

### 2. AMI base
```bash
scripts/build-ami.sh staging           # ~20–30 min; publica /magento/staging/ami_id
```

### 3. Cómputo
`compute_enabled = true` en `envs/staging.tfvars` y:
```bash
terraform apply -var-file=envs/staging.tfvars
```
Las instancias web arrancan con un placeholder (health check 200, sitio 503) hasta el primer deploy.
Apunta el listener del ALB interno al target group nuevo (a mano):
```bash
aws elbv2 modify-listener --listener-arn <listener 443 del ALB interno> \
  --default-actions Type=forward,TargetGroupArn=$(terraform output -raw web_target_group_arn)
```

### 4. Datos (opcional) y primer deploy
- Migración desde el 2.4.3 (media y base, procedimiento manual y problemas conocidos): [docs/migracion-243.md](docs/migracion-243.md).
- Importación automática de la base: si la base está vacía y existe `s3://<backup_bucket>/import/magento.sql.gz`,
  el deploy la importa y rota la llave de cifrado (requiere `TF_VAR_magento_crypt_key` con la llave del 2.4.3).

El deploy normal lo dispara GitHub Actions al hacer push a la rama del ambiente. A mano:
```bash
scripts/deploy.sh staging <sha> --source codigo.tar.gz   # o "scripts/deploy.sh staging" para repetir el último
```
La EC2 de deploy: baja el código de S3 (o `composer create-project` de Magento 2.4.9 si aún no hay release),
genera `env.php`/`config.php` en EFS, importa la base o instala Magento si está vacía, corre `setup:upgrade`,
compila, publica el artefacto y el VCL, cambia la release en todo el ASG y en Varnish, y se apaga.
Log: `aws logs tail /magento-staging/deploy --follow`. Resultado: parámetro `/magento/staging/last_deploy_status`.

### 5. Operación
- Shell como www-data: `scripts/session.sh staging` (requiere la política `magento-staging-operator`; se puede adjuntar sola con `operator_role_names`).
- Nuevos deploys: `scripts/deploy.sh staging <ref>`, o desde el CI del repo de Magento con la política `magento-staging-deployer` (`deployer_role_names`).
- Parches de PHP/nginx/Ubuntu: `scripts/build-ami.sh staging` (hace instance refresh del ASG). Producción **no** se hornea:
  cuando la AMI esté probada en staging, `scripts/promote-ami.sh` publica ese mismo ID en `/magento/production/ami_id`
  (misma cuenta y región; rollback: `scripts/promote-ami.sh <ami anterior>`).
- Rollback de código:
  - **Instantáneo** (segundos, sin recompilar): `scripts/rollback.sh staging` lista las releases guardadas y
    `scripts/rollback.sh staging <sha>` activa una. Cambia también el VCL si esa release usaba otro. Verifica la
    base con `setup:db:status` y, si la release no es compatible (hubo `setup:upgrade` o cambio de módulos
    después), vuelve sola a la release que estaba.
  - **Con git** (siempre): `git revert` del commit y push a la rama del ambiente. Hazlo también después de un
    rollback instantáneo, o el próximo push vuelve a desplegar el código malo.
  - La base de datos nunca se revierte: un `setup:upgrade` aplicado no se deshace.
- Releases en S3: se conservan siempre la activa y las 3 más recientes (sin importar su antigüedad); el resto
  se borra a los 7 días de quedar retirado.
- Dejar viva la EC2 de deploy para depurar: parámetro `/magento/staging/keep_deploy_instance = 1`.
- Cambios a mano en `env.php` o `config.php` (EFS): PHP-FPM tiene `opcache.validate_timestamps = 0` y no los
  ve hasta recargarlo. Después de editarlos: `systemctl restart php8.5-fpm` en **todas** las instancias web.
- `bin/magento` siempre como www-data (`sudo -u www-data php bin/magento ...`): como root deja archivos que la
  web no puede escribir.

## Lo que lleva la AMI base

| Componente | Versión | Origen |
| --- | --- | --- |
| Ubuntu Server | `os.ubuntu` del YAML (24.04 LTS), arm64, todos los parches | AMI oficial de Canonical |
| PHP CLI + FPM | `php.version` (8.5), último parche, extensiones del YAML | PPA ondrej/php |
| nginx | `nginx.version` (1.30.x), fijado por apt pinning | nginx.org |
| Composer | 2.x ≥ 2.10, instalador verificado por firma | getcomposer.org |
| AWS CLI v2, CloudWatch Agent, SSM Agent | últimos | AWS |
| amazon-efs-utils | último release (EFS con TLS) | github.com/aws/efs-utils |
| mysql-client, git, jq, rsync, cron | Ubuntu | apt |
| CA de RDS | global-bundle.pem | AWS |
| Scripts de Magento, config de nginx/PHP, logrotate, servicio de lifecycle | este repo (`ami/`) | — |

No lleva código de Magento, credenciales ni `env.php`.

## Seguridad

- **Red:** sin IP pública, sin SSH; acceso solo por SSM como www-data (sesiones registradas en `/magento-<env>/ssm-sessions`). Un SG por capa.
- **IMDSv2** obligatorio con `hop_limit = 1` en todas las instancias y en la AMI.
- **Cifrado en reposo** con las llaves administradas por AWS (`aws/ebs`, `aws/rds`, `aws/es`, `aws/elasticfilesystem`, `aws/secretsmanager`), SSE-S3 y la llave de servicio de ElastiCache. Sin llaves KMS propias.
- **Cifrado en tránsito:** MySQL con `require_secure_transport = ON` y verificación del CA; Valkey `tls://`; OpenSearch HTTPS TLS 1.2+; EFS con TLS; S3 rechaza peticiones sin TLS 1.2+.
- **Mínimo privilegio:** las instancias web no leen secretos (solo `env.php` en EFS); el rol de deploy solo maneja instancias de Packer con el tag `PackerBuild`.
- Imperva protege el ALB público (su SG solo acepta tráfico de Imperva). nginx toma la IP real de `Incap-Client-IP`.
- Recomendado a nivel de cuenta (a mano, afecta toda la región): `aws ec2 enable-ebs-encryption-by-default` y `aws ec2 modify-instance-metadata-defaults --http-tokens required --http-put-response-hop-limit 1`.

## Salida a producción

Terraform no modifica los ALB existentes (ni listeners, ni reglas, ni SG). El día de salida:
```bash
aws elbv2 modify-listener --listener-arn <listener 443 del ALB público> \
  --default-actions Type=forward,TargetGroupArn=$(terraform output -raw varnish_target_group_arn)
```
Rollback: lo mismo con los target groups anteriores de los dos ALB (anota sus ARN antes del cambio).
