# Repositorio de código de Magento

El código de Magento vive en un repositorio aparte de esta infraestructura. Este documento dice qué debe
tener ese repositorio para que el deploy automático lo construya, y cómo su CI lanza un deploy.

## Cómo se conectan

| Repositorio | Contiene | Cambia con |
| --- | --- | --- |
| **infra** (este) | Terraform, AMI (Packer + `ami/`), scripts de deploy | Cambios de infraestructura o de versiones (`magento.infra.yaml`) |
| **magento** | `composer.json`, `composer.lock`, módulos propios, tema, `config.php` | Cada cambio de código |

1. GitHub Actions empaqueta el commit (`git archive`), lo sube a `s3://<artifacts>/source/<sha>.tar.gz` y lanza el
   deploy (`deploy.sh <env> <sha> --source ...`), con un rol de AWS asumido por OIDC.
2. Se lanza la EC2 de deploy (AMI de este repo). Toma **ese código de S3**, corre `composer install` con las llaves
   de repo.magento.com y construye la release. **No necesita acceso a GitHub ni tokens de ningún usuario.**
3. La release se publica en S3 y se activa en todas las instancias web y en Varnish.

El repositorio de Magento **no** necesita saber nada de la infraestructura: ni credenciales de base de datos, ni `env.php`, ni IPs.

## Qué debe tener el repositorio de Magento

En la **raíz** del repositorio (la raíz del proyecto Magento):

- `composer.json` y `composer.lock` (el lock es obligatorio: el build usa `composer install`, no `update`).
- En `composer.json`:
  ```json
  {
    "repositories": [{ "type": "composer", "url": "https://repo.magento.com/" }],
    "config": {
      "platform": { "php": "8.5.0" }
    }
  }
  ```
  `config.platform.php` debe coincidir con `php.version` de `magento.infra.yaml` (repositorio infra).
- `app/code/` (módulos propios), `app/design/` (tema), `app/i18n/` si aplica.
- `app/etc/config.php`: su sección `modules` es la que queda en el ambiente (ver "config.php: qué manda").
  La primera vez siembra todo el archivo en EFS.

## Qué NO debe tener

El `.gitignore` es una **lista blanca** (ver `magento-repo-template/.gitignore`): solo entran `composer.json`,
`composer.lock`, `app/code`, `app/design`, `app/i18n`, `app/etc/config.php`, `patches/`, `scripts/` y `.github/`.
`vendor/`, `bin/`, `pub/`, `setup/`, `lib/`, `generated/` y `nginx.conf.sample` los instala `composer install`.

- **Nunca** `app/etc/env.php` ni `auth.json`: las credenciales viven en Secrets Manager. Si alguno llega al repo,
  el deploy lo ignora (env.php se reemplaza por el de EFS y auth.json no entra al artefacto), pero queda expuesto en git.
- Módulos de terceros por Composer, no copiados en `app/code`, siempre que el proveedor lo permita.

## Parches (m2-hotfixes)

Igual que Adobe Commerce Cloud: si el repositorio trae `m2-hotfixes/*.patch`, el deploy los aplica en orden
alfabético después de `composer install` y antes de compilar. Si un parche no aplica, el deploy falla (no se
publica una release a medio parchar). Si ya está incluido en la versión, se omite y queda en el log.

## Controles antes del deploy

`.github/workflows/checks.yml` corre en cada pull request y antes de cada deploy: rechaza credenciales o
archivos del ambiente en el repositorio, valida `composer.json`/`composer.lock` y escanea secretos con gitleaks.

## config.php: qué manda

En cada deploy la sección `modules` del `config.php` del repositorio **reemplaza** la de EFS (habilitar o
deshabilitar un módulo = cambiar `config.php` en git). Si cambió, el deploy corre `setup:upgrade`.
`scopes`, `themes` y el resto siguen siendo los de EFS.

## Credenciales del build (se configuran en el repositorio infra)

| Credencial | Variable de Terraform (como `TF_VAR_...`) |
| --- | --- |
| Llaves de repo.magento.com | `composer_public_key`, `composer_private_key` |
| Repositorios Composer de terceros | `composer_auth_extra_json`, por ejemplo `{"http-basic": {"composer.amasty.com": {"username": "...", "password": "..."}}}` |
| Lectura del repositorio de Magento | No hace falta con GitHub Actions (`--source`). Solo si se usa `code_repo_url`: `git_token` + `git_username` |

## Primer commit del repositorio

`scripts/init-magento-repo.sh` arma el repositorio con lo que hoy corre en el ambiente: `composer.json` y
`composer.lock` de la release activa, `config.php` de EFS, la plantilla `magento-repo-template/` (lista blanca,
README y workflow) y `scripts/deploy.sh`. Crea las ramas `main` y `staging`; no hace push.

```bash
scripts/init-magento-repo.sh staging ~/src/Martech-Magento-GlobalBank \
  https://github.com/A7-OMN986-K3/Martech-Magento-GlobalBank.git
```

## Deploy desde GitHub Actions (OIDC)

Terraform (`infra/terraform/github.tf`) crea:

| Recurso | Detalle |
| --- | --- |
| Proveedor OIDC `token.actions.githubusercontent.com` | Uno por cuenta. Si ya existe, `create_github_oidc_provider = false` |
| Rol `magento-<env>-github-deploy` | Política de confianza: solo `repo:<github_repository>:ref:refs/heads/<github_deploy_branch>` y audiencia `sts.amazonaws.com` |
| Política `magento-<env>-deployer` adjunta | Solo lanzar la EC2 de deploy según su launch template, escribir `deploy_ref` y leer el log |

Sin llaves de AWS en GitHub. Otra rama, un fork o un pull request no pueden asumir el rol.

En el repositorio de Magento, **Settings → Secrets and variables → Actions → Variables**:

| Variable | Valor |
| --- | --- |
| `AWS_DEPLOY_ROLE_ARN` | `terraform output -raw github_deploy_role_arn` |
| `AWS_REGION` | `us-east-1` (opcional) |

El workflow `.github/workflows/deploy-staging.yml` corre en cada push a `staging` (y a mano con *Run workflow*):
empaqueta el commit, asume el rol y ejecuta `scripts/deploy.sh staging <sha> --source <tar.gz>`: sube el código a
S3, lanza la EC2 de deploy, espera y sale con 0 o 1.

La EC2 solo acepta código de `s3://<artifacts-del-ambiente>/source/`; esos paquetes expiran a los 30 días.
Correr `deploy.sh` sin `--source` (ni `code_repo_url`) falla a propósito si ya hay una release: así nunca se
despliega un Magento vacío encima del código del proyecto.

## Un deploy a la vez

Dos deploys simultáneos al mismo ambiente compiten por la base de datos y por `env.php`/`config.php`. Usa la
concurrencia del CI (como `concurrency` en el ejemplo) para que se encolen.
