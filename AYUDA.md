# Ayuda rápida

## Primera ejecución

1. Sitúa `autoinstaller.sh` en un directorio persistente dedicado a esta instancia.
2. Ejecuta `sudo ./autoinstaller.sh`.
3. El script abrirá una plantilla de un .env con nano. Completa con tus parametros el `.env` en `nano`, guarda y ciérralo.
4. Espera al build y las comprobaciones de salud. Suele tardar del orden de 10 a 15 minutos.
5. En Cloudflare Zero Trust, configura el hostname público del túnel para que apunte al destino local que indica el instalador.

## Variables principales de `.env`

| Variable | Para qué sirve |
|---|---|
| `PROJECT_NAME` | Nombre único para contenedores, redes y proyecto Compose. |
| `DATA_DIR` | Ruta persistente de BD, configuración, ficheros y logs. No la cambies al actualizar. |
| `DEPLOY_MODE` | `clean` para preparar una instancia nueva; `update` para conservarla y aplicar cambios. |
| `DEPLOY_TIMEOUT` | Tiempo máximo de espera de la comprobación de salud, en segundos. |
| `UPDATE_IMAGES` | Decide si se reconstruyen/actualizan las imágenes o se reutiliza la local compatible. |
| `WEB_SERVER` | `caddy`, `nginx` o `apache`. |
| `DB_ENGINE` / `DB_VERSION` | Motor y versión de MariaDB o MySQL. No cambies el motor sobre datos existentes. |
| `PHP_VERSION` / `GLPI_VERSION` | Versiones de PHP-FPM y GLPI. El instalador valida restricciones de compatibilidad conocidas. |
| `PINNED_INPUTS` | Exige digests y hashes para fijar las entradas del build. |
| `TUNNEL_TOKEN` / `GLPI_URL` | Token del túnel Cloudflare y URL HTTPS pública. |
| `GLPI_ADMIN_USER` / `GLPI_ADMIN_PASSWORD` | Cuenta inicial del administrador. Usa una contraseña larga y única. |
| `EGRESS_ALLOW` | Rangos IPv4/CIDR de LAN a los que GLPI puede salir; vacío bloquea rangos privados. |
| `BACKUP_DIR` / `KEEP` | Ubicación y retención de backups. |
| `BACKUP_PASSPHRASE_FILE` | Ruta opcional a un archivo protegido para cifrar backups. |

El `.env` generado incluye comentarios ampliados de todas las opciones, formatos y valores predeterminados.

## Comandos

- `sudo ./autoinstaller.sh`: abrir/revisar `.env` y desplegar.
- `sudo ./autoinstaller.sh --no-edit`: desplegar con el `.env` actual sin abrir `nano`.
- `sudo ./autoinstaller.sh --status`: consultar el estado y la salud del stack.
- `sudo ./autoinstaller.sh --backup-only`: crear copia consistente.
- `sudo ./autoinstaller.sh --backup-only --live`: copia en caliente cuando el motor lo admite.
- `sudo ./autoinstaller.sh --install-timer`: programar backups diarios en systemd; no disponible en TrueNAS.
- `sudo ./restore.sh latest`: restauración guiada de la copia más reciente.
- `sudo ./autoinstaller.sh --force-regen`: regenerar los ficheros del stack.

## Reglas para actualizar

- Mantén el mismo directorio del instalador, `PROJECT_NAME`, `DATA_DIR`, credenciales de BD y motor.
- Antes de cambiar GLPI, PHP o base de datos, comprueba la compatibilidad y conserva una copia fuera del almacenamiento principal.
- No uses `DEPLOY_MODE=clean` para una actualización normal.
- Usa un token propio por instancia y una URL/hostname que controles.

## Archivos generados

El instalador escribe Compose, Dockerfile, configuración web, inicialización de BD y scripts de backup/restore junto a sí mismo. Conserva ese directorio y mantén `.env` privado.
