# GLPI Autoinstaller

Despliega y mantiene instancias de [GLPI](https://glpi-project.org/) en Docker Compose o Podman Compose. El instalador prepara los ficheros del stack, solicita la configuración en `.env` y ejecuta el despliegue.

Herramienta comunitaria, no afiliada ni respaldada oficialmente por GLPI Project ni Cloudflare.

## Qué incluye

- Modos de instalación limpia y actualización con copia de seguridad previa.
- GLPI servido con Caddy, Nginx o Apache y PHP-FPM.
- MariaDB o MySQL, con comprobaciones de compatibilidad antes de actualizar.
- Túnel saliente de Cloudflare Tunnel, sin publicar puertos entrantes en el host.
- Copias de seguridad, restauración guiada y protección de la configuración local.
- Soporte para varias instancias, cada una con nombre y ruta de datos propios.

## Requisitos

- Linux con Bash y `nano` (por ejemplo, Ubuntu o TrueNAS SCALE).
- Docker Engine con Docker Compose, o Podman rootful con Compose compatible.
- Acceso a Internet para descargar imágenes y GLPI.
- Un túnel de Cloudflare y su hostname público.

## Inicio rápido

```bash
chmod 700 autoinstaller.sh
sudo ./autoinstaller.sh
```

En la primera ejecución se crea `.env` y se abre en `nano`. Revisa nombre de instancia, rutas persistentes, modo, versiones, URL, token del túnel y contraseña inicial del administrador. Guarda y cierra `nano` para continuar.

En ejecuciones posteriores, el instalador abre el `.env` existente para revisar sus opciones. Para ejecutar sin editor:

```bash
sudo ./autoinstaller.sh --no-edit
```

`.env` contiene credenciales y no debe subirse a Git. El `.gitignore` lo excluye.

## Instalación limpia y actualización

- `DEPLOY_MODE=clean` prepara una instancia nueva. Si encuentra datos previos en la ruta configurada, los archiva antes de continuar. Tras desplegar, cambia automáticamente a `update`.
- `DEPLOY_MODE=update` conserva los datos, valida compatibilidad y crea un backup antes de aplicar cambios. Mantén las credenciales de BD y `DATA_DIR` sin cambios.
- `UPDATE_IMAGES=true` reconstruye/actualiza imágenes; `false` permite reutilizar la imagen local compatible.

Los comentarios que el instalador inserta en `.env` explican cada opción, valores y formatos.

## Operaciones habituales

```bash
sudo ./autoinstaller.sh --status
sudo ./autoinstaller.sh --backup-only
sudo ./autoinstaller.sh --backup-only --live
```

El instalador genera `backup.sh` y `restore.sh` junto con los archivos del stack. En sistemas con systemd puede instalar un temporizador de backup con `--install-timer`; TrueNAS requiere programar la tarea desde su interfaz.

## Seguridad y datos

- Guarda los datos persistentes en `DATA_DIR`; conserva el directorio del instalador para administrar futuras actualizaciones.
- Usa un disco o dataset distinto para backups si necesitas protección frente a fallos del almacenamiento principal.
- No publiques `.env`, tokens de Cloudflare, contraseñas, backups ni claves privadas.
- El túnel es saliente; el hostname público y las políticas de Cloudflare siguen siendo responsabilidad de quien despliega.

## Licencia

Este proyecto se distribuye bajo GNU GPL versión 3. Consulta [LICENSE](LICENSE). GLPI, las imágenes, herramientas y dependencias descargadas conservan sus propias licencias.
