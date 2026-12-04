#!/usr/bin/env bash
# Copyright (C) 2026 javierul
# SPDX-License-Identifier: GPL-3.0-only
# Autoinstalador multi-sabor y multi-instancia para GLPI + PHP-FPM + [Caddy|Nginx|Apache] + cloudflared + [MariaDB|MySQL]
# Soporta Docker y Podman (rootful), cache de build con huella de configuracion, proteccion anti-downgrade de GLPI y BD,
# backup verificado (cifrado opcional) previo a cambios, restauracion guiada, auditoria de cuentas de fabrica en cada
# arranque, aislamiento de socket PHP-FPM y subcomandos rapidos.
#
# Uso:
#   sudo ./autoinstaller.sh                  # Despliegue o actualizacion completa (abre .env en nano)
#   sudo ./autoinstaller.sh --no-edit        # Despliega/actualiza usando .env existente sin abrir nano
#   sudo ./autoinstaller.sh --backup-only [--live]  # Ejecuta backup (--consistent por defecto; backup.sh directo usa --live)
#   sudo ./autoinstaller.sh --status         # Estado de contenedores, redes, salud activa y ultimo backup (sin tocar .env)
#   sudo ./autoinstaller.sh --install-timer  # Instala un timer systemd diario de backup (no disponible en TrueNAS)
#   sudo ./autoinstaller.sh --force-regen    # Fuerza regeneracion de ficheros aunque no hayan cambiado
#   sudo ./restore.sh latest|<AAAAMMDD-HHMMSS> [--yes] [--force]   # Restaura BD + ficheros desde un backup (script generado)
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BASE_DIR="${BASE_DIR:-$SCRIPT_DIR}"
ENV_FILE="$BASE_DIR/.env"

ACTION="deploy"
BACKUP_MODE="consistent"
NO_EDIT=0
FORCE_REGEN=0

for arg in "$@"; do
  case "$arg" in
    --backup-only) ACTION="backup" ;;
    --live)        BACKUP_MODE="live" ;;
    --consistent)  BACKUP_MODE="consistent" ;;
    --status)      ACTION="status" ;;
    --install-timer) ACTION="timer" ;;
    --no-edit)     NO_EDIT=1 ;;
    --force-regen) FORCE_REGEN=1 ;;
    -h|--help)
      awk 'NR>1 && /^#/ {sub(/^# ?/, ""); print; next} NR>1 {exit}' "$0"
      exit 0
      ;;
    *)
      echo "ERROR: opcion desconocida '$arg'. Usa --help para ver opciones." >&2
      exit 1
      ;;
  esac
done

TMP_FILES=()
TMP_LAST=""
cleanup_tmp() {
  local f
  for f in "${TMP_FILES[@]:-}"; do
    [ -n "$f" ] && rm -f "$f" 2>/dev/null || true
  done
}
trap cleanup_tmp EXIT
trap 'echo "ERROR en linea $LINENO: $BASH_COMMAND (codigo $?)" >&2' ERR

# Asigna TMP_LAST en el shell principal (nunca llamar dentro de $(...))
make_tmp() {
  TMP_LAST="$(mktemp "$BASE_DIR/.tmp.XXXXXX")"
  TMP_FILES+=("$TMP_LAST")
}

DEFAULT_PROJECT_NAME="$(basename "$BASE_DIR" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9_-' '_')"
DEFAULT_PROJECT_NAME="${DEFAULT_PROJECT_NAME#_}"
DEFAULT_PROJECT_NAME="${DEFAULT_PROJECT_NAME%_}"
[ -n "$DEFAULT_PROJECT_NAME" ] || DEFAULT_PROJECT_NAME="glpi"

IS_TRUENAS=0
if command -v midclt >/dev/null 2>&1 || grep -qi truenas /etc/version 2>/dev/null; then IS_TRUENAS=1; fi

# Ruta de datos sugerida: conserva /mnt/Tank/... si ya existe (compatibilidad), en TrueNAS usa el primer pool
# disponible y en Debian/Ubuntu usa /srv/glpi/<proyecto> (nunca crea /mnt/Tank en el disco raiz).
default_data_dir() {
  local name="$1" pool="Tank"
  if [ -d "/mnt/Tank/Docker/data/$name" ]; then
    printf '/mnt/Tank/Docker/data/%s\n' "$name"
    return 0
  fi
  if [ "$IS_TRUENAS" -eq 1 ]; then
    if [ ! -d /mnt/Tank ]; then
      pool="$(find /mnt -mindepth 1 -maxdepth 1 -type d ! -name '.*' ! -name 'ix-*' -printf '%f\n' 2>/dev/null | sort | head -n 1 || true)"
      [ -n "$pool" ] || pool="Tank"
    fi
    printf '/mnt/%s/Docker/data/%s\n' "$pool" "$name"
  else
    printf '/srv/glpi/%s\n' "$name"
  fi
}
DEFAULT_DATA_DIR="$(default_data_dir "$DEFAULT_PROJECT_NAME")"

msg()  { printf "\n\033[1;34m==>\033[0m %s\n" "$*"; }
warn() { printf "\033[1;33mAVISO:\033[0m %s\n" "$*" >&2; }
fail() { echo -e "\033[1;31mERROR:\033[0m $*" >&2; exit 1; }
rand() { openssl rand -hex "${1:-24}"; }
nonempty_dir() { [ -d "$1" ] && find "$1" -mindepth 1 -maxdepth 1 -print -quit | grep -q .; }

ENGINE_BIN=""
COMPOSE_CMD=()
IS_PODMAN=0

detect_container_runtime() {
  local pref="${CONTAINER_RUNTIME:-auto}"
  case "$pref" in
    auto)
      if command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
        ENGINE_BIN="docker"
        COMPOSE_CMD=(docker compose)
        IS_PODMAN=0
      elif command -v podman >/dev/null 2>&1 && podman compose version >/dev/null 2>&1; then
        ENGINE_BIN="podman"
        COMPOSE_CMD=(podman compose)
        IS_PODMAN=1
      else
        fail "No se encontro 'docker compose' ni 'podman compose' disponibles"
      fi
      ;;
    docker)
      command -v docker >/dev/null 2>&1 || fail "docker no esta instalado"
      docker compose version >/dev/null 2>&1 || fail "falta el plugin 'docker compose'"
      ENGINE_BIN="docker"
      COMPOSE_CMD=(docker compose)
      IS_PODMAN=0
      ;;
    podman)
      command -v podman >/dev/null 2>&1 || fail "podman no esta instalado"
      podman compose version >/dev/null 2>&1 || fail "falta 'podman compose'"
      ENGINE_BIN="podman"
      COMPOSE_CMD=(podman compose)
      IS_PODMAN=1
      ;;
    *)
      fail "CONTAINER_RUNTIME no valido ('$pref'): usa auto, docker o podman"
      ;;
  esac
}

validate_ipv4_cidr() {
  local entry="$1" ip prefix o1 o2 o3 o4
  [[ "$entry" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})(/([0-9]{1,2}))?$ ]] || return 1
  o1="${BASH_REMATCH[1]}"
  o2="${BASH_REMATCH[2]}"
  o3="${BASH_REMATCH[3]}"
  o4="${BASH_REMATCH[4]}"
  prefix="${BASH_REMATCH[6]:-}"
  for ip in "$o1" "$o2" "$o3" "$o4"; do
    [ "$ip" -le 255 ] 2>/dev/null || return 1
  done
  if [ -n "$prefix" ]; then
    [ "$prefix" -le 32 ] 2>/dev/null || return 1
  fi
  return 0
}

validate_ipv4() {
  [[ "$1" != */* ]] && validate_ipv4_cidr "$1"
}

REGEN_NEEDED=0
SNAPSHOT_TAKEN=0
SNAPSHOT_DIR=""
RAW_ENV_BACKUP=""

backup_raw_env_once() {
  if [ -z "$RAW_ENV_BACKUP" ] && [ -f "$ENV_FILE" ]; then
    make_tmp
    RAW_ENV_BACKUP="$TMP_LAST"
    cp -a "$ENV_FILE" "$RAW_ENV_BACKUP"
    chmod 0600 "$RAW_ENV_BACKUP"
  fi
}

take_snapshot_once() {
  if [ "$SNAPSHOT_TAKEN" -eq 0 ]; then
    SNAPSHOT_TAKEN=1
    SNAPSHOT_DIR="$BASE_DIR/.installer-backups/$(date +%Y%m%d-%H%M%S)"
    mkdir -p "$SNAPSHOT_DIR"
    chmod 0700 "$SNAPSHOT_DIR"
    if [ -n "$RAW_ENV_BACKUP" ] && [ -f "$RAW_ENV_BACKUP" ]; then
      cp -a "$RAW_ENV_BACKUP" "$SNAPSHOT_DIR/.env"
      chmod 0600 "$SNAPSHOT_DIR/.env"
    elif [ -f "$ENV_FILE" ]; then
      cp -a "$ENV_FILE" "$SNAPSHOT_DIR/.env"
      chmod 0600 "$SNAPSHOT_DIR/.env"
    fi
    for f in .dockerignore Dockerfile Caddyfile nginx.conf httpd-glpi.conf supervisord.conf entrypoint.sh cloudflared-updater.sh docker-compose.yml backup.sh restore.sh db-init/01-timezones.sh; do
      if [ -f "$BASE_DIR/$f" ]; then
        mkdir -p "$SNAPSHOT_DIR/$(dirname "$f")"
        cp -a "$BASE_DIR/$f" "$SNAPSHOT_DIR/$f"
      fi
    done
    ls -1dt "$BASE_DIR/.installer-backups"/* 2>/dev/null | tail -n +11 | xargs -r rm -rf --
  fi
}

write_if_changed() {
  local target="$1"
  local mode="$2"
  local tmp
  make_tmp
  tmp="$TMP_LAST"
  cat > "$tmp"
  if [ "$FORCE_REGEN" -eq 1 ] || [ ! -f "$target" ] || ! cmp -s "$tmp" "$target"; then
    take_snapshot_once
    mkdir -p "$(dirname "$target")"
    mv -f "$tmp" "$target"
    chmod "$mode" "$target"
    chown root:root "$target" 2>/dev/null || true
    REGEN_NEEDED=1
  else
    rm -f "$tmp"
    chmod "$mode" "$target"
  fi
}

_split_ver() {
  local raw="${1%%@*}"
  local base pre
  if [[ "$raw" =~ ^([0-9]+(\.[0-9]+)*)-(.+)$ ]]; then
    base="${BASH_REMATCH[1]}"
    pre="${BASH_REMATCH[3]}"
  else
    base="$raw"
    pre=""
  fi
  printf '%s|%s\n' "$base" "$pre"
}

_is_pre_tag() {
  local p
  p="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"
  [[ "$p" =~ ^(alpha|beta|rc|dev|preview|pre|snapshot|nightly)([0-9._-].*)?$ ]]
}

version_lt() {
  local b1 p1 b2 p2 s1 s2 pre1=0 pre2=0
  IFS='|' read -r b1 p1 <<< "$(_split_ver "$1")"
  IFS='|' read -r b2 p2 <<< "$(_split_ver "$2")"
  if [ "$b1" != "$b2" ]; then
    [ "$(printf '%s\n%s\n' "$b1" "$b2" | sort -V | head -n 1)" = "$b1" ]
    return $?
  fi
  [ -n "$p1" ] && _is_pre_tag "$p1" && pre1=1
  [ -n "$p2" ] && _is_pre_tag "$p2" && pre2=1
  if [ "$pre1" -eq 1 ] && [ "$pre2" -eq 0 ]; then
    return 0
  fi
  if [ "$pre1" -eq 0 ] && [ "$pre2" -eq 1 ]; then
    return 1
  fi
  if [ "$pre1" -eq 1 ] && [ "$pre2" -eq 1 ]; then
    s1="${p1//-/.}"
    s2="${p2//-/.}"
    [ "$s1" != "$s2" ] && [ "$(printf '%s\n%s\n' "$s1" "$s2" | sort -V | head -n 1)" = "$s1" ]
    return $?
  fi
  return 1
}

# Compara serie mayor.menor para evitar falsas alarmas de downgrade entre parche y serie (ej. 11.8.2 -> 11.8)
db_series() {
  local v="${1%%@*}"
  v="${v%%-*}"
  if [[ "$v" =~ ^([0-9]+\.[0-9]+) ]]; then
    printf '%s\n' "${BASH_REMATCH[1]}"
  else
    printf '%s\n' "$v"
  fi
}

# Devuelve 0 si la cadena tiene formato de version puntual con 3 componentes numericos (ej. 11.8.2 o 11.8.2-noble)
is_patch_version() {
  local v="${1%%@*}"
  v="${v%%-*}"
  [[ "$v" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
}

compute_build_fingerprint() {
  local files=(
    "$BASE_DIR/.dockerignore"
    "$BASE_DIR/Dockerfile"
    "$BASE_DIR/Caddyfile"
    "$BASE_DIR/nginx.conf"
    "$BASE_DIR/httpd-glpi.conf"
    "$BASE_DIR/supervisord.conf"
    "$BASE_DIR/entrypoint.sh"
    "$BASE_DIR/cloudflared-updater.sh"
  )
  {
    printf 'WEB_SERVER=%s\nPHP_VERSION=%s\nGLPI_VERSION=%s\nCLOUDFLARED_VERSION=%s\nGLPI_SHA256=%s\nCLOUDFLARED_SHA256=%s\n' \
      "$WEB_SERVER" "$PHP_VERSION" "$GLPI_VERSION" "$CLOUDFLARED_VERSION" "${GLPI_SHA256:-}" "${CLOUDFLARED_SHA256:-}"
    printf 'PHP_BASE_IMAGE=%s\nDB_IMAGE=%s\n' "$PHP_BASE_IMAGE" "$DB_IMAGE"
    local f
    for f in "${files[@]}"; do
      if [ -f "$f" ]; then
        sha256sum "$f"
      fi
    done
  } | sha256sum | cut -c1-12
}

prune_old_app_images() {
  local keep_tag="$1"
  local old_tag lbl
  # 1) Poda exacta por etiqueta de proyecto (compatible con Docker y Podman)
  while IFS= read -r old_tag; do
    [ -n "$old_tag" ] || continue
    [ "$old_tag" = "$keep_tag" ] && continue
    [ "$old_tag" = "localhost/$keep_tag" ] && continue
    [ "$old_tag" = "<none>:<none>" ] && continue
    "$ENGINE_BIN" image rm "$old_tag" >/dev/null 2>&1 || true
  done < <("$ENGINE_BIN" images --filter "label=org.glpi.autoinstaller.project=${PROJECT_NAME}" --format '{{.Repository}}:{{.Tag}}' 2>/dev/null || true)

  # 2) Respaldo para imagenes anteriores a la etiqueta: el patron exige version GLPI, PHP y huella tras el servidor web
  #    (evita colisiones entre proyectos como "glpi" y "glpi-nginx") y se descarta si la etiqueta pertenece a otro proyecto.
  while IFS= read -r old_tag; do
    [ -n "$old_tag" ] || continue
    [ "$old_tag" = "$keep_tag" ] && continue
    [ "$old_tag" = "localhost/$keep_tag" ] && continue
    [ "$old_tag" = "<none>:<none>" ] && continue
    if [[ "$old_tag" =~ ^(localhost/)?glpi-stack:${PROJECT_NAME}-(caddy|nginx|apache)-[0-9]+\.[0-9]+\.[0-9]+[A-Za-z0-9.-]*-php[0-9]+\.[0-9]+-[0-9a-f]{12}$ ]]; then
      lbl="$("$ENGINE_BIN" image inspect -f '{{index .Config.Labels "org.glpi.autoinstaller.project"}}' "$old_tag" 2>/dev/null || true)"
      if [ -n "$lbl" ] && [ "$lbl" != "$PROJECT_NAME" ]; then
        continue
      fi
      "$ENGINE_BIN" image rm "$old_tag" >/dev/null 2>&1 || true
    fi
  done < <("$ENGINE_BIN" images --format '{{.Repository}}:{{.Tag}}' 2>/dev/null || true)

  # 3) Imagenes huerfanas (sin etiqueta) de este proyecto: aparecen cuando una reconstruccion reutiliza la misma etiqueta
  "$ENGINE_BIN" image prune -f --filter "label=org.glpi.autoinstaller.project=${PROJECT_NAME}" >/dev/null 2>&1 || true
}

write_env_help() {
  cat <<'HELP'
# Opciones del autoinstalador GLPI (Docker / Podman rootful - Multi-sabor y Multi-instancia).
# Ayuda-version: 19
# Edita los valores debajo de estos comentarios.
#
# CONTAINER_RUNTIME: auto (predeterminado), docker o podman (requiere Podman rootful para NET_ADMIN/iptables).
# PROJECT_NAME: identificador unico del stack (minusculas, numeros, _ o -).
#               Define nombre de proyecto, contenedores (<PROJECT_NAME>_app / <PROJECT_NAME>_db),
#               redes (<PROJECT_NAME>_internal / <PROJECT_NAME>_egress) y tag de imagen.
# DATA_DIR: ruta absoluta de los datos persistentes de ESTA instancia. No cambiar al actualizar.
# BACKUP_DIR: ruta opcional para copias de seguridad (predeterminado: <DATA_DIR>/backups).
#             Recomendado: otro disco/dataset (o una ruta que copies fuera del equipo); en el mismo dataset no protege
#             frente a fallos de disco ni a borrados accidentales de DATA_DIR.
# KEEP: dias de retencion de copias de seguridad (predeterminado: 14).
# TZ: zona horaria PHP/BD, por ejemplo Europe/Madrid.
# DEPLOY_MODE: update conserva datos y hace backup previo; clean archiva datos existentes
#              y prepara una instancia nueva (pasa automaticamente a update tras desplegar).
# DEPLOY_TIMEOUT: segundos maximos esperando a que GLPI y el tunel arranquen (ej. 1200 para migraciones grandes).
# UPDATE_IMAGES: true = reconstruye/actualiza imagenes antes de reiniciar el stack (reduce downtime); descarga bases
#                nuevas y refresca paquetes/cloudflared/GLPI como maximo una vez al dia.
#                false = reutiliza la imagen local si la huella de configuracion y versiones no ha cambiado.
# WEB_SERVER: caddy | nginx | apache (todos escuchan en 127.0.0.1:8080 hacia /run/php/php-fpm.sock).
# DB_ENGINE: mariadb | mysql (no cambiar sobre un mismo directorio de BD existente).
# DB_VERSION: etiqueta de imagen de la BD (ej. 11.8 para MariaDB o 8.4 / 9.1 para MySQL).
# DB_IMAGE_DIGEST: hash SHA-256 de 64 hex para fijar esa imagen de BD (vacio = etiqueta versionada).
# PHP_BASE_IMAGE: auto deriva docker.io/library/php:<PHP_VERSION>-fpm-alpine; admite tag@sha256:digest.
# PINNED_INPUTS: false = modo normal; true exige digests PHP/BD, GLPI_SHA256 y cloudflared versionado+SHA256,
#                con CLOUDFLARED_AUTOUPDATE=false. Fija entradas, pero apk puede traer paquetes nuevos al reconstruir.
# GLPI_VERSION / PHP_VERSION: versiones de GLPI (ej. 12.0.2) y PHP-FPM (ej. 8.5).
# GLPI_SHA256: sha256 del tarball glpi-<GLPI_VERSION>.tgz; obligatorio con PINNED_INPUTS=true.
# CLOUDFLARED_VERSION: latest o etiqueta publicada; con PINNED_INPUTS=true debe ser una etiqueta fija.
# CLOUDFLARED_SHA256: sha256 del binario cloudflared-linux-<arch>; obligatorio con PINNED_INPUTS=true y
#                     CLOUDFLARED_AUTOUPDATE=false y una version fija de CLOUDFLARED_VERSION).
# CLOUDFLARED_AUTOUPDATE: true = actualiza cloudflared cada 12 h sin recrear contenedor (con rollback);
#                         false = mantiene version fija (recomendado si fijas CLOUDFLARED_VERSION / SHA256).
# MYSQL_ROOT_PASSWORD / MYSQL_PASSWORD / MYSQL_DATABASE / MYSQL_USER: credenciales y BD.
#             En update no cambies claves, usuario ni nombre de BD.
# TUNNEL_TOKEN: token del tunel Cloudflare Zero Trust (distinto por cada instancia).
# GLPI_URL: URL HTTPS publica configurada como hostname del tunel (se sincroniza en cada arranque).
# GLPI_LANG: idioma inicial de GLPI (ej. es_ES).
# GLPI_ADMIN_USER / GLPI_ADMIN_PASSWORD: cuenta administradora inicial (clave >= 12 caracteres; obligatoria con
#             DEPLOY_MODE=clean). Se aplica en la instalacion inicial y, en cada arranque, si se detectan cuentas de
#             fabrica (glpi, post-only, tech, normal) activas con su clave conocida y no hay otro Super-Admin.
#             Tras instalar puedes vaciar GLPI_ADMIN_PASSWORD en el .env (solo hara falta en ese caso extremo).
# EGRESS_ALLOW: IPv4/CIDR de LAN permitidos separados por comas sin espacios (ej. 192.168.1.10/32).
#               Vacio = GLPI solo sale a Internet y bloquea rangos privados/CGNAT/link-local.
# GLPI_DB_SKIP_CHECKS: false = detiene si hay diferencias de esquema; true = pasa --skip-db-checks.
# DNS_SERVERS: auto (predeterminado: Docker usa 1.1.1.1,8.8.8.8; Podman usa el DNS de su red), none (DNS del runtime)
#              o una lista IPv4 separada por comas. Los DNS privados exigen incluirlos en EGRESS_ALLOW.
# BACKUP_PASSPHRASE_FILE: ruta absoluta a un fichero (propietario root, permisos 0600) con una frase de paso.
#              Si se define, los backups se cifran (AES-256) y restore.sh los descifra. Vacio = sin cifrar.
HELP
}

prepare_existing_env() {
  local tmp kv key
  backup_raw_env_once
  if grep -q $'\r' "$ENV_FILE"; then
    msg "Normalizando finales de linea CRLF del .env."
    make_tmp; tmp="$TMP_LAST"
    tr -d '\r' < "$ENV_FILE" > "$tmp"
    chmod 0600 "$tmp"
    mv -f "$tmp" "$ENV_FILE"
  fi
  if grep -qE '^(GLPI_TRUSTED_REVERSE_PROXIES|GLPI_REVERSE_PROXY_HEADERS|CLEAN_LEGACY_HOST_IPTABLES)=' "$ENV_FILE"; then
    msg "Retirando opciones obsoletas del .env (proxy/iptables legacy)."
    make_tmp; tmp="$TMP_LAST"
    awk '!/^(GLPI_TRUSTED_REVERSE_PROXIES|GLPI_REVERSE_PROXY_HEADERS|CLEAN_LEGACY_HOST_IPTABLES)=/' "$ENV_FILE" > "$tmp"
    chmod 0600 "$tmp"
    mv -f "$tmp" "$ENV_FILE"
  fi
  if grep -q '^MARIADB_VERSION=' "$ENV_FILE"; then
    make_tmp; tmp="$TMP_LAST"
    if grep -q '^DB_VERSION=' "$ENV_FILE"; then
      msg "Eliminando MARIADB_VERSION duplicada en $ENV_FILE (ya existe DB_VERSION)."
      awk '!/^MARIADB_VERSION=/' "$ENV_FILE" > "$tmp"
    else
      msg "Migrando MARIADB_VERSION a DB_VERSION en $ENV_FILE."
      awk '/^MARIADB_VERSION=/{sub(/^MARIADB_VERSION=/, "DB_VERSION="); print; next} {print}' "$ENV_FILE" > "$tmp"
    fi
    chmod 0600 "$tmp"
    mv -f "$tmp" "$ENV_FILE"
  fi
  if ! grep -q '^# Opciones del autoinstalador GLPI (Docker / Podman rootful' "$ENV_FILE" || ! grep -q '^# Ayuda-version: 19$' "$ENV_FILE"; then
    make_tmp; tmp="$TMP_LAST"
    write_env_help > "$tmp"
    awk 'BEGIN{body=0} body{print; next} /^[[:space:]]*#/ || /^[[:space:]]*$/{next} {body=1; print}' "$ENV_FILE" >> "$tmp"
    chmod 0600 "$tmp"
    mv -f "$tmp" "$ENV_FILE"
  fi
  for kv in \
    "CONTAINER_RUNTIME=auto" \
    "PROJECT_NAME=$DEFAULT_PROJECT_NAME" \
    "DATA_DIR=$DEFAULT_DATA_DIR" \
    "BACKUP_DIR=" \
    "KEEP=14" \
    "DEPLOY_TIMEOUT=1200" \
    "UPDATE_IMAGES=true" \
    "WEB_SERVER=caddy" \
    "DB_ENGINE=mariadb" \
    "DB_VERSION=11.8" \
    "DB_IMAGE_DIGEST=" \
    "PHP_BASE_IMAGE=auto" \
    "PINNED_INPUTS=false" \
    "GLPI_SHA256=" \
    "CLOUDFLARED_SHA256=" \
    "CLOUDFLARED_AUTOUPDATE=true" \
    "EGRESS_ALLOW=" \
    "GLPI_DB_SKIP_CHECKS=false" \
    "DNS_SERVERS=auto" \
    "BACKUP_PASSPHRASE_FILE="; do
    key="${kv%%=*}"
    if ! grep -q "^${key}=" "$ENV_FILE"; then
      printf '\n%s\n' "$kv" >> "$ENV_FILE"
    fi
  done
  if [ -n "$RAW_ENV_BACKUP" ] && ! cmp -s "$RAW_ENV_BACKUP" "$ENV_FILE"; then
    take_snapshot_once
  fi
}

load_env_readonly() {
  local tmp line key val
  make_tmp
  tmp="$TMP_LAST"
  : > "$tmp"
  while IFS= read -r line || [ -n "$line" ]; do
    [[ -z "$line" || "$line" =~ ^[[:space:]]*# ]] && continue
    [[ "$line" == *=* ]] || continue
    key="${line%%=*}"
    val="${line#*=}"
    case "$key" in
      GLPI_TRUSTED_REVERSE_PROXIES|GLPI_REVERSE_PROXY_HEADERS|CLEAN_LEGACY_HOST_IPTABLES) continue ;;
      MARIADB_VERSION)
        grep -q '^DB_VERSION=' "$ENV_FILE" && continue
        key="DB_VERSION"
        ;;
    esac
    [[ "$key" =~ ^[A-Z0-9_]+$ ]] || continue
    [[ "$val" =~ ^[A-Za-z0-9._@:/+=%^*!,-]*$ ]] || continue
    printf '%s=%s\n' "$key" "$val" >> "$tmp"
  done < "$ENV_FILE"
  set -a
  . "$tmp"
  set +a
}

load_and_validate_env() {
  allowed='^(CONTAINER_RUNTIME|PROJECT_NAME|DATA_DIR|BACKUP_DIR|KEEP|TZ|DEPLOY_MODE|DEPLOY_TIMEOUT|UPDATE_IMAGES|WEB_SERVER|DB_ENGINE|DB_VERSION|DB_IMAGE_DIGEST|GLPI_VERSION|GLPI_SHA256|PHP_VERSION|PHP_BASE_IMAGE|PINNED_INPUTS|CLOUDFLARED_VERSION|CLOUDFLARED_SHA256|CLOUDFLARED_AUTOUPDATE|MYSQL_ROOT_PASSWORD|MYSQL_DATABASE|MYSQL_USER|MYSQL_PASSWORD|TUNNEL_TOKEN|GLPI_URL|GLPI_LANG|GLPI_ADMIN_USER|GLPI_ADMIN_PASSWORD|EGRESS_ALLOW|GLPI_DB_SKIP_CHECKS|DNS_SERVERS|BACKUP_PASSPHRASE_FILE)='
  while IFS= read -r line || [ -n "$line" ]; do
    [[ -z "$line" || "$line" =~ ^[[:space:]]*# ]] && continue
    [[ "$line" =~ $allowed ]] || fail "Linea no valida en .env: ${line%%=*}"
    value=${line#*=}
    [[ "$value" =~ ^[A-Za-z0-9._@:/+=%^*!,-]*$ ]] || fail "Caracter no permitido en .env (${line%%=*}); usa valores sin comillas ni espacios"
  done < "$ENV_FILE"
  set -a
  . "$ENV_FILE"
  set +a
}

write_backup_script() {
  write_if_changed "$BASE_DIR/backup.sh" 0700 <<'__BACKUP__'
#!/usr/bin/env bash
# Backup verificado de BD + config (incluye glpicrypt.key) + ficheros + plugins.
# Uso: sudo ./backup.sh [--live | --consistent] [--no-restart]
#   --live:       realiza el backup en caliente sin detener el contenedor glpi (predeterminado / cron).
#   --consistent: detiene temporalmente el contenedor glpi durante la copia para garantizar
#                 atomicidad exacta entre dump SQL y archivos adjuntos, y verifica su rearranque.
#   --no-restart: con --consistent, omite el rearranque automatico SOLO si el backup finalizo con exito (util en updates).
# Cifrado opcional: define BACKUP_PASSPHRASE_FILE en .env (AES-256-CBC + PBKDF2); los ficheros resultantes acaban en .enc
# y se verifican descifrandolos antes de dar el backup por bueno. restore.sh los descifra con la misma frase.
# Codigos de salida: 0 = OK, 1 = error en backup, 3 = backup OK pero fallo el rearranque/salud de glpi.
set -Eeuo pipefail
cd "$(dirname "$0")"

# Un solo proceso a la vez (instalador, backup y restauracion comparten el cerrojo; el instalador lo hereda).
if [ -z "${INSTALLER_LOCK_HELD:-}" ] && command -v flock >/dev/null 2>&1; then
  exec 9>./.installer.lock
  flock -n 9 || { echo "ERROR: hay otra operacion (instalador, backup o restauracion) en curso" >&2; exit 1; }
fi

set -a; . ./.env; set +a
PROJECT_NAME="${PROJECT_NAME:?falta PROJECT_NAME en .env}"
DATA_DIR="${DATA_DIR:?falta DATA_DIR en .env}"
DEST="${BACKUP_DIR:-${DATA_DIR}/backups}"
KEEP="${KEEP:-14}"
TS="$(date +%Y%m%d-%H%M%S)"
CONSISTENT=0
NO_RESTART=0
PASSFILE="${BACKUP_PASSPHRASE_FILE:-}"

for arg in "$@"; do
  case "$arg" in
    --live)       CONSISTENT=0 ;;
    --consistent) CONSISTENT=1 ;;
    --no-restart) NO_RESTART=1 ;;
    *) echo "ERROR: opcion desconocida '$arg' en backup.sh (usa --consistent o --live [--no-restart])" >&2; exit 1 ;;
  esac
done

if [ -n "$PASSFILE" ]; then
  [ -f "$PASSFILE" ] && [ -r "$PASSFILE" ] && [ -s "$PASSFILE" ] || { echo "ERROR: BACKUP_PASSPHRASE_FILE ('$PASSFILE') no existe, no es legible o esta vacio" >&2; exit 1; }
  command -v openssl >/dev/null 2>&1 || { echo "ERROR: se requiere openssl para cifrar los backups" >&2; exit 1; }
fi

(
  umask 077
  mkdir -p "$DEST"
)

# Marca de tiempo unica: nunca se reutiliza el nombre de un backup existente (ni cifrado ni sin cifrar)
while compgen -G "$DEST/*-$TS.*" >/dev/null 2>&1; do
  sleep 1
  TS="$(date +%Y%m%d-%H%M%S)"
done

DB_TMP="$DEST/.db-$TS.sql.gz.part"
FILES_TMP="$DEST/.files-$TS.tar.gz.part"
APP_WAS_RUNNING=0
RESTART_ATTEMPTED=0
RESTART_FAILED=0
BACKUP_OK=0

if [ "${CONTAINER_RUNTIME:-auto}" = "podman" ]; then
  E_BIN="podman"
  C_CMD=(podman compose)
elif [ "${CONTAINER_RUNTIME:-auto}" = "docker" ]; then
  E_BIN="docker"
  C_CMD=(docker compose)
elif command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
  E_BIN="docker"
  C_CMD=(docker compose)
else
  E_BIN="podman"
  C_CMD=(podman compose)
fi

wait_app_healthy() {
  local i st has_hc
  has_hc="$("$E_BIN" inspect -f '{{if .State.Health}}yes{{end}}' "${PROJECT_NAME}_app" 2>/dev/null || true)"
  for i in $(seq 1 40); do
    st="$("$E_BIN" inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "${PROJECT_NAME}_app" 2>/dev/null || true)"
    if [ "$has_hc" = "yes" ]; then
      [ "$st" = "healthy" ] && return 0
    else
      if [ "$st" = "running" ] && "${C_CMD[@]}" --project-name "$PROJECT_NAME" --env-file ./.env exec -T glpi sh -c 'curl -fsS -o /dev/null http://127.0.0.1:8080/ && curl -fsS -o /dev/null http://127.0.0.1:20241/ready' >/dev/null 2>&1; then
        return 0
      fi
    fi
    sleep 3
  done
  return 1
}

restore_app_if_needed() {
  [ "$CONSISTENT" -eq 1 ] && [ "$APP_WAS_RUNNING" -eq 1 ] && [ "$RESTART_ATTEMPTED" -eq 0 ] || return 0
  # --no-restart solo aplica si el backup termino correctamente; ante cualquier fallo previo se restaura el servicio
  if [ "$NO_RESTART" -eq 1 ] && [ "$BACKUP_OK" -eq 1 ]; then
    return 0
  fi
  RESTART_ATTEMPTED=1
  if ! "${C_CMD[@]}" --project-name "$PROJECT_NAME" --env-file ./.env start glpi >/dev/null 2>&1; then
    RESTART_FAILED=1
    echo "AVISO: no se pudo arrancar automaticamente el contenedor 'glpi' tras el backup consistente." >&2
  elif ! wait_app_healthy; then
    RESTART_FAILED=1
    echo "AVISO: el contenedor 'glpi' no alcanzo estado sano tras arrancarlo tras el backup consistente." >&2
  fi
}

cleanup_backup_parts() {
  rm -f "$DB_TMP" "$FILES_TMP" "$DEST/db-$TS.sql.gz.enc.part" "$DEST/files-$TS.tar.gz.enc.part" 2>/dev/null || true
  restore_app_if_needed
}
trap cleanup_backup_parts EXIT

# Convierte un temporal ya verificado en el fichero final (cifrandolo y verificando el cifrado si hay frase de paso)
finalize_artifact() {
  local tmp="$1" final="$2"
  if [ -n "$PASSFILE" ]; then
    (
      umask 077
      openssl enc -aes-256-cbc -pbkdf2 -iter 200000 -salt -pass "file:$PASSFILE" -in "$tmp" -out "$final.enc.part"
    )
    if ! openssl enc -d -aes-256-cbc -pbkdf2 -iter 200000 -pass "file:$PASSFILE" -in "$final.enc.part" | gzip -t; then
      rm -f "$final.enc.part"
      echo "ERROR: la verificacion del cifrado fallo para $(basename "$final")" >&2
      exit 1
    fi
    mv -f "$final.enc.part" "$final.enc"
    chmod 0600 "$final.enc"
    rm -f "$tmp"
  else
    mv -f "$tmp" "$final"
    chmod 0600 "$final"
  fi
}

if [ "$CONSISTENT" -eq 1 ]; then
  if "$E_BIN" inspect -f '{{.State.Running}}' "${PROJECT_NAME}_app" 2>/dev/null | grep -q true; then
    APP_WAS_RUNNING=1
    "${C_CMD[@]}" --project-name "$PROJECT_NAME" --env-file ./.env stop glpi >/dev/null
  fi
fi

(
  umask 077
  "${C_CMD[@]}" --project-name "$PROJECT_NAME" --env-file ./.env exec -T db sh -c '
    CNF="$(mktemp /tmp/.mycnf.XXXXXX)"
    trap "rm -f \"$CNF\"" EXIT
    chmod 0600 "$CNF"
    printf "[client]\nuser=root\npassword=%s\n" "$MYSQL_ROOT_PASSWORD" > "$CNF"
    if command -v mariadb-dump >/dev/null 2>&1; then
      mariadb-dump --defaults-extra-file="$CNF" --single-transaction --routines --triggers --events --default-character-set=utf8mb4 "$MYSQL_DATABASE"
    else
      mysqldump --defaults-extra-file="$CNF" --single-transaction --routines --triggers --events --default-character-set=utf8mb4 "$MYSQL_DATABASE"
    fi
  ' | gzip > "$DB_TMP"
)

gzip -t "$DB_TMP" || { echo "ERROR: el volcado de BD esta corrupto" >&2; exit 1; }
# Un volcado truncado sigue siendo un gzip valido: se exige la marca final que escriben mysqldump/mariadb-dump
DUMP_TAIL="$(gzip -dc "$DB_TMP" | tail -c 4096)"
case "$DUMP_TAIL" in
  *"-- Dump completed"*) ;;
  *) echo "ERROR: el volcado de BD esta incompleto (falta la marca final 'Dump completed')" >&2; exit 1 ;;
esac

tar_items=(config files)
[ -d "$DATA_DIR/plugins" ] && tar_items+=(plugins)
tar_rc=0
(
  umask 077
  tar -czf "$FILES_TMP" -C "$DATA_DIR" --exclude=files/_cache --exclude=files/_tmp --exclude=files/_sessions "${tar_items[@]}"
) || tar_rc=$?
if [ "$tar_rc" -eq 1 ]; then
  if [ "$CONSISTENT" -eq 0 ]; then
    echo "AVISO: tar reporto cambios concurrentes durante backup --live (codigo 1); verificando archivo resultante..." >&2
  else
    echo "ERROR: tar reporto cambios inesperados (codigo 1) en modo --consistent" >&2
    exit 1
  fi
elif [ "$tar_rc" -ne 0 ]; then
  echo "ERROR: tar fallo con codigo $tar_rc" >&2
  exit "$tar_rc"
fi

tar -tzf "$FILES_TMP" >/dev/null || { echo "ERROR: el archivo tar de ficheros esta corrupto" >&2; exit 1; }
finalize_artifact "$FILES_TMP" "$DEST/files-$TS.tar.gz"
# La BD se publica la ultima: restore.sh la usa como marca de backup completo (ya existe el archivo de ficheros)
finalize_artifact "$DB_TMP" "$DEST/db-$TS.sql.gz"

BACKUP_OK=1
restore_app_if_needed

find "$DEST" -maxdepth 1 -type f \( -name 'db-*.gz' -o -name 'db-*.gz.enc' -o -name 'files-*.tar.gz' -o -name 'files-*.tar.gz.enc' \) -mtime +"$KEEP" -delete
echo "Backup verificado OK en $DEST ($TS)${PASSFILE:+ [cifrado]}"
if [ "$RESTART_FAILED" -eq 1 ]; then
  exit 3
fi
__BACKUP__
}

write_restore_script() {
  write_if_changed "$BASE_DIR/restore.sh" 0700 <<'__RESTORE__'
#!/usr/bin/env bash
# Restauracion guiada desde un backup generado por backup.sh (BD + config + files + plugins).
# Uso: sudo ./restore.sh <latest|AAAAMMDD-HHMMSS> [--yes] [--force] [--start]
#   latest:  el backup completo (BD + ficheros) mas reciente.
#   --yes:   no pide confirmacion interactiva (necesario fuera de un terminal).
#   --force: continua aunque no se pueda guardar un volcado previo de la BD actual.
#   --start: arranca glpi aunque la version de GLPI del backup difiera de GLPI_VERSION del .env (migrara la BD hacia delante).
# Antes de sobrescribir nada: verifica el backup, guarda un volcado de la BD actual y mueve config/files/plugins
# actuales a <BACKUP_DIR>/pre-restore-<fecha>/ (no se borran). Si hay BACKUP_PASSPHRASE_FILE, el volcado previo se cifra;
# la carpeta config anterior (con glpicrypt.key) se conserva tal cual, sin cifrar, como los datos en uso.
# Esto restaura DATOS, no la imagen de la aplicacion: si el backup es de otra version de GLPI que la del .env, glpi NO se
# arranca (se indica como volver a esa version) salvo que uses --start.
# Codigos de salida: 0 = OK, 1 = error (glpi puede quedar detenido; ver mensajes), 3 = restaurado pero glpi no alcanzo estado sano.
set -Eeuo pipefail
cd "$(dirname "$0")"

if [ -z "${INSTALLER_LOCK_HELD:-}" ] && command -v flock >/dev/null 2>&1; then
  exec 9>./.installer.lock
  flock -n 9 || { echo "ERROR: hay otra operacion (instalador, backup o restauracion) en curso" >&2; exit 1; }
fi

set -a; . ./.env; set +a
PROJECT_NAME="${PROJECT_NAME:?falta PROJECT_NAME en .env}"
DATA_DIR="${DATA_DIR:?falta DATA_DIR en .env}"
MYSQL_DATABASE="${MYSQL_DATABASE:?falta MYSQL_DATABASE en .env}"
DEST="${BACKUP_DIR:-${DATA_DIR}/backups}"
PASSFILE="${BACKUP_PASSPHRASE_FILE:-}"
WANT=""
ASSUME_YES=0
FORCE=0
START_ANYWAY=0

die() { echo "ERROR: $*" >&2; exit 1; }

for arg in "$@"; do
  case "$arg" in
    --yes)   ASSUME_YES=1 ;;
    --force) FORCE=1 ;;
    --start) START_ANYWAY=1 ;;
    -h|--help) awk 'NR>1 && /^#/ {sub(/^# ?/, ""); print; next} NR>1 {exit}' "$0"; exit 0 ;;
    -*) die "opcion desconocida '$arg' (usa --yes, --force o --start)" ;;
    *)  [ -z "$WANT" ] || die "indica un unico backup (latest o AAAAMMDD-HHMMSS)"; WANT="$arg" ;;
  esac
done
[ -n "$WANT" ] || die "indica el backup a restaurar: latest o AAAAMMDD-HHMMSS (ver $DEST)"

if [ "${CONTAINER_RUNTIME:-auto}" = "podman" ]; then
  E_BIN="podman"
  C_CMD=(podman compose)
elif [ "${CONTAINER_RUNTIME:-auto}" = "docker" ]; then
  E_BIN="docker"
  C_CMD=(docker compose)
elif command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
  E_BIN="docker"
  C_CMD=(docker compose)
else
  E_BIN="podman"
  C_CMD=(podman compose)
fi
COMPOSE=("${C_CMD[@]}" --project-name "$PROJECT_NAME" --env-file ./.env)

if [ -n "$PASSFILE" ]; then
  [ -f "$PASSFILE" ] && [ -r "$PASSFILE" ] && [ -s "$PASSFILE" ] || die "BACKUP_PASSPHRASE_FILE ('$PASSFILE') no existe, no es legible o esta vacio"
  command -v openssl >/dev/null 2>&1 || die "se requiere openssl (BACKUP_PASSPHRASE_FILE esta definido)"
fi

if [ "$WANT" = latest ]; then
  # Solo cuentan las fechas que tienen AMBOS archivos (un backup interrumpido no se elige)
  WANT=""
  while IFS= read -r cand; do
    if { [ -f "$DEST/db-$cand.sql.gz" ] || [ -f "$DEST/db-$cand.sql.gz.enc" ]; } \
       && { [ -f "$DEST/files-$cand.tar.gz" ] || [ -f "$DEST/files-$cand.tar.gz.enc" ]; }; then
      WANT="$cand"
      break
    fi
  done < <(ls -1 "$DEST" 2>/dev/null | sed -nE 's/^db-([0-9]{8}-[0-9]{6})\.sql\.gz(\.enc)?$/\1/p' | sort -ur || true)
  [ -n "$WANT" ] || die "no hay ningun backup completo (BD + ficheros) en $DEST"
fi
[[ "$WANT" =~ ^[0-9]{8}-[0-9]{6}$ ]] || die "identificador de backup no valido: '$WANT'"

DB_FILE=""
FILES_FILE=""
for ext in "" ".enc"; do
  if [ -z "$DB_FILE" ] && [ -f "$DEST/db-$WANT.sql.gz$ext" ]; then DB_FILE="$DEST/db-$WANT.sql.gz$ext"; fi
  if [ -z "$FILES_FILE" ] && [ -f "$DEST/files-$WANT.tar.gz$ext" ]; then FILES_FILE="$DEST/files-$WANT.tar.gz$ext"; fi
done
[ -n "$DB_FILE" ] || die "no existe el volcado de BD del backup $WANT en $DEST"
[ -n "$FILES_FILE" ] || die "no existe el archivo de ficheros del backup $WANT en $DEST"

if [[ "$DB_FILE" == *.enc || "$FILES_FILE" == *.enc ]]; then
  [ -n "$PASSFILE" ] && [ -f "$PASSFILE" ] && [ -r "$PASSFILE" ] || die "el backup esta cifrado: define BACKUP_PASSPHRASE_FILE (fichero legible con la frase) en .env"
  command -v openssl >/dev/null 2>&1 || die "se requiere openssl para descifrar el backup"
fi

stream_artifact() {
  case "$1" in
    *.enc) openssl enc -d -aes-256-cbc -pbkdf2 -iter 200000 -pass "file:$PASSFILE" -in "$1" ;;
    *)     cat -- "$1" ;;
  esac
}

echo "Verificando el backup $WANT ..."
stream_artifact "$DB_FILE" | gzip -t || die "el volcado de BD no se puede leer (corrupto o frase de paso incorrecta)"
DUMP_TAIL="$(stream_artifact "$DB_FILE" | gzip -dc | tail -c 4096)"
case "$DUMP_TAIL" in
  *"-- Dump completed"*) ;;
  *) die "el volcado de BD esta incompleto (falta la marca final 'Dump completed')" ;;
esac
stream_artifact "$FILES_FILE" | tar -tzf - >/dev/null || die "el archivo de ficheros no se puede leer (corrupto o frase de paso incorrecta)"

# Version de GLPI con la que se hizo el backup (config/.installed_glpi_version va dentro del archivo de ficheros)
BK_GLPI_VERSION="$(stream_artifact "$FILES_FILE" | tar -xzOf - config/.installed_glpi_version 2>/dev/null | head -n 1 | tr -d '[:space:]' || true)"
VERSION_MISMATCH=0
if [ -n "$BK_GLPI_VERSION" ] && [ -n "${GLPI_VERSION:-}" ] && [ "$BK_GLPI_VERSION" != "$GLPI_VERSION" ]; then
  VERSION_MISMATCH=1
  echo "AVISO: el backup es de GLPI $BK_GLPI_VERSION y el .env tiene GLPI_VERSION=$GLPI_VERSION." >&2
  echo "       Se restauraran los datos, pero glpi no se arrancara automaticamente (usa --start para forzarlo)." >&2
fi

if [ "$ASSUME_YES" -ne 1 ]; then
  [ -t 0 ] || die "sin terminal interactivo; usa --yes para confirmar de forma explicita"
  echo "Se restaurara el backup $WANT en el proyecto '$PROJECT_NAME':"
  echo "  - BD '$MYSQL_DATABASE': se ELIMINA y se recrea desde el volcado."
  echo "  - $DATA_DIR/{config,files,plugins}: se mueven a una carpeta pre-restore y se sustituyen por los del backup."
  read -rp "Escribe RESTAURAR para continuar: " confirm
  [ "$confirm" = "RESTAURAR" ] || die "operacion cancelada"
fi

PRE_DIR="$DEST/pre-restore-$(date +%Y%m%d-%H%M%S)"
STAGE="inicio"
on_exit() {
  local rc=$?
  if [ "$rc" -ne 0 ] && [ "$STAGE" != "inicio" ]; then
    echo "AVISO: la restauracion se interrumpio en la fase '$STAGE'. El servicio 'glpi' puede haber quedado detenido." >&2
    echo "       Copia previa (BD y ficheros anteriores) en: $PRE_DIR" >&2
  fi
}
trap on_exit EXIT

wait_healthy() {
  local container="$1" tries="$2" i st has_hc
  has_hc="$("$E_BIN" inspect -f '{{if .State.Health}}yes{{end}}' "$container" 2>/dev/null || true)"
  for i in $(seq 1 "$tries"); do
    st="$("$E_BIN" inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "$container" 2>/dev/null || true)"
    if [ "$has_hc" = "yes" ]; then
      [ "$st" = "healthy" ] && return 0
    else
      [ "$st" = "running" ] && return 0
    fi
    sleep 3
  done
  return 1
}

dump_current_db() {
  "${COMPOSE[@]}" exec -T db sh -c '
    CNF="$(mktemp /tmp/.mycnf.XXXXXX)"
    trap "rm -f \"$CNF\"" EXIT
    chmod 0600 "$CNF"
    printf "[client]\nuser=root\npassword=%s\n" "$MYSQL_ROOT_PASSWORD" > "$CNF"
    if command -v mariadb-dump >/dev/null 2>&1; then
      mariadb-dump --defaults-extra-file="$CNF" --single-transaction --routines --triggers --events --default-character-set=utf8mb4 "$MYSQL_DATABASE"
    else
      mysqldump --defaults-extra-file="$CNF" --single-transaction --routines --triggers --events --default-character-set=utf8mb4 "$MYSQL_DATABASE"
    fi
  ' | gzip
}

STAGE="preparacion"
(
  umask 077
  mkdir -p "$PRE_DIR"
)
"${COMPOSE[@]}" up -d db >/dev/null
wait_healthy "${PROJECT_NAME}_db" 60 || die "la base de datos no responde; no se restaura"

save_pre_dump() {
  if [ -n "$PASSFILE" ]; then
    ( umask 077; dump_current_db | openssl enc -aes-256-cbc -pbkdf2 -iter 200000 -salt -pass "file:$PASSFILE" -out "$PRE_DIR/db-before.sql.gz.enc" ) \
      && openssl enc -d -aes-256-cbc -pbkdf2 -iter 200000 -pass "file:$PASSFILE" -in "$PRE_DIR/db-before.sql.gz.enc" | gzip -t
  else
    ( umask 077; dump_current_db > "$PRE_DIR/db-before.sql.gz" ) && gzip -t "$PRE_DIR/db-before.sql.gz"
  fi
}

echo "Guardando un volcado de la BD actual en $PRE_DIR ..."
if ! save_pre_dump; then
  if [ "$FORCE" -eq 1 ]; then
    echo "AVISO: no se pudo guardar el volcado previo; se continua por --force." >&2
    rm -f "$PRE_DIR/db-before.sql.gz" "$PRE_DIR/db-before.sql.gz.enc"
  else
    die "no se pudo guardar un volcado de la BD actual (usa --force si la BD actual no es recuperable)"
  fi
fi

STAGE="parada"
"${COMPOSE[@]}" stop glpi >/dev/null 2>&1 || true

STAGE="base de datos"
echo "Restaurando la base de datos ..."
"${COMPOSE[@]}" exec -T db sh -c '
  set -e
  CNF="$(mktemp /tmp/.mycnf.XXXXXX)"
  trap "rm -f \"$CNF\"" EXIT
  chmod 0600 "$CNF"
  printf "[client]\nuser=root\npassword=%s\n" "$MYSQL_ROOT_PASSWORD" > "$CNF"
  if command -v mariadb >/dev/null 2>&1; then CLI=mariadb; else CLI=mysql; fi
  CS="utf8mb4"
  CO="utf8mb4_unicode_ci"
  INFO="$($CLI --defaults-extra-file="$CNF" -N -B -e "SELECT DEFAULT_CHARACTER_SET_NAME, DEFAULT_COLLATION_NAME FROM information_schema.SCHEMATA WHERE SCHEMA_NAME=\"$MYSQL_DATABASE\"" 2>/dev/null || true)"
  if [ -n "$INFO" ]; then
    CS="$(printf "%s" "$INFO" | cut -f1)"
    CO="$(printf "%s" "$INFO" | cut -f2)"
  fi
  $CLI --defaults-extra-file="$CNF" -e "DROP DATABASE IF EXISTS \`$MYSQL_DATABASE\`; CREATE DATABASE \`$MYSQL_DATABASE\` CHARACTER SET $CS COLLATE $CO;"
'
stream_artifact "$DB_FILE" | gzip -dc | "${COMPOSE[@]}" exec -T db sh -c '
  set -e
  CNF="$(mktemp /tmp/.mycnf.XXXXXX)"
  trap "rm -f \"$CNF\"" EXIT
  chmod 0600 "$CNF"
  printf "[client]\nuser=root\npassword=%s\n" "$MYSQL_ROOT_PASSWORD" > "$CNF"
  if command -v mariadb >/dev/null 2>&1; then CLI=mariadb; else CLI=mysql; fi
  $CLI --defaults-extra-file="$CNF" --max-allowed-packet=256M "$MYSQL_DATABASE"
'

STAGE="ficheros"
echo "Restaurando config, files y plugins ..."
for d in config files plugins; do
  if [ -e "$DATA_DIR/$d" ]; then mv "$DATA_DIR/$d" "$PRE_DIR/$d"; fi
done
stream_artifact "$FILES_FILE" | tar -xzf - -C "$DATA_DIR" --numeric-owner
mkdir -p "$DATA_DIR"/{config,files,logs,plugins}

if [ "$VERSION_MISMATCH" -eq 1 ] && [ "$START_ANYWAY" -ne 1 ]; then
  STAGE="inicio"
  echo "Datos restaurados desde el backup $WANT (GLPI $BK_GLPI_VERSION). glpi NO se ha arrancado."
  echo "Para volver a esa version: pon GLPI_VERSION=$BK_GLPI_VERSION en .env y ejecuta: sudo ./autoinstaller.sh --no-edit"
  echo "Para arrancar con la version actual del .env (migrara la BD hacia delante): sudo ./restore.sh $WANT --yes --start"
  echo "La copia anterior (BD y ficheros) esta en $PRE_DIR; borrala cuando hayas verificado la instancia."
  exit 0
fi

STAGE="arranque"
echo "Arrancando glpi ..."
"${COMPOSE[@]}" up -d glpi >/dev/null
if ! wait_healthy "${PROJECT_NAME}_app" 100; then
  echo "AVISO: 'glpi' no alcanzo estado sano en 5 minutos; revisa: ${C_CMD[*]} --project-name $PROJECT_NAME logs --tail 80 glpi" >&2
  STAGE="inicio"
  exit 3
fi

STAGE="inicio"
echo "Restauracion completada desde el backup $WANT."
echo "La copia anterior (BD y ficheros) esta en $PRE_DIR; borrala cuando hayas verificado la instancia."
__RESTORE__
}

wait_for_service_healthy() {
  local container="$1"
  local max_tries="${2:-60}"
  local i st
  for i in $(seq 1 "$max_tries"); do
    st="$("$ENGINE_BIN" inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "$container" 2>/dev/null || true)"
    if [ "$st" = "healthy" ] || [ "$st" = "running" ]; then
      if "$ENGINE_BIN" inspect -f '{{if .State.Health}}yes{{end}}' "$container" 2>/dev/null | grep -q yes; then
        [ "$st" = "healthy" ] && return 0
      else
        [ "$st" = "running" ] && return 0
      fi
    fi
    sleep 2
  done
  return 1
}

preflight_runtime() {
  local out
  "$ENGINE_BIN" info >/dev/null 2>&1 || fail "El runtime '$ENGINE_BIN' no responde (servicio detenido o sin permisos); arrancalo e intentalo de nuevo"
  if [ "$IS_PODMAN" -eq 1 ]; then
    out="$(podman compose version 2>&1 | head -n 5 || true)"
    if grep -qi 'podman-compose' <<< "$out"; then
      warn "'podman compose' usa el proveedor podman-compose: depends_on con healthcheck, exec y logs varian segun su version; se recomienda el proveedor docker-compose v2."
    fi
  fi
}

# Pasa DEPLOY_MODE a 'update' en cuanto la BD nueva esta sana (evita volver a archivar una instancia ya creada si el
# despliegue se interrumpe despues); es idempotente y tambien se invoca al final del despliegue.
mark_mode_update() {
  [ "$DEPLOY_MODE" = clean ] || return 0
  if grep -q '^DEPLOY_MODE=' "$ENV_FILE"; then
    sed -i 's/^DEPLOY_MODE=.*/DEPLOY_MODE=update/' "$ENV_FILE"
    msg "DEPLOY_MODE actualizado a 'update' en $ENV_FILE."
  fi
  DEPLOY_MODE=update
}

# Carga zonas horarias y concede acceso al usuario de GLPI tambien en instancias ya existentes (idempotente, no critico).
ensure_db_timezones() {
  local out
  if ! out="$("${COMPOSE_CMD[@]}" --project-name "$PROJECT_NAME" --env-file "$ENV_FILE" exec -T db bash /docker-entrypoint-initdb.d/01-timezones.sh 2>&1)"; then
    warn "No se pudieron cargar/conceder las zonas horarias en la BD (no es critico): $(printf '%s' "$out" | tail -n 3 | tr '\n' ' ')"
  fi
}

if [ "$(id -u)" -ne 0 ]; then exec sudo -E bash "$0" "$@"; fi
for _c in openssl flock sha256sum awk sed gzip tar find mktemp cmp; do
  command -v "$_c" >/dev/null 2>&1 || fail "falta el comando '$_c' (Debian/Ubuntu: apt-get install -y openssl util-linux coreutils gawk sed gzip tar findutils diffutils)"
done
mkdir -p "$BASE_DIR"
cd "$BASE_DIR"

# Un solo proceso a la vez: instalador, backup.sh y restore.sh comparten este cerrojo (los procesos hijos lo heredan).
if [ "$ACTION" != "status" ]; then
  exec 9>"$BASE_DIR/.installer.lock"
  flock -n 9 || fail "Hay otra operacion (instalador, backup o restauracion) en curso (cerrojo: $BASE_DIR/.installer.lock)"
  export INSTALLER_LOCK_HELD=1
fi

if [ "$ACTION" = "status" ] || [ "$ACTION" = "backup" ] || [ "$ACTION" = "timer" ]; then
  [ -f "$ENV_FILE" ] || fail "No existe $ENV_FILE; ejecuta primero el instalador sin flags para inicializar el stack"
  load_env_readonly
  PROJECT_NAME="${PROJECT_NAME:-$DEFAULT_PROJECT_NAME}"
  DATA_DIR="${DATA_DIR:-$DEFAULT_DATA_DIR}"
  export PROJECT_NAME DATA_DIR
  case "$ACTION" in
    backup)
      detect_container_runtime
      write_backup_script
      b_flag="--consistent"
      [ "$BACKUP_MODE" = "live" ] && b_flag="--live"
      rc=0
      "$BASE_DIR/backup.sh" "$b_flag" || rc=$?
      exit "$rc"
      ;;
    timer)
      [ "$IS_TRUENAS" -eq 0 ] || fail "TrueNAS no conserva units de systemd: crea una tarea Cron (Sistema > Tareas Cron) que ejecute como root: $BASE_DIR/backup.sh --live"
      [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1 || fail "systemd no esta disponible; programa '$BASE_DIR/backup.sh --live' con cron"
      [[ "$BASE_DIR" != *[[:space:]]* ]] || fail "BASE_DIR contiene espacios; no se puede generar el unit de systemd"
      write_backup_script
      unit="glpi-backup-${PROJECT_NAME}"
      cat > "/etc/systemd/system/${unit}.service" <<UNIT
[Unit]
Description=Backup verificado de GLPI (${PROJECT_NAME})
After=docker.service

[Service]
Type=oneshot
WorkingDirectory=${BASE_DIR}
ExecStart=${BASE_DIR}/backup.sh --live
Nice=10
IOSchedulingClass=idle
UNIT
      cat > "/etc/systemd/system/${unit}.timer" <<UNIT
[Unit]
Description=Backup diario de GLPI (${PROJECT_NAME})

[Timer]
OnCalendar=*-*-* 03:30:00
RandomizedDelaySec=15min
Persistent=true

[Install]
WantedBy=timers.target
UNIT
      chmod 0644 "/etc/systemd/system/${unit}.service" "/etc/systemd/system/${unit}.timer"
      systemctl daemon-reload
      systemctl enable --now "${unit}.timer"
      msg "Timer instalado: ${unit}.timer (diario ~03:30). Estado: systemctl list-timers ${unit}.timer | Desinstalar: systemctl disable --now ${unit}.timer"
      exit 0
      ;;
    *)
      detect_container_runtime
      msg "Estado del proyecto '$PROJECT_NAME' ($ENGINE_BIN)"
      "${COMPOSE_CMD[@]}" --project-name "$PROJECT_NAME" --env-file "$ENV_FILE" ps
      echo
      "$ENGINE_BIN" network ls --filter "name=${PROJECT_NAME}_"
      echo
      bk_dir="${BACKUP_DIR:-$DATA_DIR/backups}"
      last_bk="$(find "$bk_dir" -maxdepth 1 -type f \( -name 'db-*.gz' -o -name 'db-*.gz.enc' \) -printf '%T@ %f\n' 2>/dev/null | sort -n | tail -n 1 | cut -d' ' -f2- || true)"
      if [ -n "$last_bk" ]; then
        echo "Ultimo backup en $bk_dir: $last_bk"
      else
        warn "No hay backups en $bk_dir (ejecuta --backup-only o programa --install-timer)."
      fi
      echo
      msg "Comprobacion activa de salud (${PROJECT_NAME}_app)"
      if "${COMPOSE_CMD[@]}" --project-name "$PROJECT_NAME" --env-file "$ENV_FILE" exec -T glpi sh -c 'curl -fsS -o /dev/null http://127.0.0.1:8080/ && curl -fsS -o /dev/null http://127.0.0.1:20241/ready' >/dev/null 2>&1; then
        echo "OK: servidor web local (127.0.0.1:8080) y tunel cloudflared (127.0.0.1:20241/ready) operativos."
      else
        warn "El endpoint interno o el tunel no respondieron."
        exit 1
      fi
      exit 0
      ;;
  esac
fi

if [ -f "$ENV_FILE" ]; then
  prepare_existing_env
  if [ "$NO_EDIT" -eq 0 ]; then
    command -v nano >/dev/null || fail "nano es necesario para editar el .env (o usa --no-edit)"
    msg "Abriendo el .env existente en $ENV_FILE. Guarda y cierra nano para continuar."
    nano "$ENV_FILE"
  fi
else
  [ "$NO_EDIT" -eq 0 ] || fail "No existe $ENV_FILE y se paso --no-edit; ejecuta sin --no-edit para crear la configuracion inicial"
  command -v nano >/dev/null || fail "nano es necesario para crear/editar el .env inicial"
  msg "Creando .env inicial en $ENV_FILE; revisa runtime, sabores (web/BD), URL, token y clave admin."
  if nonempty_dir "$DEFAULT_DATA_DIR/db" || nonempty_dir "$DEFAULT_DATA_DIR/mariadb"; then
    mode_default=update
    mysql_default=CAMBIAR_POR_LA_CLAVE_EXISTENTE
    root_default=CAMBIAR_POR_LA_CLAVE_ROOT_EXISTENTE
    db_note="# Hay datos previos en $DEFAULT_DATA_DIR: introduce las claves ORIGINALES de la BD."
  else
    mode_default=clean
    mysql_default="$(rand 24)"
    root_default="$(rand 24)"
    db_note="# Claves generadas automaticamente; puedes conservarlas."
  fi
  (
    umask 077
    {
      write_env_help
      cat <<ENV
$db_note
CONTAINER_RUNTIME=auto
PROJECT_NAME=$DEFAULT_PROJECT_NAME
DATA_DIR=$DEFAULT_DATA_DIR
BACKUP_DIR=
KEEP=14
TZ=Europe/Madrid
DEPLOY_MODE=$mode_default
DEPLOY_TIMEOUT=1200
UPDATE_IMAGES=true
WEB_SERVER=caddy
DB_ENGINE=mariadb
DB_VERSION=11.8
DB_IMAGE_DIGEST=
GLPI_VERSION=12.0.2
GLPI_SHA256=
PHP_VERSION=8.5
PHP_BASE_IMAGE=auto
PINNED_INPUTS=false
CLOUDFLARED_VERSION=latest
CLOUDFLARED_SHA256=
CLOUDFLARED_AUTOUPDATE=true
MYSQL_ROOT_PASSWORD=$root_default
MYSQL_DATABASE=glpidb
MYSQL_USER=glpiuser
MYSQL_PASSWORD=$mysql_default
TUNNEL_TOKEN=CAMBIAR_POR_TOKEN_CLOUDFLARE
GLPI_URL=https://glpi.tudominio.com
GLPI_LANG=es_ES
GLPI_ADMIN_USER=sysadmin
GLPI_ADMIN_PASSWORD=CAMBIAR_POR_CLAVE_ADMIN_LARGA
EGRESS_ALLOW=
GLPI_DB_SKIP_CHECKS=false
DNS_SERVERS=auto
BACKUP_PASSPHRASE_FILE=
ENV
    } > "$ENV_FILE"
  )
  chmod 0600 "$ENV_FILE"
  nano "$ENV_FILE"
fi

load_and_validate_env

CONTAINER_RUNTIME="${CONTAINER_RUNTIME:-auto}"
detect_container_runtime
preflight_runtime

PROJECT_NAME="${PROJECT_NAME:-$DEFAULT_PROJECT_NAME}"
[[ "$PROJECT_NAME" =~ ^[a-z0-9][a-z0-9_-]*$ ]] || fail "PROJECT_NAME ('$PROJECT_NAME') debe empezar por minuscula/numero y contener solo [a-z0-9_-]"

DATA_DIR="${DATA_DIR:-$DEFAULT_DATA_DIR}"
while [ "${#DATA_DIR}" -gt 1 ] && [ "${DATA_DIR%/}" != "$DATA_DIR" ]; do DATA_DIR="${DATA_DIR%/}"; done
export PROJECT_NAME DATA_DIR

DB_DATA_DIR="$DATA_DIR/db"
if ! nonempty_dir "$DB_DATA_DIR" && nonempty_dir "$DATA_DIR/mariadb"; then
  DB_DATA_DIR="$DATA_DIR/mariadb"
  msg "Detectado directorio de BD heredado en $DB_DATA_DIR; se conservara esa ruta en Compose."
fi

if [ -z "${DEPLOY_MODE:-}" ]; then
  if nonempty_dir "$DB_DATA_DIR"; then DEPLOY_MODE=update; else DEPLOY_MODE=clean; fi
fi

DEPLOY_TIMEOUT="${DEPLOY_TIMEOUT:-1200}"
UPDATE_IMAGES="${UPDATE_IMAGES:-true}"
WEB_SERVER="${WEB_SERVER:-caddy}"
DB_ENGINE="${DB_ENGINE:-mariadb}"
if [ -z "${DB_VERSION:-}" ]; then
  if [ "$DB_ENGINE" = mysql ]; then DB_VERSION="8.4"; else DB_VERSION="11.8"; fi
fi
GLPI_VERSION="${GLPI_VERSION:-12.0.2}"
GLPI_SHA256="${GLPI_SHA256:-}"
PHP_VERSION="${PHP_VERSION:-8.5}"
PHP_BASE_IMAGE="${PHP_BASE_IMAGE:-auto}"
if [ "$PHP_BASE_IMAGE" = auto ]; then PHP_BASE_IMAGE="docker.io/library/php:${PHP_VERSION}-fpm-alpine"; fi
DB_IMAGE_DIGEST="${DB_IMAGE_DIGEST:-}"
PINNED_INPUTS="${PINNED_INPUTS:-false}"
CLOUDFLARED_VERSION="${CLOUDFLARED_VERSION:-latest}"
CLOUDFLARED_SHA256="${CLOUDFLARED_SHA256:-}"
CLOUDFLARED_AUTOUPDATE="${CLOUDFLARED_AUTOUPDATE:-true}"
EGRESS_ALLOW="${EGRESS_ALLOW:-}"
GLPI_DB_SKIP_CHECKS="${GLPI_DB_SKIP_CHECKS:-false}"
KEEP="${KEEP:-14}"
TZ="${TZ:-Europe/Madrid}"
[[ "$TZ" =~ ^[A-Za-z0-9_+/-]+$ ]] || fail "TZ no valida: '$TZ'"
if [ -d /usr/share/zoneinfo ] && [ ! -e "/usr/share/zoneinfo/$TZ" ]; then
  fail "TZ '$TZ' no existe en /usr/share/zoneinfo"
fi

[[ "$KEEP" =~ ^[0-9]+$ ]] && [ "$KEEP" -ge 1 ] || fail "KEEP debe ser un entero >= 1"
if [ -n "${BACKUP_DIR:-}" ]; then
  [[ "$BACKUP_DIR" = /* ]] || fail "BACKUP_DIR debe ser una ruta absoluta"
fi
[[ "$DEPLOY_TIMEOUT" =~ ^[0-9]+$ ]] && [ "$DEPLOY_TIMEOUT" -ge 60 ] || fail "DEPLOY_TIMEOUT debe ser un entero >= 60 segundos"
[[ "$UPDATE_IMAGES" == true || "$UPDATE_IMAGES" == false ]] || fail "UPDATE_IMAGES admite true o false"
[[ "$WEB_SERVER" == caddy || "$WEB_SERVER" == nginx || "$WEB_SERVER" == apache ]] || fail "WEB_SERVER admite caddy, nginx o apache"
[[ "$DB_ENGINE" == mariadb || "$DB_ENGINE" == mysql ]] || fail "DB_ENGINE admite mariadb o mysql"
[[ "$DB_VERSION" =~ ^[0-9]+(\.[0-9]+){0,2}(-[A-Za-z0-9._-]+)?$ ]] || fail "DB_VERSION no valida: '$DB_VERSION'"
if [ "$DB_ENGINE" = mysql ] && [[ "$DB_VERSION" =~ ^1[0-9]\. ]]; then
  fail "DB_ENGINE=mysql no es compatible con DB_VERSION='$DB_VERSION' (parece una etiqueta de MariaDB; usa p. ej. 8.4 o 9.1)"
fi
if [ "$DB_ENGINE" = mariadb ] && [[ "$DB_VERSION" =~ ^[589]\. ]]; then
  fail "DB_ENGINE=mariadb no es compatible con DB_VERSION='$DB_VERSION' (parece una etiqueta de MySQL; usa p. ej. 11.8)"
fi
if [ -n "$GLPI_SHA256" ]; then
  [[ "$GLPI_SHA256" =~ ^[0-9a-fA-F]{64}$ ]] || fail "GLPI_SHA256 debe ser un hash SHA-256 hexadecimal de 64 caracteres"
fi
if [ -n "$CLOUDFLARED_SHA256" ]; then
  [[ "$CLOUDFLARED_SHA256" =~ ^[0-9a-fA-F]{64}$ ]] || fail "CLOUDFLARED_SHA256 debe ser un hash SHA-256 hexadecimal de 64 caracteres"
  if [ "$CLOUDFLARED_VERSION" = "latest" ] || [ "$CLOUDFLARED_AUTOUPDATE" = true ]; then
    warn "CLOUDFLARED_SHA256 con CLOUDFLARED_VERSION=latest o CLOUDFLARED_AUTOUPDATE=true puede fallar en futuras versiones o ser sobrescrito por el autoactualizador; para fijar integridad usa una version concreta y CLOUDFLARED_AUTOUPDATE=false."
  fi
fi
if [ "$PINNED_INPUTS" = true ]; then
  [[ "$PHP_BASE_IMAGE" =~ @sha256:[0-9a-fA-F]{64}$ ]] || fail "PINNED_INPUTS=true requiere PHP_BASE_IMAGE con @sha256:<64 hex>"
  [[ "$PHP_BASE_IMAGE" == *"php:$PHP_VERSION-fpm-alpine@sha256:"* ]] || fail "el tag de PHP_BASE_IMAGE debe coincidir con PHP_VERSION ($PHP_VERSION)"
  [[ "$DB_IMAGE_DIGEST" =~ ^[0-9a-fA-F]{64}$ ]] || fail "PINNED_INPUTS=true requiere DB_IMAGE_DIGEST con 64 caracteres hexadecimales"
  [ -n "$GLPI_SHA256" ] || fail "PINNED_INPUTS=true requiere GLPI_SHA256"
  [ -n "$CLOUDFLARED_SHA256" ] || fail "PINNED_INPUTS=true requiere CLOUDFLARED_SHA256"
  [[ "$CLOUDFLARED_VERSION" != latest ]] || fail "PINNED_INPUTS=true requiere una version concreta en CLOUDFLARED_VERSION"
  [ "$CLOUDFLARED_AUTOUPDATE" = false ] || fail "PINNED_INPUTS=true requiere CLOUDFLARED_AUTOUPDATE=false"
fi
[[ "$GLPI_DB_SKIP_CHECKS" == true || "$GLPI_DB_SKIP_CHECKS" == false ]] || fail "GLPI_DB_SKIP_CHECKS admite true o false"
[[ "$DATA_DIR" = /* ]] || fail "DATA_DIR debe ser ruta absoluta"
[[ "$DEPLOY_MODE" == clean || "$DEPLOY_MODE" == update ]] || fail "DEPLOY_MODE admite clean o update"
[[ "$GLPI_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+([.-][A-Za-z0-9.-]+)?$ ]] || fail "GLPI_VERSION no valida"
[[ "$PHP_VERSION" =~ ^[0-9]+\.[0-9]+$ ]] || fail "PHP_VERSION no valida"
[[ "$CLOUDFLARED_AUTOUPDATE" == true || "$CLOUDFLARED_AUTOUPDATE" == false ]] || fail "CLOUDFLARED_AUTOUPDATE admite true o false"
[[ "$PINNED_INPUTS" == true || "$PINNED_INPUTS" == false ]] || fail "PINNED_INPUTS admite true o false"
[[ "$PHP_BASE_IMAGE" =~ ^[A-Za-z0-9._/:@-]+$ ]] || fail "PHP_BASE_IMAGE tiene caracteres no admitidos"
[[ -z "$DB_IMAGE_DIGEST" || "$DB_IMAGE_DIGEST" =~ ^[0-9a-fA-F]{64}$ ]] || fail "DB_IMAGE_DIGEST debe contener 64 caracteres hexadecimales SHA-256"
if [ -n "$EGRESS_ALLOW" ]; then
  IFS=',' read -r -a _egress <<< "$EGRESS_ALLOW"
  for _e in "${_egress[@]}"; do
    validate_ipv4_cidr "$_e" || fail "EGRESS_ALLOW: '$_e' no es una IPv4 (0-255) o CIDR (/0-32) valida"
  done
fi
for v in GLPI_URL MYSQL_ROOT_PASSWORD MYSQL_PASSWORD MYSQL_DATABASE MYSQL_USER TUNNEL_TOKEN GLPI_ADMIN_USER; do
  [ -n "${!v:-}" ] || fail "Falta $v en $ENV_FILE"
done
[[ "$GLPI_URL" =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?(/[A-Za-z0-9._/-]*)?$ ]] || fail "GLPI_URL debe ser URL https valida"
[[ "$GLPI_URL" != *tudominio.com* ]] || fail "Sustituye el dominio de ejemplo en GLPI_URL"
[[ "$MYSQL_DATABASE" =~ ^[A-Za-z0-9_]+$ && "$MYSQL_USER" =~ ^[A-Za-z0-9_]+$ ]] || fail "MYSQL_DATABASE/MYSQL_USER solo admiten letras, numeros y _"
[[ "$GLPI_ADMIN_USER" =~ ^[A-Za-z0-9._@-]+$ ]] || fail "GLPI_ADMIN_USER tiene caracteres no admitidos"
GLPI_ADMIN_PASSWORD="${GLPI_ADMIN_PASSWORD:-}"
if [ "$DEPLOY_MODE" = clean ] || [ -n "$GLPI_ADMIN_PASSWORD" ]; then
  [[ ${#GLPI_ADMIN_PASSWORD} -ge 12 ]] || fail "GLPI_ADMIN_PASSWORD necesita al menos 12 caracteres (obligatoria con DEPLOY_MODE=clean)"
  [[ "$GLPI_ADMIN_PASSWORD" != CAMBIAR* && "$GLPI_ADMIN_PASSWORD" != CAMBIAME* && "$GLPI_ADMIN_PASSWORD" != *...* ]] || fail "Rellena GLPI_ADMIN_PASSWORD en $ENV_FILE"
fi
for v in MYSQL_ROOT_PASSWORD MYSQL_PASSWORD TUNNEL_TOKEN; do
  [[ -n "${!v:-}" && "${!v}" != CAMBIAR* && "${!v}" != CAMBIAME* && "${!v}" != *...* ]] || fail "Rellena $v en $ENV_FILE"
done
case "$DATA_DIR" in
  /|/mnt|/mnt/Tank|/srv|/opt|/var|/home|/root|/usr|/etc|/tmp|/boot|/bin|/sbin|/lib|/lib64|/dev|/proc|/sys|/run|/media)
    fail "DATA_DIR demasiado general; usa la ruta especifica de esta instancia" ;;
  */../*|*/..)
    fail "DATA_DIR no puede contener '..'" ;;
esac
[[ ! "$DATA_DIR" =~ ^/mnt/[^/]+$ ]] || fail "DATA_DIR es la raiz de un pool/disco; usa la ruta especifica de esta instancia"

DNS_SERVERS="${DNS_SERVERS:-auto}"
case "$DNS_SERVERS" in
  auto) if [ "$IS_PODMAN" -eq 1 ]; then DNS_EFFECTIVE=""; else DNS_EFFECTIVE="1.1.1.1,8.8.8.8"; fi ;;
  none) DNS_EFFECTIVE="" ;;
  *)    DNS_EFFECTIVE="$DNS_SERVERS" ;;
esac
DNS_YAML=""
if [ -n "$DNS_EFFECTIVE" ]; then
  IFS=',' read -r -a _dns <<< "$DNS_EFFECTIVE"
  DNS_YAML="    dns:"
  for _d in "${_dns[@]}"; do
    validate_ipv4 "$_d" || fail "DNS_SERVERS: '$_d' no es una IPv4 valida (usa auto, none o una lista separada por comas)"
    DNS_YAML+=$'\n'"      - $_d"
  done
fi

BACKUP_PASSPHRASE_FILE="${BACKUP_PASSPHRASE_FILE:-}"
if [ -n "$BACKUP_PASSPHRASE_FILE" ]; then
  [[ "$BACKUP_PASSPHRASE_FILE" = /* ]] || fail "BACKUP_PASSPHRASE_FILE debe ser una ruta absoluta"
  [ -f "$BACKUP_PASSPHRASE_FILE" ] && [ -s "$BACKUP_PASSPHRASE_FILE" ] || fail "BACKUP_PASSPHRASE_FILE ('$BACKUP_PASSPHRASE_FILE') no existe o esta vacio"
  [ "$(stat -c %u "$BACKUP_PASSPHRASE_FILE")" = 0 ] && [ $(( 8#$(stat -c %a "$BACKUP_PASSPHRASE_FILE") & 8#077 )) -eq 0 ] \
    || fail "BACKUP_PASSPHRASE_FILE debe pertenecer a root con permisos 0600 (chmod 600)"
fi

# Compatibilidad segun la version mayor de GLPI. Se DETIENE el despliegue con los minimos documentados.
# Para versiones nuevas comprueba siempre la matriz oficial antes de actualizar.
GLPI_MAJOR="${GLPI_VERSION%%.*}"
PHP_MAJOR_N="${PHP_VERSION%%.*}"
PHP_MINOR_N="${PHP_VERSION#*.}"
DB_SERIES_N="$(db_series "$DB_VERSION")"
if [ "$GLPI_MAJOR" -ge 11 ]; then
  version_lt "$PHP_VERSION" 8.2 && fail "GLPI $GLPI_VERSION requiere PHP 8.2 o superior (PHP_VERSION=$PHP_VERSION)."
  if [ "$DB_ENGINE" = mariadb ] && version_lt "$DB_SERIES_N" 10.6; then
    fail "GLPI $GLPI_VERSION requiere MariaDB 10.6 o superior (DB_VERSION=$DB_VERSION)."
  fi
  if [ "$DB_ENGINE" = mysql ] && version_lt "$DB_SERIES_N" 8.0; then
    fail "GLPI $GLPI_VERSION requiere MySQL 8.0 o superior (DB_VERSION=$DB_VERSION)."
  fi
fi
if [ "$GLPI_MAJOR" -ge 12 ]; then
  version_lt "$PHP_VERSION" 8.3 && fail "GLPI $GLPI_VERSION requiere PHP 8.3 o superior (PHP_VERSION=$PHP_VERSION)."
  if [ "$DB_ENGINE" = mariadb ] && version_lt "$DB_SERIES_N" 10.11; then
    fail "GLPI $GLPI_VERSION requiere MariaDB 10.11 o superior (DB_VERSION=$DB_VERSION)."
  fi
elif [ "$GLPI_MAJOR" -lt 11 ] && [ "$PHP_MAJOR_N" -eq 8 ] && [ "$PHP_MINOR_N" -ge 4 ]; then
  warn "GLPI $GLPI_VERSION con PHP $PHP_VERSION: comprueba la matriz de compatibilidad oficial antes de usar PHP 8.4 o superior con GLPI 10."
fi
[ -n "$GLPI_SHA256" ] || warn "GLPI_SHA256 esta vacio: el tarball de GLPI se descarga sin verificar su hash (solo TLS). Se recomienda fijarlo en el .env."
_bk_eff="${BACKUP_DIR:-$DATA_DIR/backups}"
case "$_bk_eff/" in
  "$DATA_DIR"/*) warn "BACKUP_DIR ($_bk_eff) esta dentro de DATA_DIR: no protege frente a fallos de disco ni a borrados de DATA_DIR. Usa otro disco/dataset (BACKUP_DIR) o copia los backups fuera del equipo." ;;
esac

if [ "$DB_ENGINE" = mariadb ]; then
  DB_IMAGE="docker.io/library/mariadb:${DB_VERSION}"
  DB_HEALTHCHECK_JSON='["CMD-SHELL", "MYSQL_PWD=\"$$MYSQL_ROOT_PASSWORD\" mariadb-admin ping -h 127.0.0.1 -u root --silent || exit 1"]'
else
  DB_IMAGE="docker.io/library/mysql:${DB_VERSION}"
  DB_HEALTHCHECK_JSON='["CMD-SHELL", "MYSQL_PWD=\"$$MYSQL_ROOT_PASSWORD\" mysqladmin ping -h 127.0.0.1 -u root --silent || exit 1"]'
fi

if [ -n "$DB_IMAGE_DIGEST" ]; then DB_IMAGE="${DB_IMAGE}@sha256:${DB_IMAGE_DIGEST}"; fi

if [ "$IS_PODMAN" -eq 1 ]; then
  warn "Ejecutando bajo Podman: solo soportado en modo rootful con 'netavark' y soporte de iptables/nftables."
fi

APP_CONTAINER="${PROJECT_NAME}_app"
DB_CONTAINER="${PROJECT_NAME}_db"
for c in "$APP_CONTAINER" "$DB_CONTAINER"; do
  if "$ENGINE_BIN" inspect "$c" >/dev/null 2>&1; then
    proj="$("$ENGINE_BIN" inspect -f '{{index .Config.Labels "com.docker.compose.project"}}' "$c" 2>/dev/null || true)"
    workdir="$("$ENGINE_BIN" inspect -f '{{index .Config.Labels "com.docker.compose.project.working_dir"}}' "$c" 2>/dev/null || true)"
    if [ -n "$proj" ] && [ "$proj" != "$PROJECT_NAME" ]; then
      fail "El contenedor '$c' pertenece a otro proyecto ('$proj'). Cambia PROJECT_NAME en $ENV_FILE."
    fi
    if [ -n "$workdir" ] && [ "$workdir" != "$BASE_DIR" ]; then
      fail "El contenedor '$c' fue creado desde otra carpeta ('$workdir'). Cambia PROJECT_NAME en $ENV_FILE."
    fi
  fi
done

# Un DATA_DIR pertenece a un unico proyecto: se guarda su identidad y se buscan contenedores ajenos que monten los
# mismos datos (p. ej. tras renombrar PROJECT_NAME sin retirar el stack anterior), antes de parar, archivar o abrir la BD.
check_data_dir_ownership() {
  local marker="$DATA_DIR/.autoinstaller-project" owner c proj src cname
  if [ -f "$marker" ]; then
    owner="$(head -n 1 "$marker" 2>/dev/null || true)"
    if [ -n "$owner" ] && [ "$owner" != "$PROJECT_NAME" ]; then
      fail "DATA_DIR ($DATA_DIR) pertenece al proyecto '$owner' y PROJECT_NAME es '$PROJECT_NAME'. Restaura PROJECT_NAME en $ENV_FILE, usa otro DATA_DIR o, si el cambio es intencionado y ningun otro stack usa estos datos, elimina $marker."
    fi
  fi
  while IFS= read -r c; do
    [ -n "$c" ] || continue
    proj="$("$ENGINE_BIN" inspect -f '{{index .Config.Labels "com.docker.compose.project"}}' "$c" 2>/dev/null || true)"
    [ "$proj" = "$PROJECT_NAME" ] && continue
    while IFS= read -r src; do
      [ -n "$src" ] || continue
      case "$src" in
        "$DATA_DIR"|"$DATA_DIR"/*|"$DB_DATA_DIR"|"$DB_DATA_DIR"/*)
          cname="$("$ENGINE_BIN" inspect -f '{{.Name}}' "$c" 2>/dev/null || echo "$c")"
          fail "El contenedor '${cname#/}' (proyecto '${proj:-desconocido}') ya usa '$src'. Detenlo o eliminalo, o usa otro DATA_DIR/PROJECT_NAME."
          ;;
      esac
    done < <("$ENGINE_BIN" inspect -f '{{range .Mounts}}{{println .Source}}{{end}}' "$c" 2>/dev/null || true)
  done < <("$ENGINE_BIN" ps -a -q 2>/dev/null || true)
}
check_data_dir_ownership

if [ "$DEPLOY_MODE" = update ] && ! nonempty_dir "$DB_DATA_DIR"; then
  fail "update requiere BD existente en $DB_DATA_DIR; para nueva instancia selecciona clean"
fi

DB_UPGRADE_DETECTED=0
MISSING_INSTALLED_DB_META=0
if [ "$DEPLOY_MODE" = update ]; then
  if [ -f "$DATA_DIR/config/.installed_glpi_version" ]; then
    prev_glpi="$(cat "$DATA_DIR/config/.installed_glpi_version" 2>/dev/null || true)"
    if [ -n "$prev_glpi" ] && version_lt "$GLPI_VERSION" "$prev_glpi"; then
      fail "GLPI_VERSION ($GLPI_VERSION) es inferior a la version instalada ($prev_glpi). GLPI no soporta downgrade; actualiza GLPI_VERSION en $ENV_FILE."
    fi
  fi
  if [ ! -f "$DATA_DIR/config/.installed_db" ]; then
    for upg_file in "$DB_DATA_DIR/mariadb_upgrade_info" "$DB_DATA_DIR/mysql_upgrade_info"; do
      if [ -f "$upg_file" ]; then
        inferred_ver="$(head -n 1 "$upg_file" 2>/dev/null | sed -E 's/^([0-9]+\.[0-9]+).*/\1/' || true)"
        if [ -n "$inferred_ver" ]; then
          case "$upg_file" in
            *mariadb_upgrade_info) inferred_eng="mariadb" ;;
            *)
              major_ver="${inferred_ver%%.*}"
              if [ -n "$major_ver" ] && [ "$major_ver" -ge 10 ] 2>/dev/null; then
                inferred_eng="mariadb"
              else
                inferred_eng="mysql"
              fi
              ;;
          esac
          mkdir -p "$DATA_DIR/config"
          printf 'DB_ENGINE=%s\nDB_VERSION=%s\n' "$inferred_eng" "$inferred_ver" > "$DATA_DIR/config/.installed_db"
          chmod 0640 "$DATA_DIR/config/.installed_db"
          break
        fi
      fi
    done
  fi
  if [ -f "$DATA_DIR/config/.installed_db" ]; then
    prev_db_engine="$(awk -F= '/^DB_ENGINE=/{print $2}' "$DATA_DIR/config/.installed_db" 2>/dev/null || true)"
    prev_db_version="$(awk -F= '/^DB_VERSION=/{print $2}' "$DATA_DIR/config/.installed_db" 2>/dev/null || true)"
    if [ -n "$prev_db_engine" ] && [ "$prev_db_engine" != "$DB_ENGINE" ]; then
      fail "No se puede cambiar DB_ENGINE de '$prev_db_engine' a '$DB_ENGINE' sobre el mismo directorio de datos ($DB_DATA_DIR). Usa un directorio limpio o migra via dump SQL."
    fi
    if [ -n "$prev_db_version" ]; then
      prev_series="$(db_series "$prev_db_version")"
      curr_series="$(db_series "$DB_VERSION")"
      if [ "$prev_series" != "$curr_series" ]; then
        if version_lt "$curr_series" "$prev_series"; then
          fail "La serie de DB_VERSION ($DB_VERSION -> $curr_series) es inferior a la instalada ($prev_db_version -> $prev_series). No se permite downgrade de BD."
        fi
        DB_UPGRADE_DETECTED=1
      elif is_patch_version "$prev_db_version" && is_patch_version "$DB_VERSION"; then
        if version_lt "$DB_VERSION" "$prev_db_version"; then
          fail "DB_VERSION ($DB_VERSION) es inferior a la version puntual instalada ($prev_db_version). No se permite downgrade de BD."
        elif [ "$DB_VERSION" != "$prev_db_version" ]; then
          DB_UPGRADE_DETECTED=1
        fi
      fi
    else
      MISSING_INSTALLED_DB_META=1
    fi
  else
    MISSING_INSTALLED_DB_META=1
  fi
fi

if [ "$DEPLOY_MODE" = clean ]; then
  has_data=0
  for d in config files logs db mariadb plugins; do nonempty_dir "$DATA_DIR/$d" && has_data=1; done
  if [ "$has_data" -eq 1 ]; then
    [ -t 0 ] || fail "clean con datos requiere confirmacion interactiva"
    echo "Modo clean archivara los datos actuales de $DATA_DIR en $DATA_DIR/backups; no los borra definitivamente."
    read -rp "Escribe ARCHIVAR Y CREAR GLPI NUEVO para continuar: " confirm
    [ "$confirm" = "ARCHIVAR Y CREAR GLPI NUEVO" ] || fail "Operacion cancelada"
    cd "$BASE_DIR"
    if [ -f "$BASE_DIR/docker-compose.yml" ]; then
      "${COMPOSE_CMD[@]}" --project-name "$PROJECT_NAME" --env-file "$ENV_FILE" down --remove-orphans || fail "No se pudo detener el stack antes de archivar"
    fi
    archive="$DATA_DIR/backups/pre-clean-$(date +%Y%m%d-%H%M%S)"
    mkdir -p "$archive"
    for d in config files logs db mariadb plugins; do [ ! -e "$DATA_DIR/$d" ] || mv "$DATA_DIR/$d" "$archive/$d"; done
  fi
  DB_DATA_DIR="$DATA_DIR/db"
fi

mkdir -p "$BASE_DIR/db-init" "$DATA_DIR"/{config,files,logs,plugins,backups} "$DB_DATA_DIR"
rm -f "$BASE_DIR/firewall-egress.sh"

msg "Verificando ficheros del stack '$PROJECT_NAME' (web=$WEB_SERVER, bd=$DB_ENGINE:$DB_VERSION, ruta_bd=$DB_DATA_DIR)"

write_if_changed "$BASE_DIR/.dockerignore" 0644 <<'__DOCKERIGNORE__'
.env
.env.*
.tmp.*
.installer-backups/
db-init/
autoinstaller*.sh
backup.sh
restore.sh
.installer.lock
docker-compose.yml
__DOCKERIGNORE__

write_if_changed "$BASE_DIR/Dockerfile" 0644 <<'__DOCKERFILE__'
ARG PHP_VERSION=8.5
ARG PHP_BASE_IMAGE=docker.io/library/php:${PHP_VERSION}-fpm-alpine
FROM ${PHP_BASE_IMAGE} AS php-base

ENV GLPI_CONFIG_DIR=/etc/glpi \
    GLPI_VAR_DIR=/var/lib/glpi \
    GLPI_LOG_DIR=/var/log/glpi \
    GLPI_MARKETPLACE_DIR=/var/lib/glpi/marketplace \
    TZ=Europe/Madrid

RUN apk add --no-cache \
        supervisor su-exec tzdata curl bash ca-certificates procps \
        iptables iptables-legacy setpriv \
        libzip icu-libs libpng libjpeg-turbo freetype libwebp libldap libbz2 libcurl oniguruma \
 && apk add --no-cache --virtual .build-deps \
        $PHPIZE_DEPS libzip-dev icu-dev libpng-dev libjpeg-turbo-dev curl-dev oniguruma-dev \
        freetype-dev libwebp-dev openldap-dev bzip2-dev \
 && docker-php-ext-configure gd --with-freetype --with-jpeg --with-webp \
 && docker-php-ext-install -j"$(nproc)" gd intl mysqli zip bcmath exif ldap bz2 \
 && (php -m | grep -qi '^curl$' || docker-php-ext-install curl) \
 && (php -m | grep -qi '^mbstring$' || docker-php-ext-install mbstring) \
 && (php -m | grep -qi '^Zend OPcache$' || docker-php-ext-install opcache) \
 && php -r 'foreach (["curl","mbstring","gd","intl","mysqli","zip","bcmath","exif","ldap","bz2"] as $m) { if (!extension_loaded($m)) { fwrite(STDERR, "Falta extension PHP requerida: $m\n"); exit(1); } }' \
 && apk del .build-deps \
 && cp /usr/local/etc/php/php.ini-production /usr/local/etc/php/php.ini

# El digest de PHP_BASE_IMAGE debe corresponder realmente a PHP_VERSION (el tag escrito en el .env no lo garantiza)
ARG PHP_VERSION
RUN [ "$(php -r 'echo PHP_MAJOR_VERSION . "." . PHP_MINOR_VERSION;')" = "$PHP_VERSION" ] \
 || { echo "La imagen base PHP_BASE_IMAGE ejecuta PHP $(php -r 'echo PHP_VERSION;') y no coincide con PHP_VERSION=$PHP_VERSION" >&2; exit 1; }

RUN (getent group fpmsock >/dev/null || addgroup -S fpmsock) \
 && (id cloudflared >/dev/null 2>&1 || adduser -S -D -H -s /sbin/nologin cloudflared) \
 && mkdir -p /run/php /etc/glpi /var/lib/glpi /var/log/glpi

RUN printf '%s\n' \
  'expose_php = Off' \
  'display_errors = Off' \
  'log_errors = On' \
  'memory_limit = 256M' \
  'upload_max_filesize = 64M' \
  'post_max_size = 64M' \
  'max_execution_time = 60' \
  'max_input_vars = 5000' \
  'session.cookie_secure = 1' \
  'session.cookie_httponly = 1' \
  'session.cookie_samesite = Lax' \
  'session.use_strict_mode = 1' \
  'session.use_only_cookies = 1' \
  'opcache.enable = 1' \
  'opcache.memory_consumption = 128' \
  'opcache.interned_strings_buffer = 16' \
  'opcache.max_accelerated_files = 20000' \
  'opcache.validate_timestamps = 1' \
  'opcache.revalidate_freq = 2' \
  'realpath_cache_size = 4096K' \
  'realpath_cache_ttl = 600' \
  > /usr/local/etc/php/conf.d/zz-glpi.ini

RUN rm -f /usr/local/etc/php-fpm.d/* \
 && printf '%s\n' \
  '[global]' \
  'error_log = /proc/self/fd/2' \
  'daemonize = no' \
  '[www]' \
  'user = www-data' \
  'group = www-data' \
  'listen = /run/php/php-fpm.sock' \
  'listen.owner = www-data' \
  'listen.group = fpmsock' \
  'listen.mode = 0660' \
  'clear_env = yes' \
  'env[TZ] = $TZ' \
  'env[GLPI_CONFIG_DIR] = /etc/glpi' \
  'env[GLPI_VAR_DIR] = /var/lib/glpi' \
  'env[GLPI_LOG_DIR] = /var/log/glpi' \
  'env[GLPI_MARKETPLACE_DIR] = /var/lib/glpi/marketplace' \
  'pm = dynamic' \
  'pm.max_children = 20' \
  'pm.start_servers = 3' \
  'pm.min_spare_servers = 2' \
  'pm.max_spare_servers = 6' \
  'pm.max_requests = 500' \
  'catch_workers_output = yes' \
  'decorate_workers_output = no' \
  > /usr/local/etc/php-fpm.d/glpi.conf

FROM php-base AS glpi-app
ARG PROJECT_NAME=glpi
ARG WEB_SERVER=caddy
ARG GLPI_VERSION=12.0.2
ARG GLPI_SHA256=
ARG CLOUDFLARED_VERSION=latest
ARG CLOUDFLARED_SHA256=
ARG BUILD_REFRESH=0

LABEL org.glpi.autoinstaller.project="${PROJECT_NAME}"

RUN set -eux; \
    : "refresh=${BUILD_REFRESH}"; \
    case "$WEB_SERVER" in \
      caddy) \
        apk add --no-cache caddy; \
        (getent group caddy >/dev/null || addgroup -S caddy); \
        (id caddy >/dev/null 2>&1 || adduser -S -D -H -G caddy -s /sbin/nologin caddy); \
        addgroup caddy fpmsock; \
        ;; \
      nginx) \
        apk add --no-cache nginx; \
        mkdir -p /run/nginx; \
        addgroup nginx fpmsock; \
        ;; \
      apache) \
        apk add --no-cache apache2 apache2-proxy; \
        mkdir -p /run/apache2; \
        addgroup apache fpmsock; \
        sed -i 's/^Listen /# Listen /' /etc/apache2/httpd.conf; \
        ;; \
      *) echo "WEB_SERVER no soportado: $WEB_SERVER" >&2; exit 1 ;; \
    esac

RUN set -eux; \
    : "refresh=${BUILD_REFRESH}"; \
    case "$(apk --print-arch)" in \
      x86_64) arch=amd64 ;; \
      aarch64) arch=arm64 ;; \
      armv7|armhf) arch=arm ;; \
      *) echo "Arquitectura no soportada: $(apk --print-arch)" >&2; exit 1 ;; \
    esac; \
    if [ "$CLOUDFLARED_VERSION" = "latest" ]; then \
      base="https://github.com/cloudflare/cloudflared/releases/latest/download"; \
    else \
      base="https://github.com/cloudflare/cloudflared/releases/download/${CLOUDFLARED_VERSION}"; \
    fi; \
    curl -fsSL --retry 5 --retry-delay 3 -o /usr/local/bin/cloudflared "${base}/cloudflared-linux-${arch}"; \
    if [ -n "$CLOUDFLARED_SHA256" ]; then \
      echo "${CLOUDFLARED_SHA256}  /usr/local/bin/cloudflared" | sha256sum -c -; \
    fi; \
    chmod 0755 /usr/local/bin/cloudflared; \
    cloudflared --version

RUN set -eux; \
    mkdir -p /var/www/glpi; \
    curl -fsSL --retry 5 --retry-delay 3 -o /tmp/glpi.tgz "https://github.com/glpi-project/glpi/releases/download/${GLPI_VERSION}/glpi-${GLPI_VERSION}.tgz"; \
    if [ -n "$GLPI_SHA256" ]; then \
      echo "${GLPI_SHA256}  /tmp/glpi.tgz" | sha256sum -c -; \
    fi; \
    tar -xz --strip-components=1 --no-same-owner -C /var/www/glpi -f /tmp/glpi.tgz; \
    rm -f /tmp/glpi.tgz; \
    chown -R root:root /var/www/glpi; \
    find /var/www/glpi -type d -exec chmod 0755 {} +; \
    find /var/www/glpi -type f -exec chmod 0644 {} +; \
    chmod 0755 /var/www/glpi/bin/console

# Sin 'COPY --chmod' (exige BuildKit): los permisos se fijan con RUN para que funcione con cualquier builder (Docker clasico, BuildKit, Buildah).
COPY Caddyfile /etc/caddy/Caddyfile
COPY nginx.conf /etc/nginx/http.d/default.conf
COPY httpd-glpi.conf /etc/apache2/conf.d/glpi.conf
COPY supervisord.conf /etc/supervisord.conf
COPY entrypoint.sh /usr/local/bin/entrypoint.sh
COPY cloudflared-updater.sh /usr/local/bin/cloudflared-updater.sh
RUN chmod 0644 /etc/caddy/Caddyfile /etc/nginx/http.d/default.conf /etc/apache2/conf.d/glpi.conf /etc/supervisord.conf \
 && chmod 0755 /usr/local/bin/entrypoint.sh /usr/local/bin/cloudflared-updater.sh

WORKDIR /var/www/glpi

HEALTHCHECK --interval=30s --timeout=5s --start-period=180s --retries=3 \
  CMD curl -fsS -o /dev/null http://127.0.0.1:8080/ && curl -fsS -o /dev/null http://127.0.0.1:20241/ready || exit 1

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
__DOCKERFILE__

write_if_changed "$BASE_DIR/Caddyfile" 0644 <<'__CADDYFILE__'
{
        admin off
        auto_https off
        persist_config off
        servers {
                trusted_proxies static 127.0.0.1/32 ::1/128
                client_ip_headers CF-Connecting-IP X-Forwarded-For
        }
}

http://:8080 {
        bind 127.0.0.1
        root * /var/www/glpi/public

        encode zstd gzip
        request_body {
                max_size 64MB
        }

        header {
                -Server
                X-Content-Type-Options nosniff
                X-Frame-Options SAMEORIGIN
                Referrer-Policy strict-origin-when-cross-origin
                Permissions-Policy "camera=(), microphone=(), geolocation=()"
                Strict-Transport-Security "max-age=31536000"
        }

        @dotfiles path_regexp ^/\.
        respond @dotfiles 404

        php_fastcgi unix//run/php/php-fpm.sock {
                env HTTPS on
                env REMOTE_ADDR {client_ip}
                env HTTP_X_FORWARDED_FOR {client_ip}
        }
        file_server

        log {
                output stdout
        }
}
__CADDYFILE__

write_if_changed "$BASE_DIR/nginx.conf" 0644 <<'__NGINX__'
server {
    listen 127.0.0.1:8080;
    server_name _;
    set_real_ip_from 127.0.0.1;
    set_real_ip_from ::1;
    real_ip_header CF-Connecting-IP;
    real_ip_recursive on;
    root /var/www/glpi/public;
    index index.php;

    client_max_body_size 64m;

    access_log /proc/self/fd/1;
    error_log /proc/self/fd/2 warn;

    add_header X-Content-Type-Options "nosniff" always;
    add_header X-Frame-Options "SAMEORIGIN" always;
    add_header Referrer-Policy "strict-origin-when-cross-origin" always;
    add_header Permissions-Policy "camera=(), microphone=(), geolocation=()" always;
    add_header Strict-Transport-Security "max-age=31536000" always;

    location ~ /\.(?!well-known) {
        deny all;
        return 404;
    }

    location / {
        try_files $uri /index.php$is_args$args;
    }

    location ~ ^/index\.php(/|$) {
        fastcgi_split_path_info ^(.+\.php)(/.+)$;
        include fastcgi_params;
        fastcgi_pass unix:/run/php/php-fpm.sock;
        fastcgi_param SCRIPT_FILENAME $realpath_root$fastcgi_script_name;
        fastcgi_param PATH_INFO $fastcgi_path_info;
        fastcgi_param HTTPS on;
        fastcgi_param REMOTE_ADDR $remote_addr;
        fastcgi_param HTTP_X_FORWARDED_FOR $http_cf_connecting_ip;
        internal;
    }

    location ~ \.php$ {
        return 404;
    }
}
__NGINX__

write_if_changed "$BASE_DIR/httpd-glpi.conf" 0644 <<'__APACHE__'
LoadModule proxy_module modules/mod_proxy.so
LoadModule proxy_fcgi_module modules/mod_proxy_fcgi.so
LoadModule rewrite_module modules/mod_rewrite.so
LoadModule headers_module modules/mod_headers.so
LoadModule env_module modules/mod_env.so
LoadModule setenvif_module modules/mod_setenvif.so

Listen 127.0.0.1:8080
ServerName localhost
DocumentRoot "/var/www/glpi/public"
ErrorLog /proc/self/fd/2
CustomLog /proc/self/fd/1 combined

<Directory "/var/www/glpi/public">
    AllowOverride All
    Require all granted
    FallbackResource /index.php

    SetEnv HTTPS on
    SetEnvIfNoCase CF-Connecting-IP "^(.+)$" CFIP=$1
    RequestHeader set X-Forwarded-For "%{CFIP}e" env=CFIP

    Header always set X-Content-Type-Options "nosniff"
    Header always set X-Frame-Options "SAMEORIGIN"
    Header always set Referrer-Policy "strict-origin-when-cross-origin"
    Header always set Permissions-Policy "camera=(), microphone=(), geolocation=()"
    Header always set Strict-Transport-Security "max-age=31536000"
</Directory>

<DirectoryMatch "^/var/www/glpi/public/\..*">
    Require all denied
</DirectoryMatch>

<FilesMatch "\.php$">
    SetHandler "proxy:unix:/run/php/php-fpm.sock|fcgi://localhost"
</FilesMatch>
__APACHE__

write_if_changed "$BASE_DIR/supervisord.conf" 0644 <<'__SUPERVISORD__'
[unix_http_server]
file=/run/supervisor.sock
chmod=0700

[supervisord]
nodaemon=true
user=root
logfile=/dev/null
logfile_maxbytes=0
pidfile=/run/supervisord.pid
loglevel=warn

[rpcinterface:supervisor]
supervisor.rpcinterface_factory = supervisor.rpcinterface:make_main_rpcinterface

[supervisorctl]
serverurl=unix:///run/supervisor.sock

[program:php-fpm]
command=/bin/sh -c "unset TUNNEL_TOKEN; exec php-fpm --nodaemonize"
priority=10
autostart=true
autorestart=true
stopsignal=QUIT
redirect_stderr=true
stdout_logfile=/dev/stdout
stdout_logfile_maxbytes=0

[program:cloudflared]
command=cloudflared tunnel --no-autoupdate --metrics 127.0.0.1:20241 run
user=cloudflared
environment=HOME="/tmp"
priority=30
autostart=true
autorestart=true
startsecs=5
startretries=10
redirect_stderr=true
stdout_logfile=/dev/stdout
stdout_logfile_maxbytes=0

[program:glpi-cron]
command=/bin/sh -c "unset TUNNEL_TOKEN; while true; do php /var/www/glpi/front/cron.php; sleep 60; done"
user=www-data
priority=40
autostart=true
autorestart=true
redirect_stderr=true
stdout_logfile=/dev/stdout
stdout_logfile_maxbytes=0

[program:cloudflared-updater]
command=/usr/local/bin/cloudflared-updater.sh
user=root
priority=50
autostart=true
autorestart=true
redirect_stderr=true
stdout_logfile=/dev/stdout
stdout_logfile_maxbytes=0

[include]
files = /etc/supervisor.d/*.ini
__SUPERVISORD__

write_if_changed "$BASE_DIR/cloudflared-updater.sh" 0755 <<'__CFUPDATER__'
#!/bin/sh
unset TUNNEL_TOKEN
export HOME=/tmp
BIN="${CLOUDFLARED_BIN:-/usr/local/bin/cloudflared}"
log() { echo "[cloudflared-updater] $*"; }

restart_cf() {
  if [ -S /run/supervisor.sock ] && command -v supervisorctl >/dev/null 2>&1; then
    supervisorctl -c /etc/supervisord.conf restart cloudflared >/dev/null 2>&1 && return 0
  fi
  pkill -x cloudflared 2>/dev/null || true
}

wait_cf_ready() {
  for _ in $(seq 1 30); do
    sleep 5
    if pgrep -x cloudflared >/dev/null 2>&1 && curl -fsS -o /dev/null http://127.0.0.1:20241/ready 2>/dev/null; then
      return 0
    fi
  done
  return 1
}

if [ "${CLOUDFLARED_AUTOUPDATE:-true}" != "true" ]; then
  log "Autoactualizacion desactivada (CLOUDFLARED_AUTOUPDATE=false); version fija: $($BIN --version 2>/dev/null | head -n 1)"
  while :; do sleep 86400; done
fi

sleep "${CF_UPDATE_FIRST_DELAY:-120}"
while :; do
  before="$($BIN --version 2>/dev/null | head -n 1)"
  cp -p "$BIN" "$BIN.prev" 2>/dev/null || true
  rc=0
  out="$($BIN update 2>&1)" || rc=$?
  case "$rc" in
    0)
      log "cloudflared esta al dia: $before"
      ;;
    11)
      log "actualizado: $before -> $($BIN --version 2>/dev/null | head -n 1); reiniciando el tunel"
      restart_cf
      if wait_cf_ready; then
        log "el tunel esta listo con la version nueva"
      elif [ -f "$BIN.prev" ]; then
        log "el tunel NO vuelve a estar listo con la version nueva; restaurando la anterior"
        mv -f "$BIN.prev" "$BIN"
        restart_cf
        if wait_cf_ready; then
          log "rollback completado: el tunel vuelve a estar listo con la version anterior"
        else
          log "AVISO: tras el rollback el tunel aun no responde en /ready; supervisord seguira reintentando"
        fi
      fi
      ;;
    *)
      log "no se pudo comprobar/actualizar (codigo $rc): $out"
      ;;
  esac
  sleep "${CF_UPDATE_INTERVAL:-43200}"
done
__CFUPDATER__

write_if_changed "$BASE_DIR/entrypoint.sh" 0755 <<'__ENTRYPOINT__'
#!/bin/bash
set -Eeuo pipefail
log()  { echo "[entrypoint] $*"; }
fail() { echo "[entrypoint] ERROR: $*" >&2; exit 1; }
hold_on_fatal_failure() {
  echo "[entrypoint] ERROR: $*" >&2
  touch /tmp/.migration-failed 2>/dev/null || true
  log "ESTADO EN ESPERA (sleep infinity) tras fallo fatal para evitar bucles de reintentos; revisa logs y reinicia manualmente tras corregir"
  exec sleep infinity
}
rm -f /tmp/.migration-failed 2>/dev/null || true
for v in DB_HOST MYSQL_DATABASE MYSQL_USER MYSQL_PASSWORD TUNNEL_TOKEN GLPI_URL GLPI_ADMIN_USER; do
  [ -n "${!v:-}" ] || fail "falta la variable $v"
done
GLPI_ADMIN_PASSWORD="${GLPI_ADMIN_PASSWORD:-}"
[ -z "$GLPI_ADMIN_PASSWORD" ] || [ "${#GLPI_ADMIN_PASSWORD}" -ge 12 ] || fail "GLPI_ADMIN_PASSWORD necesita al menos 12 caracteres (o dejarla vacia tras la instalacion inicial)"
case "$GLPI_URL" in https://*) ;; *) fail "GLPI_URL debe empezar por https://" ;; esac
export GLPI_URL="${GLPI_URL%/}" GLPI_LANG="${GLPI_LANG:-es_ES}" WEB_SERVER="${WEB_SERVER:-caddy}" TZ="${TZ:-Europe/Madrid}"
case "$WEB_SERVER" in caddy|nginx|apache) ;; *) fail "WEB_SERVER no valido: $WEB_SERVER" ;; esac
glpi_console() { su-exec www-data php /var/www/glpi/bin/console "$@"; }

_split_ver() {
  local raw="${1%%@*}"
  local base pre
  if [[ "$raw" =~ ^([0-9]+(\.[0-9]+)*)-(.+)$ ]]; then
    base="${BASH_REMATCH[1]}"
    pre="${BASH_REMATCH[3]}"
  else
    base="$raw"
    pre=""
  fi
  printf '%s|%s\n' "$base" "$pre"
}

_is_pre_tag() {
  local p
  p="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"
  [[ "$p" =~ ^(alpha|beta|rc|dev|preview|pre|snapshot|nightly)([0-9._-].*)?$ ]]
}

version_lt() {
  local b1 p1 b2 p2 s1 s2 pre1=0 pre2=0
  IFS='|' read -r b1 p1 <<< "$(_split_ver "$1")"
  IFS='|' read -r b2 p2 <<< "$(_split_ver "$2")"
  if [ "$b1" != "$b2" ]; then
    [ "$(printf '%s\n%s\n' "$b1" "$b2" | sort -V | head -n 1)" = "$b1" ]
    return $?
  fi
  [ -n "$p1" ] && _is_pre_tag "$p1" && pre1=1
  [ -n "$p2" ] && _is_pre_tag "$p2" && pre2=1
  if [ "$pre1" -eq 1 ] && [ "$pre2" -eq 0 ]; then
    return 0
  fi
  if [ "$pre1" -eq 0 ] && [ "$pre2" -eq 1 ]; then
    return 1
  fi
  if [ "$pre1" -eq 1 ] && [ "$pre2" -eq 1 ]; then
    s1="${p1//-/.}"
    s2="${p2//-/.}"
    [ "$s1" != "$s2" ] && [ "$(printf '%s\n%s\n' "$s1" "$s2" | sort -V | head -n 1)" = "$s1" ]
    return $?
  fi
  return 1
}

configure_php_timezone() {
  if ! [[ "$TZ" =~ ^[A-Za-z0-9_+/-]+$ ]] || [ ! -e "/usr/share/zoneinfo/$TZ" ]; then
    log "Aviso: TZ='$TZ' no es una zona horaria valida; se usa UTC"
    TZ=UTC
    export TZ
  fi
  printf 'date.timezone = "%s"\n' "$TZ" > /usr/local/etc/php/conf.d/zz-timezone.ini
  chmod 0644 /usr/local/etc/php/conf.d/zz-timezone.ini
}

apply_egress_firewall() {
  local sysnet="${SYS_NET_DIR:-/sys/class/net}" route="${ROUTE_FILE:-/proc/net/route}"
  local ipt=iptables ipt6 ext_if iface net entry rules p ns _k _rest
  local -a entries=()
  if ! "$ipt" -w -S OUTPUT >/dev/null 2>&1; then
    if command -v iptables-legacy >/dev/null 2>&1 && iptables-legacy -w -S OUTPUT >/dev/null 2>&1; then
      ipt=iptables-legacy
    else
      fail "iptables no funciona en el contenedor (falta NET_ADMIN o soporte del kernel); no se arranca sin aislamiento"
    fi
  fi
  ext_if="$(awk 'NR>1 && $2=="00000000" && $8=="00000000" {print $1; exit}' "$route")"
  [ -n "$ext_if" ] || fail "no se encontro la interfaz con ruta por defecto; no se arranca sin aislamiento"

  "$ipt" -w -N GLPI_EGRESS 2>/dev/null || "$ipt" -w -F GLPI_EGRESS
  "$ipt" -w -A GLPI_EGRESS -o lo -j ACCEPT
  for p in "$sysnet"/*; do
    iface="${p##*/}"
    if [ "$iface" != lo ] && [ "$iface" != "$ext_if" ]; then
      "$ipt" -w -A GLPI_EGRESS -o "$iface" -j ACCEPT
    fi
  done
  if [ -n "${EGRESS_ALLOW:-}" ]; then
    IFS=',' read -r -a entries <<< "$EGRESS_ALLOW"
    for entry in "${entries[@]}"; do
      entry="${entry//[[:space:]]/}"
      [ -n "$entry" ] || continue
      "$ipt" -w -A GLPI_EGRESS -o "$ext_if" -d "$entry" -j ACCEPT
    done
  fi
  # DNS: se permite solo el puerto 53 hacia los resolvers que el runtime ha configurado en resolv.conf (p. ej. aardvark-dns
  # de Podman en la puerta de enlace de la red); el 127.0.0.11 de Docker ya viaja por lo.
  if [ -r /etc/resolv.conf ]; then
    while read -r _k ns _rest; do
      [ "$_k" = nameserver ] || continue
      [[ "$ns" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || continue
      case "$ns" in 127.*) continue ;; esac
      "$ipt" -w -A GLPI_EGRESS -o "$ext_if" -d "$ns" -p udp --dport 53 -j ACCEPT
      "$ipt" -w -A GLPI_EGRESS -o "$ext_if" -d "$ns" -p tcp --dport 53 -j ACCEPT
    done < /etc/resolv.conf
  fi
  for net in 0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 169.254.0.0/16 172.16.0.0/12 192.0.0.0/24 192.168.0.0/16 198.18.0.0/15 224.0.0.0/3; do
    "$ipt" -w -A GLPI_EGRESS -o "$ext_if" -d "$net" -j DROP
  done
  "$ipt" -w -A GLPI_EGRESS -j RETURN
  "$ipt" -w -C OUTPUT -j GLPI_EGRESS 2>/dev/null || "$ipt" -w -I OUTPUT 1 -j GLPI_EGRESS

  ipt6="${ipt/iptables/ip6tables}"
  if command -v "$ipt6" >/dev/null 2>&1 && "$ipt6" -w -S OUTPUT >/dev/null 2>&1; then
    "$ipt6" -w -F OUTPUT
    "$ipt6" -w -I OUTPUT 1 -o lo -j ACCEPT
    "$ipt6" -w -P OUTPUT DROP
    "$ipt6" -w -S OUTPUT | grep -q -- '-P OUTPUT DROP' || fail "no se pudo aplicar politica DROP en salida IPv6"
  else
    log "Aviso: $ipt6 no disponible o sin soporte IPv6 en el kernel; se omite bloque IPv6"
  fi

  rules="$("$ipt" -w -S GLPI_EGRESS)"
  grep -qE -- '-d 192\.168\.0\.0/16.* -j DROP' <<< "$rules" || fail "el firewall de salida no quedo aplicado; no se arranca"
  rules="$("$ipt" -w -S OUTPUT)"
  grep -q -- '-j GLPI_EGRESS' <<< "$rules" || fail "el firewall de salida no esta enganchado a OUTPUT; no se arranca"
  log "Firewall de salida activo (${ipt}): solo Internet IPv4 por ${ext_if}; LAN permitida: ${EGRESS_ALLOW:-ninguna}"
}

fix_perms() {
  local d
  mkdir -p /etc/glpi /var/lib/glpi /var/log/glpi /var/lib/glpi/marketplace /var/www/glpi/plugins /etc/supervisor.d
  # Directorios de trabajo de GLPI: tras restaurar un backup (que excluye _cache/_tmp/_sessions) o en volumenes nuevos
  for d in _cache _cron _dumps _graphs _lock _pictures _plugins _rss _sessions _tmp _uploads _inventories; do
    mkdir -p "/var/lib/glpi/$d"
  done
  chown www-data:www-data /etc/glpi /var/lib/glpi /var/log/glpi /var/lib/glpi/marketplace /var/www/glpi/plugins
  find /etc/glpi \( ! -user www-data -o ! -group www-data \) -exec chown www-data:www-data {} +
  find /var/www/glpi/plugins \( ! -user www-data -o ! -group www-data \) -exec chown www-data:www-data {} +
  if [ ! -e /var/lib/glpi/.glpi-permissions-fixed ] || find /var/lib/glpi -maxdepth 3 \( ! -user www-data -o ! -group www-data \) -print -quit | grep -q .; then
    find /var/lib/glpi \( ! -user www-data -o ! -group www-data \) -exec chown www-data:www-data {} +
    touch /var/lib/glpi/.glpi-permissions-fixed
    chown www-data:www-data /var/lib/glpi/.glpi-permissions-fixed
  fi
  chmod 0750 /etc/glpi /var/lib/glpi /var/log/glpi
  find /etc/glpi -type f -exec chmod 0640 {} +
  install -d -o caddy -g caddy -m 0700 /tmp/caddy 2>/dev/null || mkdir -p /tmp/caddy
}

write_webserver_supervisor_unit() {
  rm -f /etc/supervisor.d/webserver.ini
  case "$WEB_SERVER" in
    caddy)
      cat > /etc/supervisor.d/webserver.ini <<'EOF'
[program:webserver]
command=/bin/sh -c "unset TUNNEL_TOKEN; exec caddy run --config /etc/caddy/Caddyfile --adapter caddyfile"
user=caddy
environment=HOME="/tmp/caddy",XDG_DATA_HOME="/tmp/caddy/data",XDG_CONFIG_HOME="/tmp/caddy/config"
priority=20
autostart=true
autorestart=true
redirect_stderr=true
stdout_logfile=/dev/stdout
stdout_logfile_maxbytes=0
EOF
      ;;
    nginx)
      mkdir -p /run/nginx
      cat > /etc/supervisor.d/webserver.ini <<'EOF'
[program:webserver]
command=/bin/sh -c "unset TUNNEL_TOKEN; exec nginx -g 'daemon off;'"
user=root
priority=20
autostart=true
autorestart=true
redirect_stderr=true
stdout_logfile=/dev/stdout
stdout_logfile_maxbytes=0
EOF
      ;;
    apache)
      mkdir -p /run/apache2
      chown -R apache:apache /run/apache2 2>/dev/null || true
      cat > /etc/supervisor.d/webserver.ini <<'EOF'
[program:webserver]
command=/bin/sh -c "unset TUNNEL_TOKEN; exec httpd -D FOREGROUND -f /etc/apache2/httpd.conf"
user=root
priority=20
autostart=true
autorestart=true
redirect_stderr=true
stdout_logfile=/dev/stdout
stdout_logfile_maxbytes=0
EOF
      ;;
  esac
}

configure_proxy() {
  local managed=/etc/glpi/local_define.autoinstaller.php local=/etc/glpi/local_define.php
  cat > "$managed" <<'PHP'
<?php
// Generated by GLPI autoinstaller: trust only local cloudflared/webserver peers.
if (!defined('GLPI_TRUSTED_REVERSE_PROXIES')) define('GLPI_TRUSTED_REVERSE_PROXIES', ['127.0.0.1', '::1']);
if (!defined('GLPI_REVERSE_PROXY_HEADERS')) define('GLPI_REVERSE_PROXY_HEADERS', ['X-Forwarded-For']);
PHP
  chown www-data:www-data "$managed"; chmod 0640 "$managed"
  if [ ! -f "$local" ]; then
    printf '<?php\nrequire_once __DIR__ . "/local_define.autoinstaller.php";\n' > "$local"
    chown www-data:www-data "$local"; chmod 0640 "$local"
  elif ! grep -q 'local_define.autoinstaller.php' "$local"; then
    cp -p "$local" "$local.pre-autoinstaller"
    if grep -q '?>' "$local"; then printf '\n<?php require_once __DIR__ . "/local_define.autoinstaller.php"; ?>\n' >> "$local"; else printf '\nrequire_once __DIR__ . "/local_define.autoinstaller.php";\n' >> "$local"; fi
  fi
}

sync_glpi_url() {
  php <<'PHP'
<?php
mysqli_report(MYSQLI_REPORT_ERROR | MYSQLI_REPORT_STRICT);
$db = new mysqli(getenv('DB_HOST'), getenv('MYSQL_USER'), getenv('MYSQL_PASSWORD'), getenv('MYSQL_DATABASE'));
$db->set_charset('utf8mb4');
$url = (string)getenv('GLPI_URL');
$st = $db->prepare("INSERT INTO glpi_configs (context,name,value) VALUES ('core','url_base',?) ON DUPLICATE KEY UPDATE value=VALUES(value)");
$st->bind_param('s', $url);
$st->execute();
PHP
}

provision_admin() {
  php <<'PHP'
<?php
mysqli_report(MYSQLI_REPORT_ERROR | MYSQLI_REPORT_STRICT);
$db = new mysqli(getenv('DB_HOST'), getenv('MYSQL_USER'), getenv('MYSQL_PASSWORD'), getenv('MYSQL_DATABASE'));
$db->set_charset('utf8mb4');
$admin = (string)getenv('GLPI_ADMIN_USER');
$pass  = (string)getenv('GLPI_ADMIN_PASSWORD');
$url   = (string)getenv('GLPI_URL');
if (strlen($pass) < 12) {
  fwrite(STDERR, "GLPI_ADMIN_PASSWORD esta vacia o tiene menos de 12 caracteres; no se puede provisionar el administrador.\n");
  exit(1);
}

// Localizar perfil Super-Admin de forma explicita antes de tocar ningun usuario
$res = $db->query("SELECT id FROM glpi_profiles WHERE name='Super-Admin' LIMIT 1");
$profRow = $res ? $res->fetch_row() : null;
if (!$profRow) {
  fwrite(STDERR, "No se encontro el perfil Super-Admin en glpi_profiles; abortando provision para no bloquear acceso.\n");
  exit(1);
}
$superAdminProfileId = (int)$profRow[0];

// Estado de la cuenta con el nombre deseado y de la cuenta 'glpi' de fabrica.
// Codigo de salida 3 = la instancia ya estaba provisionada: no se modifica nada.
$st = $db->prepare('SELECT id FROM glpi_users WHERE name=? LIMIT 1');
$st->bind_param('s', $admin);
$st->execute();
$existingRow = $st->get_result()->fetch_row();

$default = 'glpi';
$st = $db->prepare('SELECT id, password FROM glpi_users WHERE name=? LIMIT 1');
$st->bind_param('s', $default);
$st->execute();
$glpiRow = $st->get_result()->fetch_row();

function has_super_admin(mysqli $db, int $uid, int $profileId): bool {
  $q = $db->prepare('SELECT id FROM glpi_profiles_users WHERE users_id=? AND profiles_id=? AND entities_id=0 LIMIT 1');
  $q->bind_param('ii', $uid, $profileId);
  $q->execute();
  return (bool)$q->get_result()->fetch_row();
}

if ($glpiRow) {
  if (!password_verify('glpi', (string)$glpiRow[1])) {
    echo "[provision] la cuenta 'glpi' ya no conserva su clave de fabrica: instancia ya provisionada, no se modifica nada.\n";
    exit(3);
  }
  if ($existingRow && (int)$existingRow[0] !== (int)$glpiRow[0]) {
    fwrite(STDERR, "GLPI_ADMIN_USER ('$admin') ya existe y no coincide con la cuenta 'glpi' por defecto; elige otro nombre para evitar apropiarte de una cuenta existente.\n");
    exit(1);
  }
  $id = (int)$glpiRow[0];
} else {
  if (!$existingRow) {
    fwrite(STDERR, "No se encontro el usuario glpi por defecto.\n");
    exit(1);
  }
  $id = (int)$existingRow[0];
  if (has_super_admin($db, $id, $superAdminProfileId)) {
    echo "[provision] la cuenta '$admin' ya existe con Super-Admin y no hay cuenta 'glpi' de fabrica: instancia ya provisionada, no se modifica nada.\n";
    exit(3);
  }
  fwrite(STDERR, "La cuenta '$admin' existe, no hay cuenta 'glpi' de fabrica y no tiene Super-Admin en entidad raiz (0); no se puede provisionar.\n");
  exit(1);
}

// Comprobacion final obligatoria: el usuario destino DEBE tener Super-Admin en entity 0 antes de desactivar el resto
if (!has_super_admin($db, $id, $superAdminProfileId)) {
  fwrite(STDERR, "Verificacion fallida: el usuario destino (id=$id) no tiene asignado el perfil Super-Admin en entidad raiz (0).\n");
  exit(1);
}

// Todo o nada: si el proceso muere a mitad, no queda una cuenta renombrada con las demas de fabrica aun activas.
$db->begin_transaction();

$hash = password_hash($pass, PASSWORD_DEFAULT);
$st = $db->prepare('UPDATE glpi_users SET name=?, password=?, profiles_id=?, entities_id=0, is_active=1, is_deleted=0, date_mod=NOW() WHERE id=?');
$st->bind_param('ssii', $admin, $hash, $superAdminProfileId, $id);
$st->execute();

$random = password_hash(bin2hex(random_bytes(32)), PASSWORD_DEFAULT);
$st = $db->prepare("UPDATE glpi_users SET is_active=0, password=? WHERE id<>? AND LOWER(name) IN ('glpi','post-only','tech','normal')");
$st->bind_param('si', $random, $id);
$st->execute();

$st = $db->prepare("INSERT INTO glpi_configs (context,name,value) VALUES ('core','url_base',?) ON DUPLICATE KEY UPDATE value=VALUES(value)");
$st->bind_param('s', $url);
$st->execute();

$db->commit();
echo "[provision] administrador inicial '$admin' (id=$id, Super-Admin=$superAdminProfileId en entity 0) configurado y verificado.\n";
PHP
}

# Auditoria en CADA arranque: ninguna cuenta de fabrica de GLPI puede seguir activa con su clave conocida cuando
# se levanta el tunel. Codigos: 0 = limpio (o corregido), 2 = hay cuentas expuestas y no existe otro Super-Admin activo.
audit_default_accounts() {
  php <<'PHP'
<?php
mysqli_report(MYSQLI_REPORT_ERROR | MYSQLI_REPORT_STRICT);
$db = new mysqli(getenv('DB_HOST'), getenv('MYSQL_USER'), getenv('MYSQL_PASSWORD'), getenv('MYSQL_DATABASE'));
$db->set_charset('utf8mb4');

$factory = [
  'glpi'      => ['glpi'],
  'post-only' => ['postonly', 'post-only'],
  'tech'      => ['tech'],
  'normal'    => ['normal'],
];

$res = $db->query("SELECT id FROM glpi_profiles WHERE name='Super-Admin' LIMIT 1");
$profRow = $res ? $res->fetch_row() : null;
if (!$profRow) {
  fwrite(STDERR, "[audit] no se encontro el perfil Super-Admin; no se puede auditar.\n");
  exit(1);
}
$superId = (int)$profRow[0];

$exposed = [];
$q = $db->query("SELECT id, name, password FROM glpi_users WHERE is_active=1 AND is_deleted=0 AND LOWER(name) IN ('glpi','post-only','tech','normal')");
while ($row = $q->fetch_row()) {
  $name = strtolower((string)$row[1]);
  $hash = (string)$row[2];
  if ($hash === '' || !isset($factory[$name])) {
    continue;
  }
  foreach ($factory[$name] as $known) {
    if (password_verify($known, $hash)) {
      $exposed[(int)$row[0]] = (string)$row[1];
      break;
    }
  }
}
if (!$exposed) {
  echo "[audit] sin cuentas de fabrica activas con clave conocida.\n";
  exit(0);
}

$ids = implode(',', array_map('intval', array_keys($exposed)));
$sql = "SELECT COUNT(DISTINCT u.id) FROM glpi_users u JOIN glpi_profiles_users pu ON pu.users_id=u.id "
     . "WHERE pu.profiles_id=$superId AND pu.entities_id=0 AND u.is_active=1 AND u.is_deleted=0 AND u.id NOT IN ($ids)";
$safe = (int)$db->query($sql)->fetch_row()[0];
if ($safe < 1) {
  fwrite(STDERR, "[audit] cuentas de fabrica activas con clave conocida (" . implode(', ', $exposed) . ") y no hay otro Super-Admin activo.\n");
  exit(2);
}

$db->begin_transaction();
$random = password_hash(bin2hex(random_bytes(32)), PASSWORD_DEFAULT);
$st = $db->prepare('UPDATE glpi_users SET is_active=0, password=?, date_mod=NOW() WHERE id=?');
foreach ($exposed as $id => $name) {
  $st->bind_param('si', $random, $id);
  $st->execute();
  echo "[audit] cuenta de fabrica '$name' (id=$id) desactivada y con clave rotada.\n";
}
$db->commit();
exit(0);
PHP
}

run_account_audit() {
  local rc=0 prov=0
  audit_default_accounts || rc=$?
  case "$rc" in
    0) return 0 ;;
    2)
      log "Hay cuentas de fabrica expuestas y ningun otro administrador activo: se intenta provisionar el administrador inicial."
      provision_admin || prov=$?
      [ "$prov" -eq 0 ] || hold_on_fatal_failure "Cuentas de fabrica expuestas y no se pudo provisionar el administrador (codigo $prov). Define GLPI_ADMIN_USER y GLPI_ADMIN_PASSWORD (>= 12 caracteres) en .env y vuelve a desplegar. No se levanta el tunel."
      rc=0
      audit_default_accounts || rc=$?
      [ "$rc" -eq 0 ] || hold_on_fatal_failure "La auditoria de cuentas de fabrica sigue fallando tras provisionar (codigo $rc). No se levanta el tunel."
      ;;
    *)
      hold_on_fatal_failure "La auditoria de cuentas de fabrica fallo (codigo $rc). No se levanta el tunel."
      ;;
  esac
}

db_ready() {
  php <<'PHP'
<?php
mysqli_report(MYSQLI_REPORT_OFF);
$m = @new mysqli(getenv('DB_HOST'), getenv('MYSQL_USER'), getenv('MYSQL_PASSWORD'), getenv('MYSQL_DATABASE'));
exit($m->connect_errno ? 1 : 0);
PHP
}

db_installed() {
  php <<'PHP'
<?php
mysqli_report(MYSQLI_REPORT_OFF);
$m = @new mysqli(getenv('DB_HOST'), getenv('MYSQL_USER'), getenv('MYSQL_PASSWORD'), getenv('MYSQL_DATABASE'));
if ($m->connect_errno) exit(2);
$r = $m->query("SHOW TABLES LIKE 'glpi_configs'");
exit(($r && $r->num_rows > 0) ? 0 : 1);
PHP
}

db_glpi_version() {
  php <<'PHP'
<?php
mysqli_report(MYSQLI_REPORT_OFF);
$m = @new mysqli(getenv('DB_HOST'), getenv('MYSQL_USER'), getenv('MYSQL_PASSWORD'), getenv('MYSQL_DATABASE'));
if ($m->connect_errno) exit(1);
$r = $m->query("SELECT value FROM glpi_configs WHERE context='core' AND name='version' LIMIT 1");
if ($r && ($row = $r->fetch_row())) { echo $row[0]; exit(0); }
exit(1);
PHP
}

apply_egress_firewall
configure_php_timezone
fix_perms
configure_proxy
write_webserver_supervisor_unit

log "Esperando a la base de datos (${DB_HOST})..."
for i in $(seq 1 60); do
  if db_ready; then break; fi
  [ "$i" -lt 60 ] || fail "La base de datos no responde o las credenciales en .env no coinciden tras 3 minutos"
  sleep 3
done

NEEDS_ADMIN_PROVISION=0
FRESH_INSTALL_NOW=0
db_state=0
db_installed || db_state=$?
case "$db_state" in
  0)
    [ -f /etc/glpi/config_db.php ] || hold_on_fatal_failure "La BD existe pero falta /etc/glpi/config_db.php; restaura el volumen config"
    if [ -e /etc/glpi/.provision-blocked ]; then
      hold_on_fatal_failure "La provision inicial quedo bloqueada: tras una instalacion nueva la cuenta 'glpi' no conservaba la clave de fabrica esperada (posible cambio en la version de GLPI). Verifica el estado de usuarios y, despues, borra DATA_DIR/config/.provision-blocked y .initial-install-pending, o despliega en modo clean"
    fi
    if [ -e /etc/glpi/.initial-install-pending ]; then
      log "Detectado /etc/glpi/.initial-install-pending de una instalacion inicial interrumpida; se reintentara provision_admin (solo sobre cuentas de fabrica sin modificar)."
      NEEDS_ADMIN_PROVISION=1
    fi
    db_ver="$(db_glpi_version || true)"
    if [ -n "$db_ver" ] && [ -n "${GLPI_VERSION:-}" ] && version_lt "$GLPI_VERSION" "$db_ver"; then
      hold_on_fatal_failure "La BD ya esta en GLPI '$db_ver' y el contenedor tiene '$GLPI_VERSION'. Actualiza GLPI_VERSION en .env; no se permite downgrade."
    fi
    update_args=(--no-interaction)
    if [ "${GLPI_DB_SKIP_CHECKS:-false}" = true ]; then
      update_args+=(--skip-db-checks)
      log "Aplicando migraciones SIN comprobar la integridad del esquema (GLPI_DB_SKIP_CHECKS=true)"
    else
      log "Aplicando migraciones; si db:update falla, el contenedor quedara en espera sin reintentar"
    fi
    rc=0
    glpi_console db:update "${update_args[@]}" || rc=$?
    if [ "$rc" -ne 0 ]; then
      log "db:update fallo (codigo $rc). Diferencias de esquema respecto a la version instalada (- falta en tu BD, + sobra en tu BD):"
      glpi_console db:check_schema_integrity --no-interaction || true
      hold_on_fatal_failure "GLPI no arranca con la BD a medias. Si las diferencias son inocuas (p. ej. collations), pon GLPI_DB_SKIP_CHECKS=true en el .env y relanza el instalador; el backup previo esta en DATA_DIR/backups"
    fi
    if [ "$NEEDS_ADMIN_PROVISION" -eq 0 ]; then
      sync_glpi_url
    fi
    ;;
  1)
    log "Primera instalacion de GLPI (idioma ${GLPI_LANG})..."
    touch /etc/glpi/.initial-install-pending
    chown www-data:www-data /etc/glpi/.initial-install-pending
    chmod 0640 /etc/glpi/.initial-install-pending
    extra=()
    if [ -f /etc/glpi/config_db.php ]; then extra+=(--reconfigure --force); fi
    if ! glpi_console db:install --no-interaction --db-host="$DB_HOST" --db-name="$MYSQL_DATABASE" \
      --db-user="$MYSQL_USER" --db-password="$MYSQL_PASSWORD" --default-language="$GLPI_LANG" "${extra[@]}"; then
      hold_on_fatal_failure "Fallo durante db:install; revisa los logs y la configuracion de la BD"
    fi
    NEEDS_ADMIN_PROVISION=1
    FRESH_INSTALL_NOW=1
    ;;
  *)
    fail "Error al consultar el estado de la base de datos (codigo $db_state); revisa credenciales y red interna"
    ;;
esac

if [ "$NEEDS_ADMIN_PROVISION" -eq 1 ]; then
  log 'Finalizando provision inicial del administrador.'
  prov_rc=0
  provision_admin || prov_rc=$?
  case "$prov_rc" in
    0)
      ;;
    3)
      if [ "$FRESH_INSTALL_NOW" -eq 1 ]; then
        touch /etc/glpi/.provision-blocked
        hold_on_fatal_failure "Tras una instalacion nueva la cuenta 'glpi' no conserva la clave de fabrica esperada (posible cambio en la version de GLPI); no se continua para no dejar la instancia sin administrador provisionado. Revisa los usuarios y consulta DATA_DIR/config/.provision-blocked"
      fi
      log "La instancia ya estaba provisionada (marcador obsoleto); se limpia el marcador y se continua sin tocar usuarios."
      sync_glpi_url
      ;;
    *)
      hold_on_fatal_failure "Fallo la provision inicial del administrador (codigo $prov_rc); corrige GLPI_ADMIN_USER/GLPI_ADMIN_PASSWORD en .env y vuelve a desplegar"
      ;;
  esac
  rm -f /etc/glpi/.initial-install-pending
fi

run_account_audit

if [ -n "${GLPI_VERSION:-}" ]; then
  printf '%s\n' "$GLPI_VERSION" > /etc/glpi/.installed_glpi_version
  chown www-data:www-data /etc/glpi/.installed_glpi_version
  chmod 0640 /etc/glpi/.installed_glpi_version
fi

find /var/lib/glpi/_cache -mindepth 1 -delete 2>/dev/null || true
unset MYSQL_PASSWORD GLPI_ADMIN_PASSWORD

log "Servidor web seleccionado: $WEB_SERVER (TZ=$TZ). Retirando NET_ADMIN/SETPCAP y arrancando supervisord..."
exec setpriv --bounding-set=-net_admin,-setpcap --inh-caps=-net_admin,-setpcap supervisord -n -c /etc/supervisord.conf
__ENTRYPOINT__

write_if_changed "$BASE_DIR/db-init/01-timezones.sh" 0755 <<'__TZ__'
#!/bin/bash
# Carga las zonas horarias de MySQL/MariaDB (solo si aun no estan cargadas) y concede su lectura al usuario de GLPI.
# Se ejecuta en la primera inicializacion y es idempotente: el instalador la vuelve a lanzar en instancias existentes.
set -eo pipefail
echo "[init] Cargando zonas horarias para GLPI..."
CNF="$(mktemp /tmp/.mycnf.XXXXXX)"
trap 'rm -f "$CNF"' EXIT
chmod 0600 "$CNF"
printf '[client]\nuser=root\npassword=%s\n' "${MYSQL_ROOT_PASSWORD}" > "$CNF"

if command -v mariadb-tzinfo-to-sql >/dev/null 2>&1 && command -v mariadb >/dev/null 2>&1; then
  CLI=mariadb
  LOADER=mariadb-tzinfo-to-sql
elif command -v mysql_tzinfo_to_sql >/dev/null 2>&1 && command -v mysql >/dev/null 2>&1; then
  CLI=mysql
  LOADER=mysql_tzinfo_to_sql
else
  echo "[init] Aviso: herramienta de zonas horarias no encontrada en este motor" >&2
  exit 0
fi

count="$("$CLI" --defaults-extra-file="$CNF" -N -B -e 'SELECT COUNT(*) FROM mysql.time_zone_name' 2>/dev/null || echo 0)"
if [ "${count:-0}" = "0" ]; then
  "$LOADER" /usr/share/zoneinfo | "$CLI" --defaults-extra-file="$CNF" mysql
else
  echo "[init] Zonas horarias ya cargadas ($count); solo se verifica el permiso."
fi
"$CLI" --defaults-extra-file="$CNF" -e \
  "GRANT SELECT ON mysql.time_zone_name TO '${MYSQL_USER}'@'%'; FLUSH PRIVILEGES;"
__TZ__

write_backup_script
write_restore_script

BUILD_FP="$(compute_build_fingerprint)"
IMAGE_TAG="glpi-stack:${PROJECT_NAME}-${WEB_SERVER}-${GLPI_VERSION}-php${PHP_VERSION}-${BUILD_FP}"

write_if_changed "$BASE_DIR/docker-compose.yml" 0644 <<__COMPOSE__
name: \${PROJECT_NAME:?falta PROJECT_NAME}

services:
  glpi:
    build:
      context: .
      target: glpi-app
      args:
        PROJECT_NAME: \${PROJECT_NAME:?falta PROJECT_NAME}
        WEB_SERVER: \${WEB_SERVER:-caddy}
        PHP_VERSION: \${PHP_VERSION:-8.5}
        PHP_BASE_IMAGE: ${PHP_BASE_IMAGE}
        GLPI_VERSION: \${GLPI_VERSION:-12.0.2}
        GLPI_SHA256: \${GLPI_SHA256:-}
        CLOUDFLARED_VERSION: \${CLOUDFLARED_VERSION:-latest}
        CLOUDFLARED_SHA256: \${CLOUDFLARED_SHA256:-}
        BUILD_REFRESH: \${BUILD_REFRESH:-0}
    image: ${IMAGE_TAG}
    container_name: \${PROJECT_NAME}_app
    restart: unless-stopped
    init: true
    stop_grace_period: 60s
    depends_on:
      db:
        condition: service_healthy
    environment:
      TZ: \${TZ:-Europe/Madrid}
      DB_HOST: db
      WEB_SERVER: \${WEB_SERVER:-caddy}
      GLPI_VERSION: \${GLPI_VERSION:-12.0.2}
      MYSQL_DATABASE: \${MYSQL_DATABASE:?falta MYSQL_DATABASE}
      MYSQL_USER: \${MYSQL_USER:?falta MYSQL_USER}
      MYSQL_PASSWORD: \${MYSQL_PASSWORD:?falta MYSQL_PASSWORD}
      TUNNEL_TOKEN: \${TUNNEL_TOKEN:?falta TUNNEL_TOKEN}
      GLPI_URL: \${GLPI_URL:?falta GLPI_URL}
      GLPI_LANG: \${GLPI_LANG:-es_ES}
      GLPI_ADMIN_USER: \${GLPI_ADMIN_USER:?falta GLPI_ADMIN_USER}
      GLPI_ADMIN_PASSWORD: \${GLPI_ADMIN_PASSWORD:-}
      CLOUDFLARED_AUTOUPDATE: \${CLOUDFLARED_AUTOUPDATE:-true}
      EGRESS_ALLOW: \${EGRESS_ALLOW:-}
      GLPI_DB_SKIP_CHECKS: \${GLPI_DB_SKIP_CHECKS:-false}
    volumes:
      - \${DATA_DIR:?falta DATA_DIR}/config:/etc/glpi
      - \${DATA_DIR:?falta DATA_DIR}/files:/var/lib/glpi
      - \${DATA_DIR:?falta DATA_DIR}/logs:/var/log/glpi
      - \${DATA_DIR:?falta DATA_DIR}/plugins:/var/www/glpi/plugins
    tmpfs:
      - /tmp:mode=1777,size=256m
    security_opt:
      - no-new-privileges:true
    cap_drop:
      - ALL
    cap_add:
      - CHOWN
      - DAC_OVERRIDE
      - FOWNER
      - SETUID
      - SETGID
      - KILL
      - NET_ADMIN
      - SETPCAP
    networks:
      - internal
      - egress
    logging:
      driver: json-file
      options:
        max-size: "10m"
        max-file: "5"
${DNS_YAML}

  db:
    image: ${DB_IMAGE}
    container_name: \${PROJECT_NAME}_db
    restart: unless-stopped
    stop_grace_period: 120s
    environment:
      TZ: \${TZ:-Europe/Madrid}
      MYSQL_ROOT_PASSWORD: \${MYSQL_ROOT_PASSWORD:?falta MYSQL_ROOT_PASSWORD}
      MARIADB_ROOT_PASSWORD: \${MYSQL_ROOT_PASSWORD:?falta MYSQL_ROOT_PASSWORD}
      MYSQL_DATABASE: \${MYSQL_DATABASE}
      MYSQL_USER: \${MYSQL_USER}
      MYSQL_PASSWORD: \${MYSQL_PASSWORD}
      MARIADB_AUTO_UPGRADE: "1"
    volumes:
      - ${DB_DATA_DIR}:/var/lib/mysql
      - ./db-init:/docker-entrypoint-initdb.d:ro
    networks:
      - internal
    logging:
      driver: json-file
      options:
        max-size: "10m"
        max-file: "5"
    healthcheck:
      test: ${DB_HEALTHCHECK_JSON}
      interval: 10s
      timeout: 5s
      retries: 12
      start_period: 40s

networks:
  internal:
    name: \${PROJECT_NAME}_internal
    driver: bridge
    internal: true
  egress:
    name: \${PROJECT_NAME}_egress
    driver: bridge
__COMPOSE__

chown root:root "$BASE_DIR/.env"
chmod 0600 "$BASE_DIR/.env"
chmod 0755 "$BASE_DIR/db-init"
if [ "$BASE_DIR" = "/root" ]; then
  warn "BASE_DIR es /root; se mantiene 0700 sobre /root (usa un subdirectorio dedicado como /root/glpi en produccion)."
else
  chmod o+x "$BASE_DIR"
fi

if [ "$REGEN_NEEDED" -eq 1 ]; then
  msg "Ficheros del stack actualizados (snapshot previo + .env guardado en $SNAPSHOT_DIR)"
else
  msg "Sin cambios en plantillas del stack; reutilizando ficheros existentes"
fi

msg "Validando compose para el proyecto '$PROJECT_NAME' ($ENGINE_BIN)"
cd "$BASE_DIR"
"${COMPOSE_CMD[@]}" --project-name "$PROJECT_NAME" --env-file "$ENV_FILE" config --quiet || fail "compose config detecto errores"

# Validaciones previas al build/backup en modo update (antes de tocar imagenes o detener nada)
if [ "$DEPLOY_MODE" = update ]; then
  if [ "$MISSING_INSTALLED_DB_META" -eq 1 ]; then
    warn "No existe metadato fiable de version instalada de BD en $DATA_DIR/config/.installed_db (ni pudo inferirse desde ficheros de upgrade)."
    if [ -t 0 ]; then
      echo "Configuracion actual en .env: motor=$DB_ENGINE, version=$DB_VERSION (imagen $DB_IMAGE)."
      read -rp "¿Confirma que '${DB_ENGINE}:${DB_VERSION}' corresponde a la BD actual o que deseas registrar este estado como punto de partida? [s/N]: " confirm_meta
      case "${confirm_meta:-}" in
        [sS]|[sS][iI]|[yY]|[yY][eE][sS])
          mkdir -p "$DATA_DIR/config"
          printf 'DB_ENGINE=%s\nDB_VERSION=%s\n' "$DB_ENGINE" "$DB_VERSION" > "$DATA_DIR/config/.installed_db"
          chmod 0640 "$DATA_DIR/config/.installed_db"
          ;;
        *)
          fail "Operacion cancelada por falta de metadato .installed_db confirmado. Crea $DATA_DIR/config/.installed_db o realiza un backup/snapshot manual antes de continuar."
          ;;
      esac
    else
      fail "No existe metadato fiable de version instalada de BD en $DATA_DIR/config/.installed_db en modo no interactivo; crea .installed_db o ejecuta de forma interactiva."
    fi
  fi
  if [ "$DB_UPGRADE_DETECTED" -eq 1 ]; then
    warn "Cambio de version de BD detectado hacia $DB_IMAGE; asegurate de tener ademas snapshot ZFS/dataset antes de subidas mayores."
    if ! "$ENGINE_BIN" inspect "$DB_CONTAINER" >/dev/null 2>&1; then
      fail "El contenedor '$DB_CONTAINER' no existe y se detecto subida de version de BD ($DB_IMAGE). No se crea un contenedor nuevo con imagen distinta antes de respaldar: restaura/levanta la version previa para hacer backup o revisa $DB_DATA_DIR."
    fi
  fi
fi

# Imagen previa de la aplicacion: se identifica por su ID inmutable (el refresco diario puede reconstruir la MISMA etiqueta)
# y se etiqueta aparte ANTES de construir, para que el rollback tenga siempre una referencia recuperable.
PREV_APP_IMAGE=""
PREV_APP_IMAGE_ID=""
ROLLBACK_TAG="glpi-stack:${PROJECT_NAME}-rollback"
if [ "$DEPLOY_MODE" = update ] && "$ENGINE_BIN" inspect "$APP_CONTAINER" >/dev/null 2>&1; then
  PREV_APP_IMAGE_ID="$("$ENGINE_BIN" inspect -f '{{.Image}}' "$APP_CONTAINER" 2>/dev/null || true)"
  if [ -n "$PREV_APP_IMAGE_ID" ] && "$ENGINE_BIN" tag "$PREV_APP_IMAGE_ID" "$ROLLBACK_TAG" >/dev/null 2>&1; then
    PREV_APP_IMAGE="$ROLLBACK_TAG"
  fi
fi

# Construir/descargar imagenes ANTES del backup consistente para minimizar el downtime de glpi
# BUILD_REFRESH invalida la cache de las capas de paquetes/cloudflared/GLPI como maximo una vez al dia con UPDATE_IMAGES=true
# (sin esto, 'latest' y los paquetes apk quedarian congelados en la cache de capas).
if [ "$UPDATE_IMAGES" = true ]; then BUILD_REFRESH="$(date +%Y%m%d)"; else BUILD_REFRESH=0; fi
export BUILD_REFRESH
if [ "$UPDATE_IMAGES" = true ] || ! "$ENGINE_BIN" image inspect "$IMAGE_TAG" >/dev/null 2>&1; then
  msg "Construyendo/actualizando imagenes del stack '$PROJECT_NAME' ($IMAGE_TAG y $DB_IMAGE)"
  if [ "$UPDATE_IMAGES" = true ]; then
    "${COMPOSE_CMD[@]}" --project-name "$PROJECT_NAME" --env-file "$ENV_FILE" build --pull
    "$ENGINE_BIN" pull "$DB_IMAGE" || fail "No se pudo descargar la imagen $DB_IMAGE (UPDATE_IMAGES=true)"
  else
    "${COMPOSE_CMD[@]}" --project-name "$PROJECT_NAME" --env-file "$ENV_FILE" build
  fi
else
  msg "Reutilizando imagen local existente $IMAGE_TAG (huella $BUILD_FP sin cambios, UPDATE_IMAGES=false)"
fi

if [ "$DEPLOY_MODE" = update ]; then
  if "$ENGINE_BIN" inspect "$DB_CONTAINER" >/dev/null 2>&1; then
    msg "Asegurando base de datos existente ($DB_CONTAINER) y creando backup consistente antes de actualizar"
    if ! "$ENGINE_BIN" inspect -f '{{.State.Running}}' "$DB_CONTAINER" 2>/dev/null | grep -q true; then
      "$ENGINE_BIN" start "$DB_CONTAINER" >/dev/null || fail "No se pudo arrancar el contenedor existente '$DB_CONTAINER' para hacer el backup previo"
    fi
    wait_for_service_healthy "$DB_CONTAINER" 60 || {
      "${COMPOSE_CMD[@]}" --project-name "$PROJECT_NAME" --env-file "$ENV_FILE" logs --tail 60 db || true
      fail "La base de datos no responde; no se actualiza sin backup"
    }
    "$BASE_DIR/backup.sh" --consistent --no-restart || fail "El backup fallo; no se actualiza"
  else
    msg "El contenedor '$DB_CONTAINER' no existe y no hay cambio de version de BD; levantando BD con $DB_IMAGE para crear backup previo"
    "${COMPOSE_CMD[@]}" --project-name "$PROJECT_NAME" --env-file "$ENV_FILE" up -d db || fail "No se pudo levantar el servicio 'db' para crear el backup previo"
    wait_for_service_healthy "$DB_CONTAINER" 60 || {
      "${COMPOSE_CMD[@]}" --project-name "$PROJECT_NAME" --env-file "$ENV_FILE" logs --tail 60 db || true
      fail "La base de datos no responde tras levantar 'db'; no se actualiza sin backup"
    }
    "$BASE_DIR/backup.sh" --consistent --no-restart || fail "El backup fallo; no se actualiza"
  fi
fi

rollback_prev_app_if_possible() {
  [ "$DEPLOY_MODE" = update ] || return 0
  # Si glpi ya esta en ejecucion con la imagen nueva puede haber una migracion en curso: recrearlo la interrumpiria
  if [ "$("$ENGINE_BIN" inspect -f '{{.State.Running}}' "$APP_CONTAINER" 2>/dev/null || true)" = true ]; then
    warn "El contenedor 'glpi' ya esta en ejecucion con la imagen nueva (puede haber una migracion en curso); no se hace rollback."
    return 0
  fi
  if "${COMPOSE_CMD[@]}" --project-name "$PROJECT_NAME" --env-file "$ENV_FILE" exec -T glpi test -e /tmp/.migration-failed 2>/dev/null; then
    return 0
  fi
  new_app_id="$("$ENGINE_BIN" image inspect -f '{{.Id}}' "$IMAGE_TAG" 2>/dev/null || true)"
  if [ -n "$PREV_APP_IMAGE" ] && [ "$PREV_APP_IMAGE_ID" != "$new_app_id" ] && "$ENGINE_BIN" image inspect "$PREV_APP_IMAGE" >/dev/null 2>&1; then
    warn "Intentando rollback del servicio 'glpi' a la imagen previa ($PREV_APP_IMAGE)..."
    local rb_compose
    make_tmp
    rb_compose="$TMP_LAST"
    awk -v img="$PREV_APP_IMAGE" '
      /^  glpi:/ { in_glpi=1 }
      in_glpi && /^    image:/ { print "    image: " img; in_glpi=0; next }
      { print }
    ' "$BASE_DIR/docker-compose.yml" > "$rb_compose"
    if "${COMPOSE_CMD[@]}" -f "$rb_compose" --project-name "$PROJECT_NAME" --env-file "$ENV_FILE" up -d --no-build --remove-orphans glpi >/dev/null 2>&1; then
      warn "Rollback aplicado: 'glpi' vuelve a ejecutar la imagen previa ($PREV_APP_IMAGE). El despliegue sigue contando como fallido."
    else
      warn "El rollback a $PREV_APP_IMAGE tambien fallo; revisa el estado del stack manualmente."
    fi
  else
    "${COMPOSE_CMD[@]}" --project-name "$PROJECT_NAME" --env-file "$ENV_FILE" start glpi >/dev/null 2>&1 || true
  fi
}

msg "Deteniendo stack previo '$PROJECT_NAME' (si existia) y arrancando version actualizada"
if ! "${COMPOSE_CMD[@]}" --project-name "$PROJECT_NAME" --env-file "$ENV_FILE" down --remove-orphans; then
  if [ "$DEPLOY_MODE" = update ]; then
    "${COMPOSE_CMD[@]}" --project-name "$PROJECT_NAME" --env-file "$ENV_FILE" start glpi >/dev/null 2>&1 || true
  fi
  fail "No se pudo detener el stack '$PROJECT_NAME'"
fi
if ! "${COMPOSE_CMD[@]}" --project-name "$PROJECT_NAME" --env-file "$ENV_FILE" up -d --remove-orphans; then
  rollback_prev_app_if_possible
  fail "Fallo al arrancar el stack actualizado '$PROJECT_NAME'"
fi
if [ "$DEPLOY_MODE" = clean ] && wait_for_service_healthy "$DB_CONTAINER" 30; then
  mark_mode_update
fi

msg "Esperando a que GLPI ($WEB_SERVER) y el tunel esten listos (timeout ${DEPLOY_TIMEOUT}s)"
ok=""
max_polls=$(( (DEPLOY_TIMEOUT + 4) / 5 ))
for i in $(seq 1 "$max_polls"); do
  if "${COMPOSE_CMD[@]}" --project-name "$PROJECT_NAME" --env-file "$ENV_FILE" exec -T glpi test -e /tmp/.migration-failed 2>/dev/null; then
    "${COMPOSE_CMD[@]}" --project-name "$PROJECT_NAME" --env-file "$ENV_FILE" logs --tail 60 glpi || true
    fail "El contenedor de GLPI entro en espera tras un fallo fatal (migracion/instalacion/downgrade); revisa los logs"
  fi
  if "${COMPOSE_CMD[@]}" --project-name "$PROJECT_NAME" --env-file "$ENV_FILE" exec -T glpi sh -c 'curl -fsS -o /dev/null http://127.0.0.1:8080/ && curl -fsS -o /dev/null http://127.0.0.1:20241/ready' >/dev/null 2>&1; then
    ok=1
    break
  fi
  sleep 5
done
[ -n "$ok" ] || {
  "${COMPOSE_CMD[@]}" --project-name "$PROJECT_NAME" --env-file "$ENV_FILE" logs --tail 60 glpi || true
  # Sin rollback automatico en timeout: una migracion larga en curso podria quedar a medias si se recrea el contenedor
  fail "No respondio en ${DEPLOY_TIMEOUT}s. NO se hizo rollback automatico (glpi sigue ejecutandose; una migracion larga podria seguir en curso). Revisa los logs, espera a que termine y, si hace falta, aumenta DEPLOY_TIMEOUT en .env antes de relanzar (relanzar reinicia el contenedor)"
}

prune_old_app_images "$IMAGE_TAG"
ensure_db_timezones
mark_mode_update

printf 'DB_ENGINE=%s\nDB_VERSION=%s\n' "$DB_ENGINE" "$DB_VERSION" > "$DATA_DIR/config/.installed_db"
chmod 0640 "$DATA_DIR/config/.installed_db"
APP_IMAGE_ID="$("$ENGINE_BIN" image inspect -f '{{.Id}}' "$IMAGE_TAG" 2>/dev/null || true)"
DB_IMAGE_ID="$("$ENGINE_BIN" image inspect -f '{{.Id}}' "$DB_IMAGE" 2>/dev/null || true)"
{
  printf 'DEPLOYED_AT=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  printf 'GLPI_VERSION=%s\nPHP_VERSION=%s\nPHP_BASE_IMAGE=%s\n' "$GLPI_VERSION" "$PHP_VERSION" "$PHP_BASE_IMAGE"
  printf 'DB_ENGINE=%s\nDB_VERSION=%s\nDB_IMAGE=%s\n' "$DB_ENGINE" "$DB_VERSION" "$DB_IMAGE"
  printf 'CLOUDFLARED_VERSION=%s\nCLOUDFLARED_AUTOUPDATE=%s\n' "$CLOUDFLARED_VERSION" "$CLOUDFLARED_AUTOUPDATE"
  printf 'GLPI_SHA256=%s\nCLOUDFLARED_SHA256=%s\n' "$GLPI_SHA256" "$CLOUDFLARED_SHA256"
  printf 'APP_IMAGE=%s\nAPP_IMAGE_ID=%s\nDB_IMAGE_ID=%s\n' "$IMAGE_TAG" "$APP_IMAGE_ID" "$DB_IMAGE_ID"
} > "$DATA_DIR/config/.installed_deployment"
chmod 0640 "$DATA_DIR/config/.installed_deployment"
printf '%s\n' "$PROJECT_NAME" > "$DATA_DIR/.autoinstaller-project"
chmod 0640 "$DATA_DIR/.autoinstaller-project"

echo
echo "=============================================================="
echo " GLPI desplegado correctamente"
echo "  Runtime:      $ENGINE_BIN (${COMPOSE_CMD[*]})"
echo "  Proyecto:     $PROJECT_NAME"
echo "  URL:          $GLPI_URL"
echo "  Datos:        $DATA_DIR (BD en $DB_DATA_DIR)"
echo "  Servidor web: $WEB_SERVER (127.0.0.1:8080)"
echo "  Base datos:   $DB_ENGINE ($DB_IMAGE)"
echo "  Version GLPI: $GLPI_VERSION / PHP $PHP_VERSION"
echo "  Imagen app:   $IMAGE_TAG"
echo
echo " PENDIENTE EN CLOUDFLARE (Zero Trust > Networks > Tunnels):"
echo "  Public hostname -> ${GLPI_URL#https://} | HTTP | 127.0.0.1:8080"
echo
echo " Comandos utiles:"
echo "  Estado:  sudo $0 --status"
echo "  Backup:  sudo $0 --backup-only"
echo "  Live bk: sudo $0 --backup-only --live"
echo "  Timer:   sudo $0 --install-timer"
echo "  Restore: sudo $BASE_DIR/restore.sh latest"
echo "  Re-run:  sudo $0 --no-edit"
echo "  Logs:    sudo ${COMPOSE_CMD[*]} --project-name $PROJECT_NAME -f $BASE_DIR/docker-compose.yml logs -f glpi"
echo "=============================================================="
