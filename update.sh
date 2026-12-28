#!/usr/bin/env bash
# ==============================================================================
# FibraOS — ACTUALIZADOR (solo actualiza; NO instala ni crea contenedores)
# ------------------------------------------------------------------------------
# Trae el código nuevo de GitHub a una instalación de FibraOS que YA existe
# (/opt/fibraos), conservando datos y configuración.
#
# USO (DENTRO del contenedor / host Docker donde corre FibraOS, como root):
#   bash -c "$(curl -fsSL https://raw.githubusercontent.com/maverick0309/fibraos-deploy/main/update.sh)"
#
# Desde el host Proxmox, sin entrar al contenedor:
#   pct exec <CTID> -- bash -c "$(curl -fsSL https://raw.githubusercontent.com/maverick0309/fibraos-deploy/main/update.sh)"
#
# QUÉ CONSERVA (no se toca nunca):
#   - .env  → incluida SECRET_KEY. ⚠️ SECRET_KEY cifra las credenciales de las
#             OLTs: si cambiara, se perderían TODAS. El script nunca la regenera.
#   - .env.traps → TRAPS_KEY (cifra las credenciales de AVISOS de las OLTs) y la
#             contraseña del rol del receptor. Si falta, se crea; si le falta una de sus
#             variables, se añade SOLO esa. Una que ya existe no se toca nunca. Se
#             asegura en cada pasada (también si ya estás al día), salvo con --dry-run.
#   - La base de datos (volumen docker postgres_data).
#
# REQUISITOS: Docker Compose v2, 2.0.1 o más nuevo. Se comprueba ANTES de tocar nada, y el
# docker-compose.prod.yml de la versión nueva se valida con TU Compose antes del cambio.
#
# Variables opcionales:
#   FIBRAOS_TOKEN   token GitHub RO. Si no está en el entorno se lee de
#                   /root/.fibraos-token (si existe) y, si tampoco, se pide por teclado.
#                   Este script NUNCA escribe ese fichero: el token es tuyo y guardarlo
#                   en el disco de tu servidor lo decides tú, no el actualizador.
#   TOKEN_FILE      dónde buscar ese fichero (def: /root/.fibraos-token)
#   REPO            repo privado (def: maverick0309/fibra-os)
#   REF             rama/tag/commit a instalar (def: main)
#   APP_DIR         instalación a actualizar (def: /opt/fibraos)
#   KEEP_BACKUPS    copias COMPLETAS a conservar (def: 5). Una copia que falla se borra
#                   entera y no cuenta, así que nunca desplaza a una buena.
#   ESPACIO_MARGEN_MB  margen libre que se exige por disco además de lo que ocupará la
#                   actualización (def: 1024). Antes de tocar nada se comprueba que caben
#                   la copia de la base, el código nuevo y las imágenes nuevas; si no,
#                   dice cuánto liberar y sale sin cambiar nada.
#   FIBRAOS_SIN_COMPROBAR_ESPACIO=1  se salta esa comprobación. La estimación es
#                   prudente (cuenta las imágenes enteras); úsalo solo si sabes que el
#                   disco da para la copia de la base y el build. Si se llena a mitad, la
#                   copia falla, se borra y la instalación no se toca.
#
# CADA COPIA (/opt/fibraos-backups/<fecha>/, solo para root): db.sql.gz (volcado de la
# base), .env, .env.traps y version.txt (versión de FibraOS y revisión de la base de la
# que es: para restaurarla hay que instalar esa versión o una más nueva).
# 🔴 Esas copias están en la MISMA máquina. La copia diaria FUERA de ella es otra cosa:
# deploy/copias.sh, que este script deja programada al terminar bien (INSTALL.md).
# Mientras corre la copia diaria, la actualización espera (hasta 30 min) a que termine.
#
# Flags:
#   --dry-run     solo muestra qué versión se instalaría; no cambia nada
#   --no-backup   omite el backup (DESACONSEJADO)
# ==============================================================================
set -Eeuo pipefail

# ── De dónde sale FibraOS ──
# 🔴 deploy/aviso-version.sh (el aviso «hay una versión nueva» del panel) lee de ESTE fichero las
# líneas REPO, REF, API_REPO y TOKEN_FILE y las funciones _gh_get y _extraer_novedades: si cambia
# el sitio o la forma de descargar, se cambia aquí y nada más. Lo vigila tests/test_aviso_version.py.
REPO="${REPO:-maverick0309/fibra-os}"
REF="${REF:-main}"
API_REPO="https://api.github.com/repos/${REPO}"
APP_DIR="${APP_DIR:-/opt/fibraos}"
BACKUP_ROOT="${BACKUP_ROOT:-/opt/fibraos-backups}"
KEEP_BACKUPS="${KEEP_BACKUPS:-5}"
COMPOSE_FILE="docker-compose.prod.yml"
FIBRAOS_TOKEN="${FIBRAOS_TOKEN:-}"
DRY_RUN=0
DO_BACKUP=1
# Con su barra de progreso, `docker compose` se queda colgado al primer Ctrl-C (medido en v5.1.2,
# en `up --build` y en `down`). En texto plano sale. Un Compose antiguo ignora la variable.
export COMPOSE_PROGRESS=plain

for arg in "$@"; do
  case "$arg" in
    --dry-run)   DRY_RUN=1 ;;
    --no-backup) DO_BACKUP=0 ;;
    -h|--help)   sed -n '3,/^# =====/p' "$0"; exit 0 ;;
    *) echo "Opción desconocida: $arg (usa --help)"; exit 1 ;;
  esac
done

# ── Logging ──────────────────────────────────────────────────────────────────
if [[ -t 1 ]]; then
  RD=$'\033[01;31m'; GN=$'\033[1;92m'; YW=$'\033[33m'; BL=$'\033[36m'; CL=$'\033[m'
else
  RD=""; GN=""; YW=""; BL=""; CL=""
fi
msg_info() { echo -e " ${YW}▶${CL} $*"; }
msg_ok()   { echo -e " ${GN}✔${CL} $*"; }
msg_err()  { echo -e " ${RD}✘${CL} $*" >&2; }
line()     { echo -e "${BL}------------------------------------------------------------${CL}"; }

NEW_DIR=""; OLD_DIR=""; SWAPPED=0; BACKUP_DIR=""; REV_ANTES=""; NOVEDADES_TMP=""
# Lo que se baja o se genera va en una carpeta PRIVADA (0700) con nombre al azar. Con nombres
# previsibles en /tmp y como root, otro usuario del servidor podía dejar puesto un enlace.
TMP_PRIV=""
_borrar_tmp() { [[ -z "$TMP_PRIV" ]] || rm -rf -- "$TMP_PRIV"; TMP_PRIV=""; NOVEDADES_TMP=""; }
API_PARADA=0 # 1 cuando esta pasada ya ha parado la API para recrearla
EN_CURSO=0   # 1 desde el backup hasta que la versión nueva responde: un corte se deshace
PG_USER="fibraos"; PG_DB="fibraos"

# Espera a /api/health. $1 = intentos de 3 s (def 60 = 3 min). 0 si respondió.
# Se pregunta DENTRO del contenedor web (su nginx → la API), no a localhost:80 del
# servidor: con FIBRAOS_WEB_PUBLICAR el nginx puede no estar en el 80, y en el 80 puede
# haber un Caddy que contesta aunque la API esté caída (se daría por buena una
# actualización rota) o nadie (se esperaría y se desharía una buena). Llamar desde
# $APP_DIR: compose saca el proyecto del directorio. `curl -f` / `wget` fallan con HTTP
# >= 400, igual que antes; wget por si una imagen anterior (vuelta atrás) no trae curl.
_SONDA_SALUD='if command -v curl >/dev/null 2>&1; then curl -sf --max-time 5 -o /dev/null http://127.0.0.1/api/health; else wget -q -T 5 -O /dev/null http://127.0.0.1/api/health; fi'
_esperar_api() {
  local _i
  for _i in $(seq 1 "${1:-60}"); do
    docker compose -f "$COMPOSE_FILE" exec -T web sh -c "$_SONDA_SALUD" >/dev/null 2>&1 && return 0
    # Con «rendirse» de $2: si la API se cae una y otra vez, esperar más solo alarga el corte.
    [[ "${2:-}" == rendirse ]] && (( _i % 5 == 0 )) && _api_en_bucle && return 1
    sleep 3
  done
  return 1
}

# ¿La API se cae sola una y otra vez? Medido con una versión que no arranca: 14 minutos sin panel
# antes de decir cómo volver. Hace falta que se cumplan las TRES: 90 s desde que se levantó, 5
# reinicios de Docker (no cuentan los que hace una persona) y ninguna migración en curso. Lento no
# es roto: una API que tarda no se reinicia. Sin dato (Docker no contesta), no es un bucle.
_API_DESDE=""
_api_en_bucle() {
  local id="" n=""
  [[ -n "$_API_DESDE" ]] && (( SECONDS - _API_DESDE >= 90 )) || return 1
  id="$(docker compose -f "$COMPOSE_FILE" ps -a -q api 2>/dev/null | head -n 1)" || id=""
  [[ -n "$id" ]] || return 1
  n="$(docker inspect -f '{{.RestartCount}}' "$id" 2>/dev/null)" || n=""
  [[ "$n" =~ ^[0-9]+$ ]] && (( n >= 5 )) && ! _migrando
}

# La revisión de Alembic de la base, o nada si no se puede leer. Hay que llamarla desde el
# directorio de la instalación (el nombre del proyecto de compose sale de ahí).
_revision_bd() {
  local r=""
  r="$(docker compose -f "$COMPOSE_FILE" exec -T db \
         psql -U "$PG_USER" -d "$PG_DB" -tAc 'SELECT version_num FROM alembic_version' \
         2>/dev/null)" || r=""
  printf '%s' "${r//[$' \t\r\n']/}"
}

# ¿La base avanzó de revisión durante esta actualización? (la API nueva migró al arrancar)
_base_migrada() {
  local r
  r="$(_revision_bd)"
  [[ -n "$REV_ANTES" && -n "$r" && "$r" != "$REV_ANTES" ]]
}

# ¿Hay una migración en curso? Con la API sin responder, una transacción que llega por la red y
# lleva más de 30 s abierta es la suya (el psql y el pg_dump de este script van por el socket).
_migrando() {
  local n=""
  n="$(docker compose -f "$COMPOSE_FILE" exec -T db psql -U "$PG_USER" -d "$PG_DB" -tAc \
         "SELECT count(*) FROM pg_stat_activity WHERE datname = current_database() AND client_addr IS NOT NULL AND state <> 'idle' AND xact_start < now() - interval '30 seconds'" \
         2>/dev/null)" || n=""
  [[ "${n//[$' \t\r\n']/}" =~ ^[1-9][0-9]*$ ]]
}

# 🔴 Por qué NO se restaura la base sola cuando ya se migró (ADR, update.sh):
#   · Las migraciones pendientes corren en UNA transacción (alembic/env.py) y ninguna
#     confirma a mitad: si una falla, la base sigue en la revisión de partida. Hasta el
#     2026-12-25 la 0059, la 0060 y la 0068 sí confirmaban, y pudieron dejar una base a medio
#     camino. Por eso se decide por la revisión LEÍDA: si no avanzó, volver al código
#     anterior es seguro y se hace.
#   · Si avanzó, el código anterior NO arranca (su Alembic no conoce esa revisión): volver
#     solo al código deja la API caída, que es lo que pasaba. Volver también la base exige
#     BORRARLA y cargar el volcado: se pierde todo lo escrito desde el backup, no hay
#     volcado con --no-backup, y una carga a medias deja algo peor que cualquiera de las
#     dos versiones. Eso no lo decide un script sin nadie delante.
#   · Así que se queda el código NUEVO, que es el que corresponde a esa base (las
#     migraciones son reentrantes), se mira si la API responde, y se dan los comandos
#     exactos para volver atrás a mano si la persona lo decide.
_se_queda_la_nueva() {   # $1 = revisión actual de la base
  local guardado="$OLD_DIR" opcion="" volver="$APP_DIR/deploy/volver-version.sh"
  msg_err "La base de datos ya está migrada a la versión nueva (${REV_ANTES} → $1)."
  msg_err "El código anterior no arranca con una base migrada: de momento se queda la versión nueva."
  if [[ -n "$BACKUP_DIR" && -d "$BACKUP_DIR" ]] && mv "$OLD_DIR" "$BACKUP_DIR/codigo-anterior"; then
    guardado="$BACKUP_DIR/codigo-anterior"
  fi
  docker compose -f "$COMPOSE_FILE" up -d >/dev/null 2>&1
  if _esperar_api 20; then
    msg_ok "La API responde con la versión nueva."
  else
    msg_err "La API NO responde. Mándanos el registro que se ha guardado, o esta salida:"
    echo "    cd $APP_DIR && docker compose -f $COMPOSE_FILE logs --tail 100 api"
  fi
  echo
  # Con la herramienta de vuelta y la copia de esta pasada completa, UNA orden: baja de versión una
  # COPIA de la base, así que no pierde lo escrito y no necesita que la API responda. Los pasos a mano
  # (que sí lo pierden) solo cuando no se puede: base anterior a la 0046, o sin el código guardado.
  if [[ -f "$volver" && -f "$BACKUP_DIR/version.txt" && -s "$BACKUP_DIR/codigo.tgz" \
        && "$REV_ANTES" =~ ^[0-9]{4}$ ]] && (( 10#$REV_ANTES >= 46 )); then
    [[ "$APP_DIR" == /opt/fibraos ]] || opcion="$(printf ' --app-dir %q' "$APP_DIR")"
    msg_info "Para volver a la versión que tenías SIN perder datos (tarda unos minutos):"
    printf '    bash %q --confirmar --copia %q%s\n' "$volver" "$BACKUP_DIR" "$opcion"
    return 0
  fi
  msg_info "El código anterior está guardado en: $guardado"
  if [[ -n "$BACKUP_DIR" && -f "$BACKUP_DIR/db.sql.gz" ]]; then
    msg_info "Volver atrás A MANO (BORRA todo lo que se escribió en la base después del backup):"
    echo "    cd $APP_DIR && docker compose -f $COMPOSE_FILE down"
    echo "    cd / && mv $APP_DIR ${APP_DIR}.fallida && mv $guardado $APP_DIR"
    echo "    cd $APP_DIR && docker compose -f $COMPOSE_FILE up -d db && sleep 10"
    echo "    docker compose -f $COMPOSE_FILE exec -T db dropdb -U $PG_USER $PG_DB"
    echo "    docker compose -f $COMPOSE_FILE exec -T db createdb -U $PG_USER $PG_DB"
    echo "    gunzip -c $BACKUP_DIR/db.sql.gz | docker compose -f $COMPOSE_FILE exec -T db psql -q -U $PG_USER -d $PG_DB"
    echo "    docker compose -f $COMPOSE_FILE up -d --build"
  else
    msg_err "No hay volcado de la base de esta actualización (--no-backup): no se puede volver"
    msg_err "atrás. Hay que seguir hacia delante."
  fi
}

_volver_al_codigo_anterior() {
  msg_info "La base sigue en la revisión de antes (${REV_ANTES:-no se pudo leer}): se vuelve al código anterior…"
  cd / || true
  rm -rf "$APP_DIR"
  if ! mv "$OLD_DIR" "$APP_DIR"; then
    msg_err "No pude devolver el código anterior a su sitio. Está en: $OLD_DIR"
    return
  fi
  cd "$APP_DIR" || return
  # La API ya está parada (cleanup_on_err), salvo si falló el build: entonces sigue siendo la
  # de antes y no se toca.
  docker compose -f "$COMPOSE_FILE" up -d --build >/dev/null 2>&1
  # Se COMPRUEBA, no se da por hecho: antes decía «stack levantado» sin haberlo mirado.
  if _esperar_api; then
    msg_ok "Código anterior restaurado y la API responde: FibraOS sigue como estaba."
  else
    msg_err "Código anterior restaurado, pero la API NO responde. Mira por qué con:"
    echo "    cd $APP_DIR && docker compose -f $COMPOSE_FILE logs --tail 100 api"
    docker compose -f "$COMPOSE_FILE" ps 2>/dev/null
  fi
}

# ── Registro de la API al fallar ─────────────────────────────────────────────
# La vuelta atrás RECREA el contenedor api, y con él se va el registro que explicaba el
# fallo (p. ej. la migración que no consiguió el bloqueo): el ISP solo veía «La
# actualización falló (exit 1)». Por eso, ANTES de volver atrás, se imprimen las últimas
# líneas y se guardan junto al backup de esta actualización (600, como el resto).
# Llamar desde $APP_DIR (compose saca el proyecto del directorio). Nunca falla: si no hay
# registro, se sigue con la vuelta atrás igual.
#
# 🔴 Ese registro puede llevar secretos: un DATABASE_URL con contraseña en una excepción,
# los `[parameters: …]` que SQLAlchemy mete en sus errores (hashes, credenciales cifradas
# de equipos, semillas de 2FA), el eco de SQL con DEBUG, o un `?token=` en el acceso.
# Se TAPA el valor (no la línea, que es la que explica el fallo). Si el filtro falla, no
# se enseña nada: mejor sin registro que con la contraseña de la base en la terminal.
_filtrar_secretos() {
  sed -E \
    -e 's#([A-Za-z][A-Za-z0-9+.-]*://[^:/@[:space:]]+):[^[:space:]]+@#\1:***@#g' \
    -e 's#(\[parameters: ).*#\1***]#' \
    -e 's#(sqlalchemy\.engine[^[]*\[[^]]*\]) .*#\1 ***#' \
    -e 's#([Bb]earer|[Bb]asic)[[:space:]]+[A-Za-z0-9._~+/=-]+#\1 ***#g' \
    -e 's#((password|passwd|pwd|secret|token|database[_-]?url|dsn|api[_-]?key|private[_-]?key|traps[_-]?key|authorization|community|totp|otp)[A-Za-z0-9_]*["'"'"']?[[:space:]]*[=:][[:space:]]*)["'"'"']?[^[:space:],;&"'"'"')]+#\1***#Ig'
}

_guardar_log_api() {
  local log_crudo="" log="" fichero="" con_tope=()
  command -v timeout >/dev/null 2>&1 && con_tope=(timeout 30)
  log_crudo="$(${con_tope[@]+"${con_tope[@]}"} docker compose -f "$COMPOSE_FILE" logs --no-color --tail 60 api 2>/dev/null)" \
    || log_crudo=""
  if [[ -z "$log_crudo" ]]; then
    msg_err "No pude leer el registro de la API (el contenedor no llegó a existir o Docker no respondió)."
    return 0
  fi
  log="$(printf '%s\n' "$log_crudo" | _filtrar_secretos)" || log=""
  if [[ -z "$log" ]]; then
    msg_err "No pude filtrar las contraseñas del registro de la API: no lo enseño. Míralo con:"
    msg_err "   cd $APP_DIR && docker compose -f $COMPOSE_FILE logs --tail 100 api"
    return 0
  fi
  echo
  msg_err "Últimas líneas del registro de la API (por qué no arrancó):"
  printf '%s\n' "$log" | sed 's/^/     /' >&2
  echo
  if [[ -n "$BACKUP_DIR" && -d "$BACKUP_DIR" ]]; then
    fichero="$BACKUP_DIR/api-log-fallo.txt"
    if ( umask 077 && printf '%s\n' "$log" > "$fichero" ) 2>/dev/null; then
      chmod 600 "$fichero" 2>/dev/null
      msg_info "Registro guardado en $fichero  (lleva direcciones y nombres de equipos: léelo antes de mandárnoslo)"
    fi
  fi
  return 0
}
# ── fin del registro de la API

# Se llama por la trampa ERR (un comando falló) y A MANO desde los fallos que salen con
# `exit`: un `exit 1` NO dispara la trampa ERR, y por eso la espera de /api/health fallida
# no volvía nunca atrás aunque el comentario dijera lo contrario.
cleanup_on_err() {
  local code=$?
  [[ -n "${1:-}" ]] && code="$1"
  trap - ERR EXIT        # evita reentrar en el trap desde el propio trap
  trap '' INT HUP TERM   # la vuelta atrás termina aunque la sesión SSH ya no exista
  set +e                 # un fallo dentro de la vuelta atrás no puede cortarla a medias
  msg_err "La actualización falló (exit $code)."
  if [[ "$SWAPPED" -eq 1 && -d "$OLD_DIR" ]]; then
    local rev_ahora=""
    if cd "$APP_DIR" 2>/dev/null; then
      _guardar_log_api   # antes de recrear nada: la vuelta atrás borra este registro
      # 🔴 PRIMERO se para la API y DESPUÉS se lee la revisión. Al revés, una migración en curso
      # terminaba mientras se la paraba, y se volvía a un código que no arranca con esa base.
      if [[ "$API_PARADA" -eq 1 ]]; then
        msg_info "Paro la API antes de mirar cómo quedó la base (si la estaba migrando, hasta 2 minutos)…"
        _parar_api
      fi
      rev_ahora="$(_revision_bd)"
    fi
    if [[ -n "$REV_ANTES" && -n "$rev_ahora" && "$rev_ahora" != "$REV_ANTES" ]]; then
      _se_queda_la_nueva "$rev_ahora"
    else
      _volver_al_codigo_anterior
    fi
  else
    msg_err "Tu instalación NO se ha tocado: sigue funcionando la versión que tenías."
    # Una copia sin volcado no sirve, y lleva el .env dentro.
    if [[ -n "$BACKUP_DIR" && ! -f "$BACKUP_DIR/db.sql.gz" ]]; then rm -rf "$BACKUP_DIR"; BACKUP_DIR=""; fi
  fi
  [[ -n "$NEW_DIR" && -d "$NEW_DIR" ]] && rm -rf "$NEW_DIR"
  _borrar_tmp
  if [[ -n "$BACKUP_DIR" && -d "$BACKUP_DIR" ]]; then
    echo
    msg_info "Backup de esta actualización: $BACKUP_DIR  (base, .env y .env.traps)"
  fi
  exit "$code"
}
trap cleanup_on_err ERR

# Ctrl-C, la sesión SSH que se cae o un `kill`: ninguno dispara la trampa ERR. Sin esto quedaba
# el código nuevo puesto con los contenedores viejos en marcha, y sin decir nada.
_al_cortarse() {
  [[ "$EN_CURSO" -eq 1 ]] || { _borrar_tmp; return 0; }
  trap '' INT HUP TERM
  command -v pkill >/dev/null 2>&1 && pkill -TERM -P $$   # con un `kill` suelto, el build seguiría
  echo >&2
  msg_err "La actualización se ha cortado a medias (Ctrl-C, sesión cerrada o kill)."
  if [[ -n "$OLD_DIR" && -d "$OLD_DIR" ]]; then
    msg_err "Se deja en un estado bueno. Tarda unos minutos: no apagues la máquina."
  fi
  cleanup_on_err 130
}
trap _al_cortarse EXIT

# ── Docker Compose: versión mínima ───────────────────────────────────────────
# Medido el 2026-10-15 con `docker compose config` sobre docker-compose.prod.yml y los
# binarios oficiales 2.0.1, 2.2.3, 2.4.1, 2.10.2, 2.17.3, 2.20.3, 2.23.3, 2.24.0 y 5.1.2:
# carga en todos. Dos cosas lo subirían sin que se note y por eso NO se usan: `env_file`
# en forma larga (`path:` + `required:`, exige 2.24) y `cpus:` entre comillas (lo
# rechazan 2.10 y anteriores). Además, el fichero de la versión nueva se valida con TU
# Compose antes de cambiar nada (paso 5b): esa es la comprobación que vale siempre.
COMPOSE_MIN="2.0.1"

_version_compose() {   # «2.24.6», sin la «v» ni sufijos de distribución; nada si no se sabe
  local v=""
  v="$(docker compose version --short 2>/dev/null)" || v=""
  if [[ -z "$v" ]]; then
    v="$(docker compose version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1)" || v=""
  fi
  v="${v#v}"; v="${v%%[^0-9.]*}"
  printf '%s' "$v"
}

_version_ge() {   # $1 >= $2
  [[ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -1)" == "$2" ]]
}

# ── Funciones de .env.traps y del perfil «avisos» ────────────────────────────
# (tests/test_receptor_avisos_seguridad.py ejecuta este bloque con un `docker` falso)

_hex() { head -c "$1" /dev/urandom | od -An -tx1 | tr -d ' \n'; }

_valor_de() {   # $1 = fichero, $2 = variable → su valor (la última aparición, como Compose)
  [[ -f "$1" ]] || return 0
  local v
  v="$(sed -n -E "s/^[[:space:]]*(export[[:space:]]+)?${2}[[:space:]]*=//p" "$1" | tail -1)"
  v="${v//$'\r'/}"
  v="${v#"${v%%[![:space:]]*}"}"
  # Como Compose: entre comillas vale lo de dentro; sin comillas, « #…» es un comentario
  # (`FIBRAOS_WEB_PUBLICAR=127.0.0.1:8080 # caddy`). Un # pegado al valor es del valor.
  case "$v" in
    \"*) v="${v#\"}"; v="${v%%\"*}" ;;
    \'*) v="${v#\'}"; v="${v%%\'*}" ;;
    *)   v="$(printf '%s' "$v" | sed -E 's/[[:space:]]+#.*$//')" ;;
  esac
  printf '%s' "$v" | tr -d '"'"'"' \r\t'
}

_env_traps_faltan() {   # $1 = directorio → variables que faltan o están vacías
  local var falta=""
  for var in TRAPS_KEY TRAPS_DB_PASSWORD; do
    [[ -n "$(_valor_de "$1/.env.traps" "$var")" ]] || falta+="$var "
  done
  printf '%s' "${falta% }"
}

# `.env.traps` tiene que EXISTIR antes de cualquier `up`: docker-compose.prod.yml lo
# declara en forma corta (la única que entiende cualquier Compose v2), y sin el fichero el
# `up` falla. Se crea si falta y se le añaden SOLO las variables que falten.
# 🔴 Una TRAPS_KEY que ya existe no se toca jamás: cifra las credenciales de avisos, y
# cambiarla las deja ilegibles. Una vacía no ha cifrado nada (la API exige 32 caracteres),
# así que se completa: la línea nueva va al final y Compose usa la última (medido).
ENV_TRAPS_ANADIDAS=""
_asegurar_env_traps() {   # $1 = directorio de la instalación
  local f="$1/.env.traps" faltan var
  if [[ ! -e "$f" ]]; then
    ( umask 077
      { echo "# Creado por update.sh el $(date '+%Y-%m-%d %H:%M'). No lo borres ni lo cambies:"
        echo "# TRAPS_KEY cifra las credenciales de avisos de tus OLTs."
      } > "$f" )
  fi
  if [[ ! -f "$f" ]]; then
    msg_err "$f existe pero no es un fichero normal: no lo toco. Arréglalo y vuelve a lanzar esto."
    exit 1
  fi
  faltan="$(_env_traps_faltan "$1")"
  [[ -n "$faltan" ]] || return 0
  # Si el fichero no acaba en salto de línea, lo que se añada se pegaría a la última
  # variable y la CAMBIARÍA (p. ej. la TRAPS_KEY). Primero el salto.
  if [[ -s "$f" && -n "$(tail -c1 "$f")" ]]; then printf '\n' >> "$f"; fi
  for var in $faltan; do
    case "$var" in
      TRAPS_KEY)         printf 'TRAPS_KEY=%s\n' "$(_hex 32)" >> "$f" ;;
      TRAPS_DB_PASSWORD) printf 'TRAPS_DB_PASSWORD=%s\n' "$(_hex 24)" >> "$f" ;;
    esac
  done
  chmod 600 "$f"
  ENV_TRAPS_ANADIDAS="$faltan"
  msg_ok ".env.traps: añadido ${faltan} (lo que ya había no se ha tocado)"
}

_valor_env() {   # $1 = variable; primero el entorno, luego el .env del directorio actual
  local v="${!1:-}"
  [[ -n "$v" ]] || v="$(_valor_de .env "$1")"
  printf '%s' "$v"
}

# ¿Hay algo escuchando en ese puerto UDP? 0 = sí · 1 = no · 2 = no se puede saber.
# Sin `ss` (contenedores mínimos) se mira /proc/net/udp{,6}: el puerto va en hexadecimal
# detrás de los dos puntos de la columna local_address.
_puerto_udp_ocupado() {
  local p="$1" hex f
  local -a ficheros=()
  if command -v ss >/dev/null 2>&1; then
    [[ -n "$(ss -Hlun "sport = :${p}" 2>/dev/null)" ]] && return 0
    return 1
  fi
  for f in /proc/net/udp /proc/net/udp6; do [[ -r "$f" ]] && ficheros+=("$f"); done
  [[ ${#ficheros[@]} -gt 0 ]] || return 2
  hex="$(printf '%04X' "$p")"
  if awk -v h="$hex" 'FNR > 1 { n = split($2, a, ":"); if (toupper(a[n]) == h) f = 1 }
                      END { exit !f }' "${ficheros[@]}"; then
    return 0
  fi
  return 1
}

_quitar_de_esta_pasada() {   # $1 = perfil. Se quita de lo que quede, no de lo del .env: pueden ser dos
  PERFILES="$(printf '%s' "$PERFILES" | tr ',' '\n' | grep -vx "$1" | paste -sd, - || true)"
  COMPOSE_PROFILES="$PERFILES"; export COMPOSE_PROFILES
}

# 1) Con el perfil apagado no hay nada que publicar; pero si el contenedor quedó de cuando
#    estaba encendido, `up -d` ya no lo toca (ni para pararlo): se retira.
# 2) Con el perfil encendido, si el puerto UDP lo tiene OTRO programa del servidor (un
#    snmptrapd, otro NMS), `up -d` fallaría y la vuelta atrás desharía la actualización
#    ENTERA por un servicio opcional. En ese caso —y si no se puede saber, o el puerto no
#    es un número— se actualiza sin el receptor y se dice.
#    Exportar COMPOSE_PROFILES aquí vale también para la vuelta atrás.
PERFILES=""
_preparar_perfil_avisos() {
  local trap_port nuestro estado
  PERFILES="$(_valor_env COMPOSE_PROFILES)"
  # HTTPS (deploy/https.sh) se pone al día aparte y al final (paso 7a): si fallara aquí, desharía
  # la actualización entera. Mientras tanto sigue en marcha el contenedor que hubiera.
  if [[ ",${PERFILES}," == *",https,"* ]]; then
    _quitar_de_esta_pasada https
  elif [[ -n "$(docker ps -aq --filter 'name=^fibraos-https$' 2>/dev/null || true)" ]]; then
    msg_info "HTTPS está apagado: se retira el contenedor que quedaba."
    docker compose -f "$COMPOSE_FILE" --profile https rm -sf https >/dev/null 2>&1 || true
  fi
  if [[ ",${PERFILES}," != *",avisos,"* ]]; then
    if [[ -n "$(docker ps -aq --filter 'name=^fibraos-traps$' 2>/dev/null || true)" ]]; then
      msg_info "El perfil «avisos» está apagado: se retira el receptor de avisos que quedaba."
      docker compose -f "$COMPOSE_FILE" rm -sf traps >/dev/null 2>&1 || true
    fi
    return 0
  fi
  trap_port="$(_valor_env FIBRAOS_TRAP_PORT)"; trap_port="${trap_port:-162}"
  if [[ ! "$trap_port" =~ ^[0-9]{1,5}$ ]] || (( 10#$trap_port < 1 || 10#$trap_port > 65535 )); then
    msg_err "AVISO: FIBRAOS_TRAP_PORT=«${trap_port}» no es un puerto válido."
    msg_err "       Se actualiza SIN el receptor de avisos. Corrígelo en $APP_DIR/.env."
    _quitar_de_esta_pasada avisos; return 0
  fi
  nuestro="$(docker ps -q --filter 'name=^fibraos-traps$' 2>/dev/null || true)"
  [[ -z "$nuestro" ]] || return 0
  estado=0; _puerto_udp_ocupado "$trap_port" || estado=$?
  if [[ "$estado" -eq 0 ]]; then
    msg_err "AVISO: el puerto UDP ${trap_port} ya lo usa otro programa de este servidor."
    msg_err "       Se actualiza SIN el receptor de avisos (perfil «avisos»). Para usarlo,"
    msg_err "       cambia FIBRAOS_TRAP_PORT en $APP_DIR/.env y apunta tus OLTs a ese puerto."
    _quitar_de_esta_pasada avisos
  elif [[ "$estado" -eq 2 ]]; then
    msg_err "AVISO: no puedo comprobar si el puerto UDP ${trap_port} está libre (ni «ss» ni"
    msg_err "       /proc/net/udp). Se actualiza SIN el receptor de avisos para no arriesgar"
    msg_err "       la actualización. Instala iproute2 y vuelve a lanzar esto para activarlo."
    _quitar_de_esta_pasada avisos
  fi
  return 0
}

# Tamaño de `/dev/shm` que declara el servicio `db` del compose, en bytes; nada si no lo
# declara o no se entiende. Unidades de Docker: b, k, m, g (base 1024), con «b» opcional.
_shm_declarado_bytes() {
  local v n u
  v="$(awk '/^  db:/{d=1; next} d && /^  [^ #]/{d=0} d && /^ +shm_size:/{print $2; exit}' \
         "$COMPOSE_FILE" 2>/dev/null)" || v=""
  v="${v//[\"\']/}"; v="${v,,}"
  [[ "$v" =~ ^([0-9]+)([kmg]?)b?$ ]] || return 0
  n="${BASH_REMATCH[1]}"; u="${BASH_REMATCH[2]}"
  case "$u" in
    k) n=$((n * 1024)) ;;
    m) n=$((n * 1024 * 1024)) ;;
    g) n=$((n * 1024 * 1024 * 1024)) ;;
  esac
  echo "$n"
}

# Hay cambios del compose que obligan a Docker a recrear el contenedor de la base: la
# primera vez que entra en la red del receptor (`traps_net`), que recibe su `/dev/shm` propio
# o que arranca con los ajustes que escriben menos en disco. Se dice antes, UNA vez aunque
# coincidan, para que nadie se asuste.
# Si el contenedor no existe todavía, no hay nada que reiniciar y no se avisa.
_avisar_reinicio_bd() {
  local redes="" shm_actual="" shm_quiere="" orden="" motivos=()
  docker inspect fibraos-db >/dev/null 2>&1 || return 0
  if grep -q 'traps_net' "$COMPOSE_FILE" 2>/dev/null; then
    redes="$(docker inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}' \
               fibraos-db 2>/dev/null)" || redes=""
    [[ -n "$redes" && "$redes" != *traps_net* ]] && motivos+=("entra en la red del receptor de avisos")
  fi
  shm_quiere="$(_shm_declarado_bytes)"
  if [[ -n "$shm_quiere" ]]; then
    shm_actual="$(docker inspect -f '{{.HostConfig.ShmSize}}' fibraos-db 2>/dev/null)" || shm_actual=""
    [[ -n "$shm_actual" && "$shm_actual" != "$shm_quiere" ]] \
      && motivos+=("recibe más memoria de trabajo y más margen para pararse ordenadamente")
  fi
  if grep -qE '^ +command:.*wal_compression' "$COMPOSE_FILE" 2>/dev/null; then
    orden="$(docker inspect -f '{{join .Config.Cmd " "}}' fibraos-db 2>/dev/null)" || orden=""
    [[ -n "$orden" && "$orden" != *wal_compression* ]] && motivos+=("pasa a escribir bastante menos en disco")
  fi
  [[ ${#motivos[@]} -eq 0 ]] && return 0
  local por="${motivos[0]}" n=${#motivos[@]}
  [[ $n -eq 3 ]] && por+=", ${motivos[1]}"
  [[ $n -gt 1 ]] && por+=" y ${motivos[n-1]}"
  msg_info "Esta vez se reinicia UNA vez la base de datos (${por})."
  msg_info "Notarás el panel sin responder unos segundos (en una base grande, hasta un par de"
  msg_info "minutos, el tiempo de cerrarla bien). No se pierde ningún dato y no tienes que hacer nada."
}

# La API se para ANTES que la base. `up -d`, si le toca recrear la base, la para la primera: la
# API que sigue viva ya no puede anotar lo que tuviera a medias, y una petición que se estuviera
# conectando espera a una base que no está. Medido: 2 minutos sin panel, hasta que Docker la mata.
_parar_api() {
  API_PARADA=1
  docker compose -f "$COMPOSE_FILE" stop api >/dev/null 2>&1 || true
}
# ── fin de las funciones de avisos ───────────────────────────────────────────

# FIBRAOS_WEB_PUBLICAR (opcional): dónde publica Docker el nginx. «80» (el de siempre) o
# «127.0.0.1:8080» con un proxy en este mismo servidor. 0 si vale o no está; si no, lo
# dice y 1. Llamar desde el directorio cuyo .env se va a usar. Falla CERRADO: un valor
# mal escrito no se cambia por «80», que publicaría en todas las interfaces justo lo que
# el ISP quería cerrar (y con un Caddy en el 80 tumbaría el `up` y la vuelta atrás).
_publicacion_web_valida() {
  local web p
  web="$(_valor_env FIBRAOS_WEB_PUBLICAR)"
  [[ -n "$web" ]] || return 0
  p="${web##*:}"
  if [[ "$web" =~ ^([0-9]{1,5}|([0-9]{1,3}\.){3}[0-9]{1,3}:[0-9]{1,5}|\[[0-9A-Fa-f:]+\]:[0-9]{1,5})$ ]] \
     && (( 10#$p >= 1 && 10#$p <= 65535 )); then
    return 0
  fi
  msg_err "FIBRAOS_WEB_PUBLICAR=«${web}» no es válido. Tiene que ser un puerto (80) o"
  msg_err "IP:puerto (127.0.0.1:8080). Corrígelo en $APP_DIR/.env y vuelve a lanzar esto."
  return 1
}

# ── Espacio en disco y copias ────────────────────────────────────────────────
# (tests/test_update_espacio_y_copias.py ejecuta este bloque con `df`, `du` y `docker` falsos)
#
# 🔴 Ninguna de estas funciones puede fallar: corren bajo `set -E` con la trampa ERR, y un
# `df` o un `docker` que devuelva ≠0 dispararía «La actualización falló». Lo que no se
# puede medir se queda sin medir (y no bloquea); solo para una medida REAL e insuficiente.

_RE_COPIA='^[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{6}$'   # el nombre que pone `date` al crearla

_kb_libres() {   # $1 = ruta (o su primer padre que exista) → KB libres; nada si no se sabe
  local p="$1" v=""
  while [[ -n "$p" && ! -e "$p" ]]; do p="$(dirname "$p")"; done
  v="$(df -Pk "$p" 2>/dev/null | awk 'NR == 2 { print $4 }')" || v=""
  [[ "$v" =~ ^[0-9]+$ ]] && printf '%s' "$v"
  return 0
}

_montaje() {   # $1 = ruta → punto de montaje del sistema de ficheros que la contiene
  local p="$1" v=""
  while [[ -n "$p" && ! -e "$p" ]]; do p="$(dirname "$p")"; done
  v="$(df -Pk "$p" 2>/dev/null | awk 'NR == 2 { print $6 }')" || v=""
  printf '%s' "$v"
  return 0
}

_kb_de() {   # $1 = fichero o carpeta → KB que ocupa; nada si no se sabe
  local v=""
  [[ -e "$1" ]] || return 0
  v="$(du -sk "$1" 2>/dev/null | awk '{ print $1 }')" || v=""
  [[ "$v" =~ ^[0-9]+$ ]] && printf '%s' "$v"
  return 0
}

_gb() { awk -v k="$1" 'BEGIN { printf "%.1f", k / 1048576 }'; }   # KB → «1.5»

# Copias COMPLETAS: nombre de fecha y volcado terminado (db.sql.gz, que solo existe tras un
# pg_dump correcto: mientras se escribe se llama db.sql.gz.parcial). La más nueva primero.
# Una carpeta que el ISP haya puesto ahí con otro nombre no es nuestra: ni cuenta ni se toca.
_copias_completas() {
  local d
  for d in "$BACKUP_ROOT"/*/; do
    d="${d%/}"
    if [[ "${d##*/}" =~ $_RE_COPIA && -s "$d/db.sql.gz" ]]; then printf '%s\n' "$d"; fi
  done | sort -r
  return 0
}

# Carpetas de copia SIN volcado: de actualizaciones de antes que fallaron al copiar la base.
# No cuentan entre las que se conservan y no se borran solas (llevan una copia del .env):
# se dicen, para que el ISP decida. $1 = carpeta a excluir (la de esta pasada).
_copias_incompletas() {
  local d
  for d in "$BACKUP_ROOT"/*/; do
    d="${d%/}"
    [[ "$d" == "${1:-}" ]] && continue
    if [[ "${d##*/}" =~ $_RE_COPIA && ! -s "$d/db.sql.gz" ]]; then printf '%s\n' "$d"; fi
  done | sort
  return 0
}

# Conserva las $1 copias completas más recientes y borra el resto de las COMPLETAS. Una
# copia fallida no cuenta, así que nunca desplaza a una buena.
_rotar_copias() {
  local keep="$1" d n=0
  [[ "$keep" =~ ^[0-9]+$ ]] && (( keep >= 1 )) || keep=5
  while IFS= read -r d; do
    n=$((n + 1))
    if (( n > keep )); then rm -rf "$d"; fi
  done < <(_copias_completas)
  return 0
}

_volcado_mas_reciente_kb() {   # tamaño del db.sql.gz de la última copia completa
  local d=""
  d="$(_copias_completas | head -1)" || d=""
  [[ -n "$d" ]] && _kb_de "$d/db.sql.gz"
  return 0
}

_kb_base() {   # tamaño de la base según Postgres, en KB. Llamar desde $APP_DIR
  local b=""
  b="$(docker compose -f "$COMPOSE_FILE" exec -T db \
         psql -U "$PG_USER" -d "$PG_DB" -tAc 'SELECT pg_database_size(current_database())' \
         2>/dev/null)" || b=""
  b="${b//[$' \t\r\n']/}"
  [[ "$b" =~ ^[0-9]+$ ]] && printf '%s' "$(( b / 1024 ))"
  return 0
}

# Imágenes que usan los contenedores de FibraOS que se CONSTRUYEN aquí (api, traps, web, https),
# por id. Las de la base y redis vienen de Docker Hub y no se tocan nunca.
_imagenes_fibraos() {
  local c id
  for c in fibraos-api fibraos-traps fibraos-web fibraos-https; do
    id="$(docker inspect -f '{{.Image}}' "$c" 2>/dev/null)" || id=""
    if [[ "$id" == sha256:* ]]; then printf '%s\n' "$id"; fi
  done | sort -u
  return 0
}

_kb_imagenes_fibraos() {
  local id t=0 b
  while IFS= read -r id; do
    [[ -n "$id" ]] || continue
    b="$(docker image inspect -f '{{.Size}}' "$id" 2>/dev/null)" || b=""
    [[ "$b" =~ ^[0-9]+$ ]] && t=$(( t + b / 1024 ))
  done < <(_imagenes_fibraos)
  (( t > 0 )) && printf '%s' "$t"
  return 0
}

# ¿Hay sitio para esta actualización? Se suma lo que necesita cada sistema de ficheros
# (en una instalación normal la copia, el código, /tmp y Docker caen en el mismo):
#   · copia de la base: 1,5 × el último volcado; sin copia anterior, la mitad de la base;
#   · código nuevo: el tamaño de la instalación, en /tmp (tarball) y junto a ella;
#   · imágenes nuevas: lo que ocupan hoy las de FibraOS, hasta que se borran las viejas;
#   · y un margen por sistema de ficheros (ESPACIO_MARGEN_MB, def 1024) para la base, que
#     sigue escribiendo mientras tanto.
# 0 = hay sitio (o no se pudo medir: entonces no bloquea, y se dice); 1 = falta, y lo dice.
# Llamar desde $APP_DIR (la base se mide por compose).
declare -A _ESPACIO_NECESITA=() _ESPACIO_DETALLE=()
_ESPACIO_SIN_MEDIR=()
_sumar_espacio() {   # $1 = ruta, $2 = KB, $3 = qué es
  local m
  [[ "$2" =~ ^[0-9]+$ ]] || return 0
  m="$(_montaje "$1")"
  if [[ -z "$m" ]]; then _ESPACIO_SIN_MEDIR+=("el disco de $1"); return 0; fi
  _ESPACIO_NECESITA[$m]=$(( ${_ESPACIO_NECESITA[$m]:-0} + $2 ))
  _ESPACIO_DETALLE[$m]+="${_ESPACIO_DETALLE[$m]:+, }$3 $(_gb "$2") GB"
  return 0
}

_comprobar_espacio() {
  local margen_mb="${ESPACIO_MARGEN_MB:-1024}" margen m libre falta necesita peor=0 kb raiz=""
  if [[ "${FIBRAOS_SIN_COMPROBAR_ESPACIO:-0}" == "1" ]]; then
    msg_info "FIBRAOS_SIN_COMPROBAR_ESPACIO=1: no se comprueba el espacio en disco."
    return 0
  fi
  [[ "$margen_mb" =~ ^[0-9]+$ ]] || margen_mb=1024
  margen=$(( margen_mb * 1024 ))
  _ESPACIO_NECESITA=(); _ESPACIO_DETALLE=(); _ESPACIO_SIN_MEDIR=()

  if [[ "$DO_BACKUP" -eq 1 ]]; then
    kb="$(_volcado_mas_reciente_kb)"
    if [[ -n "$kb" ]]; then
      kb=$(( kb * 3 / 2 ))
    else
      kb="$(_kb_base)"; [[ -n "$kb" ]] && kb=$(( kb / 2 ))
    fi
    if [[ -n "$kb" ]]; then _sumar_espacio "$BACKUP_ROOT" "$kb" "copia de la base"
    else _ESPACIO_SIN_MEDIR+=("la copia de la base"); fi
  fi

  kb="$(_kb_de "$APP_DIR")"
  if [[ -n "$kb" ]]; then
    _sumar_espacio "/tmp" "$kb" "descarga"
    _sumar_espacio "$(dirname "$APP_DIR")" "$kb" "código nuevo"
  fi

  raiz="$(docker info -f '{{.DockerRootDir}}' 2>/dev/null)" || raiz=""
  kb="$(_kb_imagenes_fibraos)"
  if [[ "$raiz" == /* && -n "$kb" ]]; then _sumar_espacio "$raiz" "$kb" "imágenes nuevas"
  else _ESPACIO_SIN_MEDIR+=("las imágenes de Docker"); fi

  for m in "${!_ESPACIO_NECESITA[@]}"; do
    necesita=$(( ${_ESPACIO_NECESITA[$m]} + margen ))
    _ESPACIO_DETALLE[$m]+=", margen $(_gb "$margen") GB"
    libre="$(_kb_libres "$m")"
    if [[ -z "$libre" ]]; then _ESPACIO_SIN_MEDIR+=("el espacio libre de $m"); continue; fi
    if (( libre < necesita )); then
      falta=$(( necesita - libre ))
      msg_err "Sin espacio en disco en ${m}: libera al menos $(_gb "$falta") GB."
      msg_err "   Hay $(_gb "$libre") GB libres y esta actualización necesita unos $(_gb "$necesita") GB"
      msg_err "   (${_ESPACIO_DETALLE[$m]})."
      peor=1
    fi
  done

  if [[ "$peor" -eq 1 ]]; then
    msg_err "Dónde suele estar el espacio:"
    msg_err "   · copias viejas:   du -sh ${BACKUP_ROOT}/*   (se conservan ${KEEP_BACKUPS})"
    msg_err "   · Docker:          docker system df   (y 'docker image prune' para las imágenes sin usar)"
    msg_err "   · registros:       journalctl --disk-usage"
    msg_err "La estimación es prudente. Si sabes que el disco da para la copia y el build:"
    msg_err "   ESPACIO_MARGEN_MB=0 quita el margen, y FIBRAOS_SIN_COMPROBAR_ESPACIO=1 se salta"
    msg_err "   esta comprobación (si el disco se llena a mitad de la copia, se para sin tocar nada)."
    return 1
  fi
  if [[ ${#_ESPACIO_SIN_MEDIR[@]} -gt 0 ]]; then
    msg_info "No pude medir ${_ESPACIO_SIN_MEDIR[*]}: sigo sin comprobar ese espacio."
  else
    msg_ok "Espacio en disco suficiente para la actualización."
  fi
  return 0
}

# Tras una actualización CORRECTA: borra las imágenes de FibraOS que esta actualización
# dejó sin usar. Solo las que eran nuestras antes del build ($1, ids), que ya no usa
# ningún contenedor y que se han quedado sin nombre: `docker rmi` sin -f, así que una
# imagen en uso o con nombre no se toca. Y las colgantes con la etiqueta del proyecto
# Compose de FibraOS (si tu Compose la pone). Ninguna de otros proyectos del servidor.
_limpiar_imagenes_viejas() {
  local antes="$1" ahora id etiquetas proyecto="" n=0
  ahora="$(_imagenes_fibraos)"
  while IFS= read -r id; do
    [[ -n "$id" ]] || continue
    grep -qxF "$id" <<<"$ahora" && continue
    etiquetas="$(docker image inspect -f '{{len .RepoTags}}' "$id" 2>/dev/null)" || continue
    [[ "$etiquetas" == "0" ]] || continue
    docker rmi "$id" >/dev/null 2>&1 && n=$(( n + 1 ))
  done <<<"$antes"
  proyecto="$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project"}}' \
                fibraos-api 2>/dev/null)" || proyecto=""
  if [[ "$proyecto" =~ ^[a-z0-9][a-z0-9_-]*$ ]]; then
    docker image prune -f --filter "label=com.docker.compose.project=${proyecto}" \
      >/dev/null 2>&1 || true
  fi
  if (( n > 0 )); then msg_ok "Imágenes de la versión anterior borradas: ${n}."; fi
  return 0
}
# ── fin del espacio y las copias

line
echo -e " ${GN}FibraOS — Actualizador${CL}  (no instala: solo actualiza)"
line

# ── 1. Pre-flight ────────────────────────────────────────────────────────────
[[ $EUID -eq 0 ]] || { msg_err "Ejecuta como root."; exit 1; }
if [[ ! -d "$APP_DIR" || ! -f "$APP_DIR/$COMPOSE_FILE" ]]; then
  msg_err "No encuentro una instalación de FibraOS en $APP_DIR."
  msg_err "Este script SOLO actualiza. Para instalar de cero usa install.sh."
  exit 1
fi
[[ -f "$APP_DIR/.env" ]] || { msg_err "Falta $APP_DIR/.env — instalación incompleta, no continúo."; exit 1; }
command -v docker >/dev/null || { msg_err "Falta docker."; exit 1; }
docker compose version >/dev/null 2>&1 || { msg_err "Falta el plugin 'docker compose'."; exit 1; }
command -v curl >/dev/null || { msg_err "Falta curl."; exit 1; }
COMPOSE_VER="$(_version_compose)"
if [[ -z "$COMPOSE_VER" ]]; then
  msg_err "AVISO: no sé leer la versión de 'docker compose'. Sigo: antes de cambiar nada se"
  msg_err "       comprueba que tu Compose carga el fichero de la versión nueva."
elif ! _version_ge "$COMPOSE_VER" "$COMPOSE_MIN"; then
  msg_err "Tu Docker Compose es la versión ${COMPOSE_VER}; FibraOS necesita la ${COMPOSE_MIN} o más nueva."
  msg_err "Actualízalo (paquete docker-compose-plugin) y vuelve a lanzar esto."
  msg_err "Tu instalación NO se ha tocado."
  exit 1
fi
# Credenciales de la base desde el .env (para el pg_dump y para leer la revisión de Alembic)
PG_USER="$(_valor_de "$APP_DIR/.env" POSTGRES_USER)"; PG_USER="${PG_USER:-fibraos}"
PG_DB="$(_valor_de "$APP_DIR/.env" POSTGRES_DB)";     PG_DB="${PG_DB:-fibraos}"
msg_ok "Instalación encontrada en $APP_DIR  ·  Docker Compose ${COMPOSE_VER:-?}"

# ── Token de GitHub ──────────────────────────────────────────────────────────
#
# Orden: variable de entorno → fichero → teclado.
#
# El fichero NO lo escribe este script. Teclear el token en cada actualización es lo
# que produce el pegado a medias, y un pegado a medias da un 401 que parece una avería
# del producto; pero guardar solo una credencial en el disco de otra persona no es una
# decisión que le toque tomar a un actualizador. Si quieres dejar de teclearlo:
#
#     install -m 600 /dev/null /root/.fibraos-token
#     printf '%s' 'TU_TOKEN' > /root/.fibraos-token
TOKEN_FILE="${TOKEN_FILE:-/root/.fibraos-token}"
TOKEN_ORIGEN="la variable FIBRAOS_TOKEN"
if [[ -z "$FIBRAOS_TOKEN" && -r "$TOKEN_FILE" ]]; then
  FIBRAOS_TOKEN="$(head -1 "$TOKEN_FILE")"
  TOKEN_ORIGEN="$TOKEN_FILE"
  TOKEN_PERM="$(stat -c '%a' "$TOKEN_FILE" 2>/dev/null || echo '?')"
  if [[ "$TOKEN_PERM" != "600" && "$TOKEN_PERM" != "400" ]]; then
    msg_err "AVISO: $TOKEN_FILE tiene permisos $TOKEN_PERM — cualquier usuario del servidor"
    msg_err "       puede leer tu token. Arréglalo con:  chmod 600 $TOKEN_FILE"
  fi
fi
if [[ -z "$FIBRAOS_TOKEN" && -t 0 ]]; then
  msg_info "Pégalo ENTERO y de una sola vez: un token a medias da un error 401 que parece"
  msg_info "una avería del producto. Para no teclearlo cada vez, ver $TOKEN_FILE en --help."
  read -rsp " $(echo -e "${YW}▶${CL}") Pega el token GitHub de SOLO LECTURA (no se mostrará): " FIBRAOS_TOKEN
  echo
  TOKEN_ORIGEN="lo que se tecleó ahora"
fi
# Un pegado desde un correo o desde el móvil arrastra espacios y saltos de línea. GitHub
# responde 401 sin decir por qué, así que se limpian antes de preguntarle nada.
FIBRAOS_TOKEN="${FIBRAOS_TOKEN//[$' \t\r\n']/}"
[[ -n "$FIBRAOS_TOKEN" ]] || { msg_err "Falta FIBRAOS_TOKEN (token GitHub RO)."; exit 1; }

# ── Hablar con GitHub diciendo qué pasa cuando no se puede ────────────────────
#
# `curl -fsSL` con un token caducado escupe «curl: (22) ... error: 401» y el script
# terminaba con «La actualización falló (exit 22)»: ni una palabra sobre el token. El
# ISP se queda mirando su servidor buscando una avería que no existe. Por eso aquí se
# pide SIN -f, se mira el código HTTP y se explica en palabras.

# Deja el cuerpo en $2, las cabeceras en $2.cab y devuelve el código HTTP por stdout
# (000 = no hubo respuesta).
_gh_get() {   # $1 = URL, $2 = fichero de salida, $3 = tipo de respuesta (opcional)
  local code=""
  # El token no va como argumento (`-H @fichero`): cualquier usuario lo leería con `ps`.
  # Ojo: cuando curl falla del todo YA imprime «000» por el -w, así que un
  # `|| echo 000` de más devolvía «000000» y el mensaje salía como código raro.
  code="$(curl -sSL -o "$2" -D "$2.cab" -w '%{http_code}' \
               -H @<(printf 'Authorization: Bearer %s\n' "$FIBRAOS_TOKEN") \
               -H "Accept: ${3:-application/vnd.github+json}" \
               "$1" 2>/dev/null)" || true
  printf '%s' "${code:-000}"
}

_fallo_github() {   # $1 = código HTTP, $2 = qué se estaba haciendo
  local code="$1" que="$2"
  case "$code" in
    401)
      msg_err "GitHub rechazó el token (HTTP 401) al $que."
      msg_err "El token NO es válido. Casi siempre es una de estas tres:"
      msg_err "   1. caducó — los tokens de GitHub llevan fecha de caducidad;"
      msg_err "   2. se pegó a medias — tiene que ir entero, sin espacios ni saltos;"
      msg_err "   3. se revocó."
      msg_err "Pide uno nuevo a quien te da soporte y vuelve a lanzar esto mismo."
      ;;
    403)
      msg_err "GitHub aceptó el token pero no deja $que (HTTP 403)."
      msg_err "El token existe pero le falta permiso, o se agotó el límite de llamadas."
      msg_err "Necesita permiso de lectura de contenido (Contents: Read) sobre ${REPO}."
      ;;
    404)
      msg_err "GitHub no encuentra ${REPO}@${REF} con ese token (HTTP 404) al $que."
      msg_err "En un repositorio privado, un token sin acceso da 404, no 403: es el mismo"
      msg_err "síntoma que si no existiera. Comprueba que el token es de ESTE producto."
      ;;
    000)
      msg_err "No hubo respuesta de GitHub al $que."
      msg_err "Es tu salida a internet: DNS, cortafuegos o proxy. Compruébalo con:"
      msg_err "   curl -sI https://api.github.com"
      ;;
    *)
      msg_err "GitHub respondió HTTP $code al $que — no esperado."
      ;;
  esac
  case "$code" in
    401|403|404)
      msg_err "Token usado: ${#FIBRAOS_TOKEN} caracteres, de ${TOKEN_ORIGEN}."
      msg_err "(los de GitHub tienen 40 o más; si salen menos, se pegó incompleto)"
      ;;
  esac
  msg_err "Tu instalación NO se ha tocado: sigue funcionando la versión que tenías."
}

# El token caduca y nadie lo recuerda: el día que pasa, la actualización se para con un 401 y
# hay que pedir otro a quien da soporte. GitHub manda la fecha en cada respuesta, así que se
# avisa antes. Un token sin caducidad no trae la cabecera: entonces no se dice nada.
CADUCA_TOKEN=""          # AAAA-MM-DD, o vacío si no consta
CADUCA_TOKEN_DIAS=""     # días completos que le quedan
DIAS_AVISO_TOKEN=30
_leer_caducidad_token() {   # $1 = fichero de cabeceras
  local crudo="" fin=""
  [[ -r "$1" ]] || return 0
  crudo="$(tr -d '\r' < "$1" \
           | sed -n 's/^github-authentication-token-expiration:[[:space:]]*//Ip' | sed -n '1p')" || return 0
  # Solo una fecha con forma de fecha: `date -d` acepta casi cualquier texto.
  [[ "$crudo" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}[[:space:]][0-9:]{8}([[:space:]](UTC|[+-][0-9]{4}))?$ ]] || return 0
  fin="$(date -d "$crudo" +%s 2>/dev/null)" || return 0
  CADUCA_TOKEN="${crudo:0:10}"
  CADUCA_TOKEN_DIAS=$(( (fin - $(date +%s)) / 86400 ))
}
_avisar_caducidad_token() {
  [[ -n "$CADUCA_TOKEN" ]] || return 0
  (( CADUCA_TOKEN_DIAS <= DIAS_AVISO_TOKEN )) || return 0
  local cuando="dentro de ${CADUCA_TOKEN_DIAS} días"
  (( CADUCA_TOKEN_DIAS != 1 )) || cuando="dentro de 1 día"
  (( CADUCA_TOKEN_DIAS > 0 )) || cuando="en menos de un día"
  msg_err "AVISO: tu token de actualizaciones caduca el ${CADUCA_TOKEN} (${cuando})."
  msg_err "       Pide ya uno nuevo a quien te da soporte. FibraOS seguirá funcionando,"
  msg_err "       pero desde ese día no podrás actualizar."
}

# ── 2. Qué versión hay y cuál se instalaría ──────────────────────────────────
CUR_VER="$(cat "$APP_DIR/.fibraos-version" 2>/dev/null || echo "desconocida (instalación previa al versionado)")"
msg_info "Consultando ${REPO}@${REF}…"
# Se captura la respuesta ENTERA antes de extraer: si se hace `curl | grep -m1`,
# grep cierra la tubería al primer match y curl muere con "error 23" (SIGPIPE).
TMP_PRIV="$(mktemp -d /tmp/fibraos.XXXXXXXXXX)"
API_TMP="$TMP_PRIV/version.json"
HTTP_CODE="$(_gh_get "${API_REPO}/commits/${REF}" "$API_TMP")"
if [[ "$HTTP_CODE" != "200" ]]; then
  _fallo_github "$HTTP_CODE" "consultar qué versión hay disponible"
  trap - ERR; exit 1
fi
_leer_caducidad_token "$API_TMP.cab"
API_JSON="$(cat "$API_TMP")"
NEW_SHA="$(printf '%s\n' "$API_JSON" \
           | sed -n 's/^[[:space:]]*"sha"[[:space:]]*:[[:space:]]*"\([a-f0-9]\{7,\}\)".*/\1/p' \
           | sed -n '1p')"
# 200 pero sin sha: la respuesta no es la que se espera (¿un proxy que devuelve HTML?).
[[ -n "$NEW_SHA" ]] || { msg_err "GitHub contestó correctamente pero sin decir la versión de ${REPO}@${REF}."; msg_err "Tu instalación NO se ha tocado."; trap - ERR; exit 1; }
NEW_SHORT="${NEW_SHA:0:8}"

echo
echo -e "  ${BL}Versión actual:${CL} $CUR_VER"
echo -e "  ${BL}Versión nueva:${CL}  ${NEW_SHORT}  (${REPO}@${REF})"
[[ -z "$CADUCA_TOKEN" ]] || echo -e "  ${BL}Tu token vale hasta:${CL} ${CADUCA_TOKEN}"
echo
_avisar_caducidad_token

# Un cambio de clave cortado a medias (deploy/cambiar-clave.sh): la base y el .env pueden tener
# claves distintas. Arrancar la API así mandaría contraseñas ilegibles a las OLTs. Se mira ANTES
# de cualquier camino que arranque algo (también el de «ya estás al día», que recrea la API).
_exigir_sin_cambio_de_clave_a_medias() {
  [[ -d "${FIBRAOS_CLAVE_DIR:-/var/lib/fibraos/cambiar-clave}/pendiente" ]] || return 0
  msg_err "Hay un cambio de la clave del servidor a medias. Termínalo (o deshazlo) antes de actualizar:"
  msg_err "   bash $APP_DIR/deploy/cambiar-clave.sh$([[ "$APP_DIR" == /opt/fibraos ]] || printf ' --app-dir %q' "$APP_DIR")"
  msg_err "Tu instalación NO se ha tocado."
  trap - ERR; exit 1
}
# Lo mismo con una vuelta a la versión anterior a medias (deploy/volver-version.sh): el código y la
# base pueden ser de versiones distintas.
_exigir_sin_vuelta_a_medias() {
  local d="${FIBRAOS_VOLVER_DIR:-/var/lib/fibraos/volver}"
  [[ -d "$d/pendiente" ]] || return 0
  msg_err "Hay una vuelta a la versión anterior a medias. Termínala (--confirmar) o anúlala (--cancelar):"
  msg_err "   bash $d/guion/volver-version.sh --confirmar$([[ "$APP_DIR" == /opt/fibraos ]] || printf ' --app-dir %q' "$APP_DIR")"
  msg_err "Tu instalación NO se ha tocado."
  trap - ERR; exit 1
}
_exigir_sin_cambio_de_clave_a_medias
_exigir_sin_vuelta_a_medias

# ── 2b. .env.traps: en TODOS los caminos, también si ya estás al día ─────────
# Antes solo se creaba al instalar una versión nueva, y los mensajes de la API mandan a
# lanzar update.sh para crearlo: a quien ya estaba al día, update.sh le decía «nada que
# hacer» y se iba sin crearlo. Va DESPUÉS de hablar con GitHub para que un token caducado
# siga queriendo decir «no se ha tocado nada»; con --dry-run solo se dice.
if [[ "$DRY_RUN" -eq 1 ]]; then
  _faltan="$(_env_traps_faltan "$APP_DIR")"
  [[ -z "$_faltan" ]] || \
    msg_info "--dry-run: a $APP_DIR/.env.traps le falta ${_faltan}; una pasada normal lo añadiría."
else
  _asegurar_env_traps "$APP_DIR"
fi

# El fichero dice qué código hay puesto; la imagen, cuál está EN MARCHA (el Dockerfile lo copia
# dentro). Si una actualización se cortó entre las dos cosas (un apagón, o este script antes de
# saber deshacer un corte), no coinciden: decir «ya estás al día» dejaba al ISP con lo viejo.
_version_en_marcha() {
  local v=""
  v="$(cd "$APP_DIR" && docker compose -f "$COMPOSE_FILE" exec -T api cat /app/.fibraos-version 2>/dev/null)" || v=""
  printf '%s' "${v//[$' \t\r\n']/}"
}
REPETIR=0; EN_MARCHA=""
if [[ "$CUR_VER" == "$NEW_SHORT" ]]; then
  EN_MARCHA="$(_version_en_marcha)"
  if [[ -n "$EN_MARCHA" && "$EN_MARCHA" != "$NEW_SHORT" ]]; then
    REPETIR=1
    msg_err "El código ${NEW_SHORT} está descargado, pero lo que está en marcha es ${EN_MARCHA}:"
    msg_err "una actualización anterior se cortó a medias. Se repite entera."
  fi
fi

if [[ "$CUR_VER" == "$NEW_SHORT" && "$REPETIR" -eq 0 ]]; then
  if [[ -z "$EN_MARCHA" ]]; then
    msg_err "No pude comprobar qué versión está en marcha (¿la API está parada?). Si la última"
    msg_err "actualización se cortó, termina de ponerla con:"
    msg_err "   cd $APP_DIR && docker compose -f $COMPOSE_FILE up -d --build"
  fi
  msg_ok "Ya estás en la última versión (${NEW_SHORT}). No hay código que descargar."
  # Si se acaba de añadir algo a .env.traps, la API tiene que recrearse para leerlo: fija
  # la contraseña del rol del receptor al arrancar, y sin TRAPS_KEY no genera credenciales
  # de avisos. `up -d` sin --build recrea SOLO lo que cambió (api, y traps si está en su
  # perfil); la base y los datos no se tocan.
  if [[ -n "$ENV_TRAPS_ANADIDAS" && "$DRY_RUN" -ne 1 ]]; then
    cd "$APP_DIR"
    if ! _publicacion_web_valida; then
      msg_err "No se recrea nada: FibraOS sigue como estaba."
      trap - ERR; exit 1
    fi
    msg_info "Se recrea la API para que lea lo añadido a .env.traps (sin reconstruir nada)…"
    _preparar_perfil_avisos
    _avisar_reinicio_bd
    _parar_api
    if docker compose -f "$COMPOSE_FILE" up -d && _esperar_api; then
      msg_ok "API respondiendo con la configuración de avisos cargada."
    else
      msg_err "La API no responde tras recrearla. El código no ha cambiado."
      _guardar_log_api
      msg_err "Registro completo:  cd $APP_DIR && docker compose -f $COMPOSE_FILE logs --tail 100 api"
      trap - ERR; exit 1
    fi
  fi
  # Y aun así se dice dónde leer los cambios. `NOVEDADES.md` lo escribe una
  # actualización, así que quien ya está al día no lo tiene todavía y se queda sin
  # saber a dónde mirar — que es exactamente el callejón sin salida que se llevó un
  # ISP al buscar un fichero que su instalación no había creado nunca.
  if [[ -f "$APP_DIR/NOVEDADES.md" ]]; then
    echo -e "  ${BL}Novedades:${CL}   $APP_DIR/NOVEDADES.md   (de la última actualización)"
  fi
  [[ -f "$APP_DIR/CHANGELOG.md" ]] && \
    echo -e "  ${BL}Historial:${CL}   $APP_DIR/CHANGELOG.md   (qué cambió en cada versión)"
  trap - ERR; exit 0
fi
# ── 2c. ¿Hay sitio? ANTES de tocar nada ──────────────────────────────────────
# Con el disco lleno, el pg_dump fallaba a medias, la base de producción se quedaba sin
# sitio para escribir y el mensaje culpaba al contenedor db. Ahora se mide antes.
if ! (cd "$APP_DIR" && _comprobar_espacio); then
  if [[ "$DRY_RUN" -eq 1 ]]; then
    msg_err "--dry-run: una pasada normal pararía aquí por falta de espacio. No se ha cambiado nada."
    trap - ERR; exit 0
  fi
  msg_err "Tu instalación NO se ha tocado: sigue funcionando la versión que tenías."
  trap - ERR; exit 1
fi
if [[ "$DRY_RUN" -eq 1 ]]; then
  msg_ok "--dry-run: no se ha cambiado nada."
  trap - ERR; exit 0
fi

# ── 2d. Que no coincida con la copia diaria (deploy/copias.sh) ───────────────
# `pg_dump` sujeta un ACCESS SHARE en todas las tablas mientras dura: la migración que
# corre la API nueva al arrancar se quedaría esperando detrás y esta actualización se
# daría por fallida. Mismo candado que copias.sh y restaurar.sh; se suelta al salir.
# 🔴 En /run/fibraos (de root, 0700), no en /run/lock, donde escribe cualquiera: un
# directorio o un fichero de candado que no son de root (o son enlaces) paran aquí.
FIBRAOS_LOCK_BASE="${FIBRAOS_LOCK_BASE:-/run/fibraos/base.lock}"
_lock_dir="$(dirname "$FIBRAOS_LOCK_BASE")"
if ! command -v flock >/dev/null 2>&1; then
  msg_info "AVISO: no hay «flock»: no puedo coordinarme con la copia diaria (paquete util-linux)."
else
  [[ -e "$_lock_dir" || -L "$_lock_dir" ]] || ( umask 077 && mkdir -m 0700 "$_lock_dir" ) 2>/dev/null || true
  if [[ -L "$_lock_dir" || ! -d "$_lock_dir" || "$(stat -c %u "$_lock_dir" 2>/dev/null)" != "$(id -u)" ]] \
     || (( (8#$(stat -c %a "$_lock_dir" 2>/dev/null || echo 777) & 8#022) != 0 )) \
     || [[ -L "$FIBRAOS_LOCK_BASE" ]] \
     || { [[ -e "$FIBRAOS_LOCK_BASE" ]] && [[ ! -f "$FIBRAOS_LOCK_BASE" || "$(stat -c %u "$FIBRAOS_LOCK_BASE" 2>/dev/null)" != "$(id -u)" ]]; } \
     || ! { exec 9>>"$FIBRAOS_LOCK_BASE"; } 2>/dev/null; then
    msg_err "El candado $FIBRAOS_LOCK_BASE no es de fiar (¿un enlace, o de otro usuario?). Tu instalación"
    msg_err "NO se ha tocado. Míralo con: ls -la $_lock_dir"
    trap - ERR; exit 1
  fi
  if ! flock -n 9; then
    msg_info "La copia diaria de la base está en marcha: espero a que termine (como mucho 30 min)…"
    if ! flock -w 1800 9; then
      msg_err "La copia diaria sigue en marcha tras 30 min. Tu instalación NO se ha tocado:"
      msg_err "vuelve a lanzar la actualización más tarde (míralo con: systemctl status fibraos-copias)."
      trap - ERR; exit 1
    fi
  fi
fi

# Otra vez, ya con el candado: pudo empezar mientras se consultaba GitHub.
_exigir_sin_cambio_de_clave_a_medias
_exigir_sin_vuelta_a_medias

# ── 3. Backup (antes de tocar nada) ──────────────────────────────────────────
# Una copia que falla se BORRA entera (también su copia del .env) y no cuenta entre las
# que se conservan: antes quedaba una carpeta con el .env y sin base, y como la rotación
# contaba carpetas, cinco actualizaciones fallidas se llevaban las cinco copias buenas.
_copia_fallida() {   # $1.. = qué pasó (líneas). Borra la carpeta de esta copia y sale.
  local l
  [[ -n "$BACKUP_DIR" && -d "$BACKUP_DIR" ]] && rm -rf "$BACKUP_DIR"
  BACKUP_DIR=""
  for l in "$@"; do msg_err "$l"; done
  msg_err "Aborto por seguridad: tu instalación NO se ha tocado y la copia a medias se ha borrado."
  msg_err "Usa --no-backup solo si sabes lo que haces."
  _borrar_tmp; trap - ERR EXIT; exit 1
}

EN_CURSO=1
if [[ "$DO_BACKUP" -eq 1 ]]; then
  BACKUP_DIR="${BACKUP_ROOT}/$(date +%Y-%m-%d_%H%M%S)"
  mkdir -p "$BACKUP_DIR"
  # 🔴 Aquí van el .env (SECRET_KEY, contraseña de la base) y el volcado entero de la base:
  # solo para el dueño. Con la umask por defecto quedaban legibles por cualquier usuario.
  chmod 700 "$BACKUP_DIR"
  msg_info "Backup en $BACKUP_DIR …"
  # Instalaciones de antes de 2026-11-04 crearon el .env con 644: se cierra a «otros» una
  # vez (sin quitar el grupo, por si el ISP lanza Compose con un usuario de ese grupo).
  chmod o-rwx "$APP_DIR/.env"
  if ! cp -p "$APP_DIR/.env" "$BACKUP_DIR/.env" \
     || ! cp -p "$APP_DIR/.env.traps" "$BACKUP_DIR/.env.traps"; then
    _copia_fallida "No pude copiar el .env o el .env.traps a $BACKUP_DIR."
  fi
  # El volcado se escribe como .parcial y solo se renombra al terminar bien: un corte de
  # luz a mitad deja un .parcial, que nadie confundirá con una copia buena (ni la rotación).
  # Su stderr se GUARDA (antes iba a /dev/null y el mensaje culpaba siempre al contenedor
  # db, también con el disco lleno). Se captura en memoria: con el disco lleno no se podría
  # escribir en un fichero.
  _dump_err=""
  if _dump_err="$( { ( cd "$APP_DIR" && docker compose -f "$COMPOSE_FILE" exec -T db \
         pg_dump -U "$PG_USER" "$PG_DB" ) | gzip > "$BACKUP_DIR/db.sql.gz.parcial"; } 2>&1 )" \
     && [[ -s "$BACKUP_DIR/db.sql.gz.parcial" ]] \
     && mv "$BACKUP_DIR/db.sql.gz.parcial" "$BACKUP_DIR/db.sql.gz"; then
    msg_ok "Backup BD: $(du -h "$BACKUP_DIR/db.sql.gz" | cut -f1)  ·  .env y .env.traps copiados"
  else
    _dump_motivo="No pude hacer el volcado de la base de datos."
    _dump_libre="$(_kb_libres "$BACKUP_DIR")"
    if grep -qi 'no space left' <<<"$_dump_err" \
       || { [[ -n "$_dump_libre" ]] && (( _dump_libre < 102400 )); }; then
      _dump_motivo="No pude hacer el volcado de la base: el disco se llenó mientras se copiaba ($(_montaje "$BACKUP_DIR")). Sin espacio en disco: libera espacio y vuelve a lanzar esto."
    elif [[ -z "$(docker ps -q --filter 'name=^fibraos-db$' --filter 'status=running' 2>/dev/null || true)" ]]; then
      _dump_motivo="No pude hacer el volcado de la base: el contenedor fibraos-db no está en marcha (míralo con: cd $APP_DIR && docker compose -f $COMPOSE_FILE ps db)."
    fi
    _dump_lineas=()
    if [[ -n "$_dump_err" ]]; then
      _dump_filtrado="$(printf '%s\n' "$_dump_err" | _filtrar_secretos | tail -n 8)" || _dump_filtrado=""
      if [[ -n "$_dump_filtrado" ]]; then
        _dump_lineas+=("Lo que dijo el volcado (sin contraseñas):")
        while IFS= read -r _l; do _dump_lineas+=("     $_l"); done <<<"$_dump_filtrado"
      fi
    fi
    _copia_fallida "$_dump_motivo" ${_dump_lineas[@]+"${_dump_lineas[@]}"}
  fi
  # De qué versión es esta copia: para volver a ella hay que instalar ESE código (o uno
  # más nuevo) antes de cargar el volcado. 600, como el resto de la carpeta.
  _rev_copia="$(cd "$APP_DIR" && _revision_bd)" || _rev_copia=""
  if ! ( umask 077
         { echo "# Copia hecha por update.sh el $(date '+%Y-%m-%d %H:%M:%S %z')"
           echo "version=${CUR_VER}"
           echo "revision_alembic=${_rev_copia:-desconocida}"
         } > "$BACKUP_DIR/version.txt" ) 2>/dev/null; then
    msg_err "AVISO: no pude escribir $BACKUP_DIR/version.txt (la copia de la base sí está)."
  fi
  # El código que se sustituye, para poder volver a él días después sin depender de GitHub
  # (deploy/volver-version.sh). Sin el .env, que ya va aparte. Unos 10 MB. Si falla no se para:
  # la base está copiada, y ese código también se puede descargar.
  if ! ( cd "$APP_DIR" && tar czf "$BACKUP_DIR/codigo.tgz.parcial" --exclude='./.env*' \
           --exclude='./.git' --exclude=node_modules . ) 2>/dev/null \
     || ! mv "$BACKUP_DIR/codigo.tgz.parcial" "$BACKUP_DIR/codigo.tgz"; then
    rm -f "$BACKUP_DIR/codigo.tgz.parcial"
    msg_err "AVISO: no pude guardar el código actual en la copia (la base sí está copiada)."
  fi
  # Rotación: se conservan las últimas $KEEP_BACKUPS copias COMPLETAS (con volcado).
  _rotar_copias "$KEEP_BACKUPS"
  mapfile -t _incompletas < <(_copias_incompletas "$BACKUP_DIR")
  if [[ ${#_incompletas[@]} -gt 0 ]]; then
    msg_info "Hay ${#_incompletas[@]} carpeta(s) de copia SIN volcado de la base, de actualizaciones"
    msg_info "anteriores que fallaron. No cuentan entre las ${KEEP_BACKUPS} que se conservan ni se"
    msg_info "borran solas: llevan una copia de tu .env. Si no las necesitas:"
    for _d in "${_incompletas[@]}"; do echo "    rm -rf $_d"; done
  fi
else
  msg_info "Backup OMITIDO (--no-backup)."
fi

# ── 4. Descargar el código nuevo ─────────────────────────────────────────────
NEW_DIR="${APP_DIR}.new.$$"
mkdir -p "$NEW_DIR"
msg_info "Descargando código ${NEW_SHORT}…"
# Sin `-f` y mirando el código: si el token caducó ENTRE la consulta de arriba y esta
# descarga —o si tiene permiso para ver el repositorio pero no para bajarlo—, lo que
# veía el ISP era «exit 22» y ninguna pista de que el problema fuese su token.
# Se baja NEW_SHA y no la rama: la copia de antes tarda minutos, y si entre medias se publica
# otra versión se instalaba esa apuntada con el número de la anterior.
HTTP_CODE="$(_gh_get "${API_REPO}/tarball/${NEW_SHA}" "$TMP_PRIV/codigo.tgz")"
if [[ "$HTTP_CODE" != "200" ]]; then
  _fallo_github "$HTTP_CODE" "descargar el código"
  rm -rf "$NEW_DIR"; NEW_DIR=""
  _borrar_tmp; trap - ERR EXIT; exit 1
fi
tar xzf "$TMP_PRIV/codigo.tgz" -C "$NEW_DIR" --strip-components=1
rm -f "$TMP_PRIV/codigo.tgz"
unset FIBRAOS_TOKEN
[[ -f "$NEW_DIR/$COMPOSE_FILE" ]] || { msg_err "El tarball no trae $COMPOSE_FILE — abortando."; exit 1; }

# ── 4b. ¿Qué trae esta actualización? ────────────────────────────────────────
#
# El registro de cambios viajaba en el tarball desde siempre, pero **nadie apuntaba a
# él**: el actualizador decía "14551cd0 → ea325f04" y ya está. Un ISP no tiene forma de
# saber qué se arregló ni qué debería probar, y el repositorio es privado, así que
# tampoco puede mirarlo en la web.
#
# Se extraen solo las secciones NUEVAS: las que están en el CHANGELOG que se acaba de
# descargar y no en el que ya tenía instalado. Así lo que se lee es exactamente lo que
# cambia para él, no el historial entero.
#
# Se calcula AQUÍ porque es el único momento en que existen las dos versiones del
# fichero a la vez: después del intercambio, la vieja ya no está en su sitio.
NOVEDADES_TMP="$TMP_PRIV/novedades.md"

_extraer_novedades() {   # $1 = CHANGELOG instalado, $2 = CHANGELOG nuevo
  [[ -f "$2" ]] || return 1
  if [[ ! -f "$1" ]]; then
    # Instalación anterior al registro de cambios: se enseña solo la última entrada,
    # que es lo útil. Volcar el historial completo sería ruido.
    awk '/^## /{n++} n==1' "$2"
    return 0
  fi
  # Se recorre el nuevo desde arriba y se corta en la primera sección que ya conocía.
  awk -v instalado="$1" '
    BEGIN { while ((getline l < instalado) > 0) if (l ~ /^## /) conocida[l] = 1 }
    /^## / && ($0 in conocida) { exit }
    /^## / { dentro = 1 }
    dentro { print }
  ' "$2"
}

_extraer_novedades "$APP_DIR/CHANGELOG.md" "$NEW_DIR/CHANGELOG.md" > "$NOVEDADES_TMP" 2>/dev/null || true

# ── 5. Conservar configuración y datos locales ───────────────────────────────
# .env es lo único imprescindible (SECRET_KEY + password BD). Nunca se regenera.
cp -p "$APP_DIR/.env" "$NEW_DIR/.env"
chmod o-rwx "$NEW_DIR/.env"   # con o sin backup (--no-backup), nunca legible por «otros»
# 🔴 .env.traps viaja igual que el .env: su TRAPS_KEY cifra las credenciales de avisos, y
# perderla las dejaría ilegibles (habría que regenerarlas y reconfigurar cada OLT). Ya
# existe seguro (paso 2b); si no se pudiera copiar, se para aquí, antes del intercambio.
cp -p "$APP_DIR/.env.traps" "$NEW_DIR/.env.traps"
echo "$NEW_SHORT" > "$NEW_DIR/.fibraos-version"
msg_ok ".env y .env.traps conservados (misma SECRET_KEY y TRAPS_KEY → credenciales intactas)"

# ── 5a. Dónde se publica el nginx (FIBRAOS_WEB_PUBLICAR, opcional) ──────────
# «80» (todas las interfaces, el de siempre) o «127.0.0.1:8080» con un proxy en este
# mismo servidor. Mal escrito, `docker compose config` fallaría justo abajo culpando a
# tu Compose. Se para AQUÍ, antes del intercambio: la instalación sigue intacta.
if ! (cd "$NEW_DIR" && _publicacion_web_valida); then
  cleanup_on_err 1
fi

# ── 5b. ¿Tu Docker Compose entiende la versión nueva? ────────────────────────
# ANTES del intercambio: si no, el `up` fallaría con la versión nueva ya puesta. Esto es
# lo que de verdad protege de un fichero que pida un Compose más nuevo que el tuyo (la
# versión mínima de arriba es solo un aviso rápido).
if ! _cfg_err="$(cd "$NEW_DIR" && docker compose -f "$COMPOSE_FILE" config -q 2>&1)"; then
  msg_err "Tu Docker Compose (${COMPOSE_VER:-versión desconocida}) no puede cargar el $COMPOSE_FILE"
  msg_err "de la versión nueva:"
  printf '%s\n' "$_cfg_err" | head -5 | sed 's/^/     /' >&2
  msg_err "Actualiza Docker Compose (paquete docker-compose-plugin) y vuelve a lanzar esto."
  cleanup_on_err 1
fi

# La revisión de Alembic justo antes del cambio: si la vuelta atrás la encuentra distinta,
# es que la API nueva ya migró la base y el código anterior no arrancaría contra ella.
REV_ANTES="$(cd "$APP_DIR" && _revision_bd)"

# ── 6. Intercambio + arranque ────────────────────────────────────────────────
OLD_DIR="${APP_DIR}.old.$$"
msg_info "Aplicando la nueva versión…"
SWAPPED=1   # ANTES del primer mv: si algo falla entre los dos, $OLD_DIR vuelve a su sitio
mv "$APP_DIR" "$OLD_DIR"
mv "$NEW_DIR" "$APP_DIR"
NEW_DIR=""

msg_info "Reconstruyendo y levantando el stack (puede tardar unos minutos)…"
cd "$APP_DIR"

# ── Receptor de avisos (perfil opcional «avisos») ────────────────────────────
# .env.traps ya existe (paso 2b) y viajó con el .env. Aquí solo se decide si el receptor
# arranca en esta pasada, y se avisa si la base va a reiniciarse.
_preparar_perfil_avisos
_avisar_reinicio_bd

# Las imágenes de FibraOS de ANTES del build: tras un arranque correcto se borran las que
# se hayan quedado sin usar (paso 7b). Antes se acumulaban una por actualización.
IMAGENES_ANTES="$(_imagenes_fibraos)"
docker compose -f "$COMPOSE_FILE" build   # con el panel en marcha: es lo que más tarda
_parar_api
docker compose -f "$COMPOSE_FILE" up -d --build
_API_DESDE=$SECONDS

# ── 7. Health check ──────────────────────────────────────────────────────────
msg_info "Esperando a que la API responda…"
OK=0
_vueltas=0
_prorroga=0
while true; do
  if _esperar_api 60 rendirse; then
    OK=1
    break
  elif _api_en_bucle; then
    msg_err "La API se cae cada vez que arranca: no espero más."
    break
  elif [[ "$_vueltas" -lt 10 ]] && _migrando; then
    # Una migración larga (una base grande, un disco lento) no es un fallo. Deshacerla a los 3
    # minutos dejaría a ese ISP sin poder actualizar nunca. Con tope: unos 30 minutos.
    _vueltas=$((_vueltas + 1))
    msg_info "La base se está adaptando a la versión nueva. En una base grande tarda; sigo esperando…"
  elif [[ "$_prorroga" -eq 0 ]] && _base_migrada; then
    # La base ya cambió de revisión: el código anterior no arrancaría contra ella, así que
    # rendirse ahora no arregla nada. Puede que solo esté tardando: se le da más tiempo.
    _prorroga=1
    msg_info "La base ya se migró y la API aún no responde: le doy 3 minutos más…"
  else
    break
  fi
done
if [[ "$OK" -ne 1 ]]; then
  msg_err "La API no respondió tras la actualización."
  docker compose -f "$COMPOSE_FILE" ps || true
  # `exit 1` NO dispara la trampa ERR: hay que llamar a la vuelta atrás a mano.
  cleanup_on_err 1
fi

# Éxito → limpiar la copia anterior. Primero se quitan las trampas: un corte a mitad del
# borrado no puede «volver» a un código anterior que ya está medio borrado.
EN_CURSO=0
SWAPPED=0
trap - ERR EXIT
rm -rf "$OLD_DIR" || msg_err "No pude borrar $OLD_DIR (el código anterior, ya sin uso): bórralo a mano."
# Las que dejó un apagón en una actualización anterior: no se borran solas, llevan tu .env.
for _d in "$APP_DIR".old.* "$APP_DIR".new.*; do
  [[ -d "$_d" ]] || continue
  msg_info "Queda una carpeta de una actualización que se cortó. Lleva una copia de tu .env. Si no la necesitas:"
  echo "    rm -rf $_d"
done

# ── 7a. HTTPS, si está encendido (deploy/https.sh) ──────────────────────────
# Sin la trampa ERR: un fallo aquí se dice, pero no deshace una actualización buena.
if [[ -f "$APP_DIR/deploy/https.sh" ]]; then
  # shellcheck source=SCRIPTDIR/copias.sh
  ( export APP_DIR; source "$APP_DIR/deploy/copias.sh" && _levantar_https ) \
    || msg_err "AVISO: no pude poner HTTPS al día. Míralo con: bash $APP_DIR/deploy/https.sh --estado"
fi

# ── 7b. Imágenes que esta actualización dejó sin usar ───────────────────────
# Después de quitar la trampa: un fallo aquí no puede deshacer una actualización buena.
_limpiar_imagenes_viejas "$IMAGENES_ANTES" || true

# ── 7c. Copia diaria fuera de la máquina (deploy/copias.sh) ─────────────────
# Las instalaciones que ya existían no vuelven a pasar por el instalador: aquí se programa
# (o se rehace, si cambió) su temporizador. Después de la trampa ERR, como 7b: un fallo
# aquí se dice, pero no deshace una actualización buena. Una versión sin copias.sh
# (REF= a una antigua) no tiene nada que programar.
if [[ -f "$APP_DIR/deploy/copias.sh" ]]; then
  ( export APP_DIR; bash "$APP_DIR/deploy/copias.sh" --instalar ) \
    || msg_err "No pude programar la copia diaria: lánzalo a mano con  bash $APP_DIR/deploy/copias.sh --instalar"
fi

# ── 7d. Aviso de versión nueva en el panel (deploy/aviso-version.sh) ────────
# Mira una vez al día si hay versión nueva y lo deja escrito para el panel. No actualiza nada. Aquí
# por lo mismo que 7c: las instalaciones que ya existían no vuelven a pasar por el instalador.
if [[ -f "$APP_DIR/deploy/aviso-version.sh" ]]; then
  ( export APP_DIR; bash "$APP_DIR/deploy/aviso-version.sh" --instalar ) \
    || msg_err "No pude programar el aviso de versión nueva: bash $APP_DIR/deploy/aviso-version.sh --instalar"
fi

line
msg_ok "FibraOS actualizado: ${CUR_VER}  →  ${NEW_SHORT}"
if [[ "$SECONDS" -lt 60 ]]; then echo "  Duró menos de 1 min"; else echo "  Duró $(( (SECONDS + 30) / 60 )) min"; fi
line

# ── 8. Qué ha cambiado ───────────────────────────────────────────────────────
# Se guarda SIEMPRE en un sitio fijo, y en la terminal se enseña un resumen: las
# entradas largas no caben en pantalla y lo que importa es que sepa dónde está el texto
# completo para leerlo con calma y probar lo que le afecte.
NOVEDADES_FILE="$APP_DIR/NOVEDADES.md"
if [[ -s "$NOVEDADES_TMP" ]]; then
  {
    echo "# Novedades de esta actualización"
    echo
    echo "Instalado el $(date '+%Y-%m-%d %H:%M') · versión ${CUR_VER} → ${NEW_SHORT}"
    echo
    cat "$NOVEDADES_TMP"
  } > "$NOVEDADES_FILE"

  TOTAL=$(wc -l < "$NOVEDADES_TMP")
  echo -e "  ${BL}Qué ha cambiado:${CL}"
  echo
  sed -n '1,40p' "$NOVEDADES_TMP" | sed 's/^/  /'
  if [[ "$TOTAL" -gt 40 ]]; then
    echo
    echo -e "  ${YW}… $((TOTAL - 40)) líneas más.${CL}"
  fi
  echo
  line
  echo -e "  ${BL}Novedades:${CL}   $NOVEDADES_FILE   ${GN}← qué se corrigió y qué probar${CL}"
else
  echo -e "  ${BL}Novedades:${CL}   (esta versión no trae entrada en el registro de cambios)"
fi
echo -e "  ${BL}Historial:${CL}   $APP_DIR/CHANGELOG.md   (todas las versiones)"
_borrar_tmp

echo -e "  ${BL}Datos:${CL}       intactos (volumen postgres_data)"
echo -e "  ${BL}Config:${CL}      $APP_DIR/.env y .env.traps conservados (mismas SECRET_KEY y TRAPS_KEY)"
[[ -n "$BACKUP_DIR" ]] && echo -e "  ${BL}Backup:${CL}      $BACKUP_DIR"
[[ -f "$APP_DIR/deploy/volver-version.sh" ]] && \
  echo -e "  ${BL}¿No te sirve?${CL} bash $APP_DIR/deploy/volver-version.sh   (ensayo: enseña qué se perdería)"
echo -e "  ${BL}Logs:${CL}        docker compose -f $APP_DIR/$COMPOSE_FILE logs -f api"
line
# Otra vez y al final: el aviso de la fase 7c queda muchas pantallas arriba.
if [[ -f "$APP_DIR/deploy/copias.sh" && -z "$(_valor_de "$APP_DIR/.env" FIBRAOS_COPIAS_DESTINO)" ]]; then
  msg_err "AVISO: no se está haciendo la copia diaria, porque falta decir dónde: $APP_DIR/docs/GUIA-DE-OPERACION.md, sección 7."
fi
_avisar_caducidad_token
