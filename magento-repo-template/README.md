# Martech Magento GlobalBank

Código de Magento Open Source 2.4.9. La infraestructura (AWS, Terraform, AMI y mecanismo de deploy) vive en
otro repositorio; aquí solo va el código.

## Qué se versiona

| Ruta | Contenido |
|---|---|
| `composer.json`, `composer.lock` | Magento y extensiones de terceros (siempre con el lock actualizado) |
| `app/code/` | Módulos propios (`Vendor/Module`) |
| `app/design/` | Temas propios |
| `app/i18n/` | Paquetes de idioma propios |
| `app/etc/config.php` | Módulos habilitados (lo que diga este archivo es lo que queda en el ambiente) |
| `m2-hotfixes/*.patch` | Parches sobre `vendor/` (mismo esquema que Adobe Commerce Cloud): el deploy los aplica en orden alfabético |
| `patches/` | Parches de `cweagles/composer-patches`, si se usa |
| `.eslintrc`, `.stylelintrc*`, `.php-cs-fixer.dist.php`, `package.json`, `commitlint.config.js`, `.gitleaks.toml`… | Herramientas de calidad y desarrollo local (no afectan el deploy) |

`vendor/`, `generated/`, `pub/static/`, `bin/`, `setup/` y demás los instala Composer o los genera el build:
no se versionan (ver `.gitignore`). **Nunca** se suben `auth.json` ni `app/etc/env.php`: las credenciales y la
configuración del ambiente las pone la infraestructura.

## Ramas y deploy

| Rama | Ambiente | Cómo |
|---|---|---|
| `staging` | staging (`https://link.gbstagepanama.com/`) | Automático en cada push (GitHub Actions) |

Antes de cada deploy, y en cada pull request, corren los controles (`.github/workflows/checks.yml`). Si alguno
falla, no se despliega:

- Ningún `auth.json`, `env.php`, `.env`, llave privada ni `vendor/` en el repositorio.
- `composer validate`: `composer.json` válido y `composer.lock` al día (si cambias `composer.json`, sube el lock).
- Escaneo de secretos con gitleaks (usa `.gitleaks.toml` si existe).

El workflow (`.github/workflows/deploy-staging.yml`) asume un rol de AWS por OIDC (sin llaves) y lanza la EC2
de deploy dentro de la VPC. Cada deploy:

1. Toma el código del commit (Actions lo sube a S3; la EC2 no necesita acceso a GitHub) y corre `composer install --no-dev`.
2. Aplica los módulos de `app/etc/config.php`, corre `setup:upgrade` si hace falta, compila y genera estáticos.
3. Publica la release en todas las instancias web y actualiza el VCL de Varnish.

El resultado y el log quedan en la ejecución de Actions. Un deploy a la vez: los siguientes esperan.

## Desarrollo local

1. Copia `auth.json.sample` a `auth.json` con tus llaves de [repo.magento.com](https://commercemarketplace.adobe.com/customer/accessKeys/) (no se sube: está en `.gitignore`).
2. `composer install`
3. Módulo nuevo: créalo en `app/code/Vendor/Module` o instálalo con `composer require`, habilítalo con
   `bin/magento module:enable Vendor_Module` y **sube el `app/etc/config.php` resultante**.
4. Parche del core o de una extensión: genéralo con rutas `vendor/...` (`git diff` o el formato de Adobe Quality
   Patches), guárdalo como `m2-hotfixes/NN-descripcion.patch` y pruébalo en local con `git apply --check`.
   Si un parche no aplica, el deploy se detiene; si ya viene incluido en la versión de Magento, se omite (quítalo).
5. Extensión con aviso de seguridad que bloquea Composer: la excepción se acuerda con infraestructura
   (se declara en `config.policy.advisories.ignore-id` de `composer.json` y en la infraestructura).
