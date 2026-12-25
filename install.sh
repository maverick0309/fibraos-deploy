#!/usr/bin/env bash
# ==============================================================================
# FibraOS — Instalador para Proxmox VE (LXC)
# ------------------------------------------------------------------------------
# Detecta automáticamente la versión de Proxmox VE y aplica la configuración
# correcta para Docker en LXC unprivileged:
#
#   PVE 8 (Debian 12, kernel 6.2-6.8):
#     - AppArmor unconfined + reglas cgroup2 en el config del LXC
#     - fuse-overlayfs como storage driver de Docker
#
#   PVE 9 (Debian 13, kernel 6.8+):
#     - AppArmor unconfined en el config del LXC
#     - overlay2 nativo (kernel 6.8+ lo soporta sin fuse)
#     - Plantilla Debian 13 (fallback a Debian 12)
#
# USO (en el HOST Proxmox, como root):
#   FIBRAOS_TOKEN=github_pat_xxx ./install.sh
#
# Variables de entorno (todas opcionales salvo el token):
#   FIBRAOS_TOKEN   token GitHub RO (si no se pasa, se pide por prompt)
#   REPO            repo privado (def: maverick0309/fibra-os)
#   REF             rama/tag (def: main)
#   CTID            id del contenedor (def: siguiente libre)
#   CT_HOSTNAME     nombre del CT (def: FibraOS)
#   DISK_GB RAM_MB CORES   recursos (def: 20 / 4096 / 2)
#   BRIDGE STORAGE TEMPLATE_STORAGE   red/almacenamiento (def: vmbr0 / local-lvm / local)
#   NET_MODE        dhcp | static (si vacío y hay TTY, se pregunta)
#   IP_CIDR         ej: 192.0.2.50/24  (solo modo static)
#   GATEWAY         ej: 192.0.2.1      (solo modo static)
#   ISP_NAME        nombre de tu ISP (si vacío y hay TTY, se pregunta; def: Mi ISP)
#   ADMIN_EMAIL     email del administrador, con el que entras (si vacío y hay TTY,
#                   se pregunta; def: admin@<slug>.local)
#   ISP_SLUG        identificador corto del ISP (def: sale del nombre)
#   ADMIN_PASSWORD  contraseña del admin, 8+ caracteres (def: una aleatoria)
#   ADMIN_NAME      nombre visible del admin (def: Admin)
#
# Nada de esto puede contener saltos de línea. Comillas, $, `, \ y & sí valen: los datos
# viajan al contenedor por la entrada estándar, nunca dentro del texto de un script, y la
# contraseña no aparece en `ps` ni en el historial.
# ==============================================================================
set -Eeuo pipefail

export PATH="$PATH:/usr/sbin:/usr/local/sbin:/sbin"

# ── Config (env con defaults) ─────────────────────────────────────────────────
REPO="${REPO:-maverick0309/fibra-os}"
REF="${REF:-main}"
HOSTNAME_CT="${CT_HOSTNAME:-FibraOS}"
DISK_GB="${DISK_GB:-20}"
RAM_MB="${RAM_MB:-4096}"
CORES="${CORES:-2}"
BRIDGE="${BRIDGE:-vmbr0}"
STORAGE="${STORAGE:-local-lvm}"
TEMPLATE_STORAGE="${TEMPLATE_STORAGE:-local}"
NET_MODE="${NET_MODE:-}"
IP_CIDR="${IP_CIDR:-}"
GATEWAY="${GATEWAY:-}"
# Vacíos = se preguntan (con TTY) o se rellenan con un valor por defecto (sin TTY).
ISP_NAME="${ISP_NAME:-}"
ISP_SLUG="${ISP_SLUG:-}"
ADMIN_EMAIL="${ADMIN_EMAIL:-}"
ADMIN_NAME="${ADMIN_NAME:-Admin}"
ADMIN_PASSWORD="${ADMIN_PASSWORD:-}"
FIBRAOS_TOKEN="${FIBRAOS_TOKEN:-}"
CTID="${CTID:-}"

# ── Logging ───────────────────────────────────────────────────────────────────
if [[ -t 1 ]]; then
  RD=$'\033[01;31m'; GN=$'\033[1;92m'; YW=$'\033[33m'; BL=$'\033[36m'; CL=$'\033[m'
else
  RD=""; GN=""; YW=""; BL=""; CL=""
fi
msg_info() { echo -e " ${YW}▶${CL} $*"; }
msg_ok()   { echo -e " ${GN}✔${CL} $*"; }
msg_err()  { echo -e " ${RD}✘${CL} $*" >&2; }
line()     { echo -e "${BL}------------------------------------------------------------${CL}"; }

# ── Datos del ISP: validación (sin tocar nada) ───────────────────────────────
# (tests/test_instalador_primer_dia.py ejecuta este bloque suelto, sin Proxmox)

# La MISMA forma de dirección que acepta el correo del producto (api/services/correo.py,
# `_DIRECCION`) y que vuelve a comprobar scripts/bootstrap_isp.py.
_RE_EMAIL='^[A-Za-z0-9._%+-]{1,64}@[A-Za-z0-9-]{1,63}(\.[A-Za-z0-9-]{1,63})+$'
_RE_SLUG='^[a-z0-9][a-z0-9-]{0,49}$'

_recortar() {   # quita espacios al principio y al final
  local v="$1"
  v="${v#"${v%%[![:space:]]*}"}"
  v="${v%"${v##*[![:space:]]}"}"
  printf '%s' "$v"
}

_texto_valido() {   # $1 = texto, $2 = máximo. Una línea, sin caracteres de control
  [[ -n "$1" && ${#1} -le $2 && "$1" != *[[:cntrl:]]* ]]
}

_email_valido() { [[ ${#1} -le 255 && "$1" =~ $_RE_EMAIL ]]; }

_slug_valido() { [[ "$1" =~ $_RE_SLUG ]]; }

_clave_valida() { [[ ${#1} -ge 8 && "$1" != *$'\n'* && "$1" != *$'\r'* ]]; }

_slug_de() {   # «Red Norte, S.A.» → «red-norte-s-a». Nunca vacío (acentos: según iconv/locale).
  local s
  s="$(printf '%s' "$1" | iconv -f UTF-8 -t ASCII//TRANSLIT 2>/dev/null)" || s="$1"
  s="${s,,}"
  s="$(printf '%s' "$s" | tr -cs 'a-z0-9' '-')"
  s="${s#-}"; s="${s:0:50}"; s="${s%-}"
  printf '%s' "${s:-isp}"
}

# Rellena ISP_NAME, ISP_SLUG y ADMIN_EMAIL: pregunta lo que no vino del entorno si hay
# TTY ($1 = 1), y si no usa los valores por defecto. 0 si todo vale; 1 (y lo dice) si no.
_datos_del_isp() {
  local tty="${1:-0}" v
  if [[ -z "$ISP_NAME" && "$tty" -eq 1 ]]; then
    while :; do
      read -rp " $(echo -e "${YW}▶${CL}") Nombre de tu ISP (como lo verán tus usuarios) [Mi ISP]: " v
      v="$(_recortar "${v:-Mi ISP}")"
      _texto_valido "$v" 100 && { ISP_NAME="$v"; break; }
      msg_err "El nombre tiene que tener entre 1 y 100 caracteres, en una sola línea."
    done
  fi
  ISP_NAME="$(_recortar "${ISP_NAME:-Mi ISP}")"
  if ! _texto_valido "$ISP_NAME" 100; then
    msg_err "ISP_NAME no vale: entre 1 y 100 caracteres, en una sola línea."
    return 1
  fi
  [[ -n "$ISP_SLUG" ]] || ISP_SLUG="$(_slug_de "$ISP_NAME")"
  if ! _slug_valido "$ISP_SLUG"; then
    msg_err "ISP_SLUG=«${ISP_SLUG}» no vale: minúsculas, números y guiones (hasta 50)."
    return 1
  fi
  if [[ -z "$ADMIN_EMAIL" && "$tty" -eq 1 ]]; then
    echo -e " ${BL}El email del administrador es el usuario con el que entrarás. FibraOS también lo${CL}"
    echo -e " ${BL}usa para avisarte (por ejemplo, si alguien te restablece el segundo factor).${CL}"
    while :; do
      read -rp " $(echo -e "${YW}▶${CL}") Email del administrador [admin@${ISP_SLUG}.local]: " v
      v="$(_recortar "${v:-admin@${ISP_SLUG}.local}")"
      v="${v,,}"
      _email_valido "$v" && { ADMIN_EMAIL="$v"; break; }
      msg_err "Ese email no vale: forma nombre@dominio.tld, sin espacios."
    done
  fi
  ADMIN_EMAIL="$(_recortar "${ADMIN_EMAIL:-admin@${ISP_SLUG}.local}")"
  ADMIN_EMAIL="${ADMIN_EMAIL,,}"   # bootstrap_isp.py lo guarda en minúsculas
  if ! _email_valido "$ADMIN_EMAIL"; then
    msg_err "ADMIN_EMAIL=«${ADMIN_EMAIL}» no es un email válido (nombre@dominio.tld)."
    return 1
  fi
  ADMIN_NAME="$(_recortar "${ADMIN_NAME:-Admin}")"
  if ! _texto_valido "$ADMIN_NAME" 100; then
    msg_err "ADMIN_NAME no vale: entre 1 y 100 caracteres, en una sola línea."
    return 1
  fi
  if [[ -n "$ADMIN_PASSWORD" ]] && ! _clave_valida "$ADMIN_PASSWORD"; then
    msg_err "ADMIN_PASSWORD tiene que tener al menos 8 caracteres y ningún salto de línea."
    return 1
  fi
  return 0
}

# Cada dato viaja al contenedor como UNA línea en base64: así ninguna comilla, `$`, `\`,
# acento o `&` puede cambiar el script que lo recibe, y nada queda en `ps` ni en disco.
_linea_b64() { printf '%s' "$1" | base64 -w0; printf '\n'; }
# ── fin de la validación de los datos del ISP

CREATED_CTID=""
SUCCESS=0
cleanup_on_exit() {
  local code=$?
  if [[ "$SUCCESS" -ne 1 && -n "$CREATED_CTID" ]]; then
    msg_info "Limpiando el contenedor $CREATED_CTID que quedó a medias…"
    pct stop "$CREATED_CTID" &>/dev/null || true
    pct destroy "$CREATED_CTID" &>/dev/null || true
    msg_ok "Contenedor $CREATED_CTID eliminado. Corrige el problema y reintenta."
  fi
  exit "$code"
}
trap cleanup_on_exit EXIT

# ── Pre-flight ────────────────────────────────────────────────────────────────
line
echo -e " ${GN}FibraOS — Instalador Proxmox VE (LXC)${CL}"
line
[[ $EUID -eq 0 ]]            || { msg_err "Ejecuta como root en el host Proxmox."; exit 1; }
command -v pct   >/dev/null  || { msg_err "No es un host Proxmox VE (falta 'pct')."; exit 1; }
command -v pvesh >/dev/null  || { msg_err "No es un host Proxmox VE (falta 'pvesh')."; exit 1; }
command -v pveam >/dev/null  || { msg_err "No es un host Proxmox VE (falta 'pveam')."; exit 1; }

# ── Detectar versión de Proxmox VE ───────────────────────────────────────────
PVE_MAJOR="$(pveversion 2>/dev/null | grep -oP 'pve-manager/\K[0-9]+' | head -1 || echo 0)"
msg_info "Proxmox VE detectado: versión mayor ${PVE_MAJOR}"

case "$PVE_MAJOR" in
  8)
    msg_ok "PVE 8 — modo: AppArmor unconfined + cgroup2 + fuse-overlayfs"
    TEMPLATE_SEARCH="debian-12-standard"
    TEMPLATE_FALLBACK=""
    USE_FUSE_OVERLAYFS="yes"
    LXC_EXTRA_CONF="lxc.apparmor.profile: unconfined
lxc.cap.drop:
lxc.cgroup2.devices.allow: a
lxc.mount.auto: \"proc:rw sys:rw\""
    ;;
  9)
    msg_ok "PVE 9 — modo: AppArmor unconfined + overlay2 nativo"
    TEMPLATE_SEARCH="debian-13-standard"
    TEMPLATE_FALLBACK="debian-12-standard"
    USE_FUSE_OVERLAYFS="no"
    LXC_EXTRA_CONF="lxc.apparmor.profile: unconfined
lxc.cap.drop:"
    ;;
  *)
    msg_err "Versión de Proxmox VE no reconocida (detectado: ${PVE_MAJOR})."
    msg_err "Este script soporta PVE 8 y PVE 9."
    if [[ -t 0 ]]; then
      read -rp " $(echo -e "${YW}▶${CL}") ¿Continuar igualmente con modo PVE 8? [s/N]: " _confirm
      if [[ "$_confirm" =~ ^[sS]$ ]]; then
        msg_info "Continuando en modo PVE 8 (puede que no funcione)…"
        TEMPLATE_SEARCH="debian-12-standard"
        TEMPLATE_FALLBACK=""
        USE_FUSE_OVERLAYFS="yes"
        LXC_EXTRA_CONF="lxc.apparmor.profile: unconfined
lxc.cap.drop:
lxc.cgroup2.devices.allow: a
lxc.mount.auto: \"proc:rw sys:rw\""
      else
        exit 1
      fi
    else
      exit 1
    fi
    ;;
esac

# ── Token GitHub ──────────────────────────────────────────────────────────────
if [[ -z "$FIBRAOS_TOKEN" ]]; then
  if [[ -t 0 ]]; then
    read -rsp " $(echo -e "${YW}▶${CL}") Pega el token GitHub de SOLO LECTURA (no se mostrará): " FIBRAOS_TOKEN
    echo
  fi
fi
[[ -n "$FIBRAOS_TOKEN" ]] || { msg_err "Falta FIBRAOS_TOKEN (token GitHub RO)."; exit 1; }

msg_info "Validando el token contra $REPO…"
http=$(curl -s -o /dev/null -w '%{http_code}' \
  -H "Authorization: Bearer ${FIBRAOS_TOKEN}" \
  -H "Accept: application/vnd.github+json" \
  "https://api.github.com/repos/${REPO}") || true
if [[ "$http" != "200" ]]; then
  msg_err "El token no puede leer ${REPO} (HTTP $http). Verifica scope Contents:Read."
  exit 1
fi
msg_ok "Token válido."

# ── Qué versión se instala ───────────────────────────────────────────────────
# Se resuelve el commit EXACTO y se descarga ese, no «lo que haya en ${REF} dentro de un
# rato». Con él se escribe .fibraos-version, igual que update.sh (los 8 primeros
# caracteres del SHA): así /api/version la dice desde el primer día, y el primer
# update.sh compara contra ella en vez de contra «desconocida».
NEW_SHA=""
_api_tmp="$(mktemp)"
_http_sha="$(curl -sS -o "$_api_tmp" -w '%{http_code}' \
  -H "Authorization: Bearer ${FIBRAOS_TOKEN}" \
  -H "Accept: application/vnd.github+json" \
  "https://api.github.com/repos/${REPO}/commits/${REF}" 2>/dev/null)" || true
if [[ "$_http_sha" == "200" ]]; then
  NEW_SHA="$(sed -n 's/^[[:space:]]*"sha"[[:space:]]*:[[:space:]]*"\([a-f0-9]\{7,\}\)".*/\1/p' "$_api_tmp" \
             | sed -n '1p')" || NEW_SHA=""
fi
rm -f "$_api_tmp"
if [[ -n "$NEW_SHA" ]]; then
  VERSION_CORTA="${NEW_SHA:0:8}"
  TARBALL_REF="$NEW_SHA"
  msg_ok "Versión a instalar: ${VERSION_CORTA} (${REPO}@${REF})"
else
  VERSION_CORTA=""
  TARBALL_REF="$REF"
  msg_err "AVISO: no pude saber qué commit es ${REF} (HTTP ${_http_sha:-000}). Sigo con ${REF},"
  msg_err "       pero /api/version dirá «desconocida» hasta la primera actualización."
fi

# ── Datos del ISP ─────────────────────────────────────────────────────────────
# ANTES de crear el contenedor: un dato que no vale para aquí, no a mitad de instalación.
_hay_tty=0; [[ -t 0 ]] && _hay_tty=1
_datos_del_isp "$_hay_tty" || exit 1
msg_ok "ISP: ${ISP_NAME} (${ISP_SLUG})  ·  administrador: ${ADMIN_EMAIL}"

[[ -n "$ADMIN_PASSWORD" ]] || ADMIN_PASSWORD="$(openssl rand -base64 12 | tr -d '/+=' | cut -c1-14)"
[[ -n "$CTID" ]] || CTID="$(pvesh get /cluster/nextid)"

# ── Red del contenedor ────────────────────────────────────────────────────────
if [[ -z "$NET_MODE" ]]; then
  if [[ -t 0 ]]; then
    # Glob en vez de `ls | grep`: `ls` puede partir nombres raros y su salida no es
    # un formato estable. Aquí además evita depender de que `grep` exista en el host
    # Proxmox donde se ejecuta el instalador.
    BRIDGES=""
    for _br in /sys/class/net/vmbr[0-9]*; do
      [[ -e "$_br" ]] || continue
      BRIDGES+="${_br##*/} "
    done
    echo -e " ${BL}Bridges disponibles:${CL} ${BRIDGES:-vmbr0}"
    read -rp " $(echo -e "${YW}▶${CL}") Bridge de red [${BRIDGE}]: " _b; BRIDGE="${_b:-$BRIDGE}"
    echo -e " $(echo -e "${YW}▶${CL}") ¿Cómo asigna IP el contenedor?"
    echo "     1) DHCP (automático — necesita un servidor DHCP en ese bridge)"
    echo "     2) IP estática (tú das IP y gateway)"
    read -rp " $(echo -e "${YW}▶${CL}") Opción [1/2] (def 1): " _n
    if [[ "$_n" == "2" ]]; then NET_MODE="static"; else NET_MODE="dhcp"; fi
  else
    NET_MODE="dhcp"
  fi
fi

if [[ "$NET_MODE" == "static" ]]; then
  if [[ -z "$IP_CIDR" && -t 0 ]]; then
    read -rp " $(echo -e "${YW}▶${CL}") IP con máscara (ej 192.0.2.50/24): " IP_CIDR
  fi
  if [[ -z "$GATEWAY" && -t 0 ]]; then
    read -rp " $(echo -e "${YW}▶${CL}") Gateway (ej 192.0.2.1): " GATEWAY
  fi
  [[ "$IP_CIDR" == */* ]] || { msg_err "IP estática inválida: usa formato IP/máscara, ej 192.0.2.50/24"; exit 1; }
  [[ -n "$GATEWAY" ]]     || { msg_err "Falta el gateway para la IP estática."; exit 1; }
  NET0="name=eth0,bridge=${BRIDGE},ip=${IP_CIDR},gw=${GATEWAY}"
else
  NET0="name=eth0,bridge=${BRIDGE},ip=dhcp"
fi

# ── Plantilla LXC ────────────────────────────────────────────────────────────
msg_info "Buscando plantilla ${TEMPLATE_SEARCH}…"
TEMPLATE="$(pveam available --section system 2>/dev/null | awk -v s="$TEMPLATE_SEARCH" '$0~s{print $2}' | sort -V | tail -1)"

if [[ -z "$TEMPLATE" && -n "$TEMPLATE_FALLBACK" ]]; then
  msg_info "${TEMPLATE_SEARCH} no disponible, usando ${TEMPLATE_FALLBACK}…"
  TEMPLATE="$(pveam available --section system 2>/dev/null | awk -v s="$TEMPLATE_FALLBACK" '$0~s{print $2}' | sort -V | tail -1)"
fi

[[ -n "$TEMPLATE" ]] || { msg_err "No encontré plantilla Debian en 'pveam available'."; exit 1; }

if ! pveam list "$TEMPLATE_STORAGE" 2>/dev/null | grep -q "$TEMPLATE"; then
  msg_info "Descargando $TEMPLATE a $TEMPLATE_STORAGE…"
  pveam download "$TEMPLATE_STORAGE" "$TEMPLATE" >/dev/null
fi
msg_ok "Plantilla lista: $TEMPLATE"

# ── Crear el LXC ─────────────────────────────────────────────────────────────
msg_info "Creando LXC $CTID ($HOSTNAME_CT) — ${CORES} vCPU / ${RAM_MB} MB / ${DISK_GB} GB…"
pct create "$CTID" "${TEMPLATE_STORAGE}:vztmpl/${TEMPLATE}" \
  --hostname "$HOSTNAME_CT" \
  --cores "$CORES" --memory "$RAM_MB" --swap "$RAM_MB" \
  --rootfs "${STORAGE}:${DISK_GB}" \
  --net0 "$NET0" \
  --features "nesting=1,keyctl=1" \
  --unprivileged 1 --onboot 1 >/dev/null
CREATED_CTID="$CTID"

# ── Config extra para Docker en LXC (según versión PVE) ──────────────────────
msg_info "Aplicando config LXC para Docker (PVE ${PVE_MAJOR})…"
printf '%s\n' "$LXC_EXTRA_CONF" >> "/etc/pve/lxc/${CTID}.conf"
msg_ok "Config LXC aplicada."

pct start "$CTID" >/dev/null
msg_ok "Contenedor $CTID creado y arrancado (red: ${NET_MODE})."

# ── Resolver IP ──────────────────────────────────────────────────────────────
if [[ "$NET_MODE" == "static" ]]; then
  IP="${IP_CIDR%/*}"
  msg_ok "IP del contenedor (estática): $IP"
else
  msg_info "Esperando IP por DHCP…"
  IP=""
  for _ in $(seq 1 30); do
    IP="$(pct exec "$CTID" -- bash -c "hostname -I 2>/dev/null | awk '{print \$1}'" 2>/dev/null || true)"
    [[ -n "$IP" ]] && break
    sleep 2
  done
  if [[ -z "$IP" ]]; then
    msg_err "El contenedor no obtuvo IP por DHCP en el bridge ${BRIDGE}."
    msg_err "Reintenta con: NET_MODE=static IP_CIDR=<IP>/24 GATEWAY=<gateway>  (ej 192.0.2.50/24 y 192.0.2.1)"
    exit 1
  fi
  msg_ok "IP del contenedor: $IP"
fi

# ── Script de aprovisionamiento dentro del contenedor ────────────────────────
# 🔴 El script NO lleva ningún dato dentro: es texto fijo. Antes se le pegaban el nombre
# del ISP, el email y la contraseña sustituyendo marcas en el texto, y una contraseña con
# `"`, `$`, `` ` `` o `\` rompía las comillas del script generado (y en bash 5.2, un `&`
# en el valor se convertía en la marca sustituida). Además la contraseña quedaba escrita
# en /root/fibraos-provision.sh y pasaba como argumento a `docker compose exec` (visible
# en `ps`).
# Ahora TODOS los datos llegan por la entrada estándar, uno por línea y en base64 (orden
# fijo, ver `_linea_b64` más abajo), y la contraseña llega a bootstrap_isp.py también por
# su entrada estándar. Nada sensible toca el disco ni el argv.
read -r -d '' PROVISION <<'PROVISION_EOF' || true
set -Eeuo pipefail
_campo() { local l=""; IFS= read -r l || true; printf '%s' "$l" | base64 -d; }
FIBRAOS_TOKEN="$(_campo)"; REPO="$(_campo)"; TARBALL_REF="$(_campo)"; VERSION_CORTA="$(_campo)"
USE_FUSE_OVERLAYFS="$(_campo)"
ISP_NAME="$(_campo)"; ISP_SLUG="$(_campo)"; ADMIN_EMAIL="$(_campo)"; ADMIN_PASSWORD="$(_campo)"
ADMIN_NAME="$(_campo)"
[[ -n "$FIBRAOS_TOKEN" && -n "$REPO" && -n "$TARBALL_REF" && -n "$ADMIN_PASSWORD" ]] || {
  echo "[CT] No llegaron los datos de la instalación por la entrada estándar."; exit 1; }
export DEBIAN_FRONTEND=noninteractive

echo "[CT] Instalando dependencias base…"
apt-get update -qq
# Generar locales para evitar warnings de perl/apt
apt-get install -y -qq locales ca-certificates curl gnupg openssl tar >/dev/null
echo "en_US.UTF-8 UTF-8" > /etc/locale.gen
locale-gen >/dev/null 2>&1 || true
export LANG=en_US.UTF-8

if [[ "$USE_FUSE_OVERLAYFS" == "yes" ]]; then
  echo "[CT] Instalando fuse-overlayfs (PVE 8)…"
  apt-get install -y -qq fuse-overlayfs >/dev/null
fi

echo "[CT] Instalando Docker…"
if ! command -v docker >/dev/null; then
  curl -fsSL https://get.docker.com | sh >/dev/null
fi

if [[ "$USE_FUSE_OVERLAYFS" == "yes" ]]; then
  echo "[CT] Configurando Docker storage driver: fuse-overlayfs (PVE 8)…"
  mkdir -p /etc/docker
  cat > /etc/docker/daemon.json <<'DOCKEREOF'
{
  "storage-driver": "fuse-overlayfs"
}
DOCKEREOF
fi

systemctl enable --now docker >/dev/null 2>&1 || true

echo "[CT] Descargando FibraOS…"
mkdir -p /opt/fibraos
curl -fsSL -H "Authorization: Bearer ${FIBRAOS_TOKEN}" \
     -H "Accept: application/vnd.github+json" \
     "https://api.github.com/repos/${REPO}/tarball/${TARBALL_REF}" -o /tmp/fibraos.tgz
tar xzf /tmp/fibraos.tgz -C /opt/fibraos --strip-components=1
rm -f /tmp/fibraos.tgz
unset FIBRAOS_TOKEN
cd /opt/fibraos
# Misma forma que la escribe update.sh (8 caracteres del SHA y salto de línea), y ANTES del
# build: el `COPY . .` del Dockerfile la mete en la imagen y api/version.py la lee de ahí.
if [[ -n "$VERSION_CORTA" ]]; then
  printf '%s\n' "$VERSION_CORTA" > .fibraos-version
fi

echo "[CT] Generando .env…"
PGPASS="$(openssl rand -hex 16)"
SECRET="$(openssl rand -hex 32)"
JWT_KEY="$(openssl rand -hex 32)"
# 🔴 El .env lleva SECRET_KEY y la contraseña de la base: solo lo lee root (Compose). Se cierra
# ANTES de escribir nada en él.
: > .env
chmod 600 .env
# Con órdenes internas de bash: un `sed` llevaría las claves en sus argumentos, a la vista en `ps`.
# Las claves, solo en su línea: un reemplazo suelto las dejaba también en `# STRIPE_SECRET_KEY=…`.
# Con REF=<versión vieja> el ejemplo no trae JWT_KEY y no pasa nada: firma SECRET_KEY.
while IFS= read -r _linea || [[ -n "$_linea" ]]; do
  case "$_linea" in
    SECRET_KEY=*) _linea="SECRET_KEY=$SECRET" ;;
    JWT_KEY=*)    _linea="JWT_KEY=$JWT_KEY" ;;
    *)            _linea="${_linea//CAMBIA_ESTA_PASSWORD/$PGPASS}" ;;
  esac
  printf '%s\n' "$_linea"
done < .env.prod.example > .env
unset PGPASS SECRET JWT_KEY _linea
# Secretos de los avisos (traps), aparte del .env: el receptor solo lee este fichero.
# 🔴 Tiene que existir ANTES del `up`: docker-compose.prod.yml lo declara en forma corta
# (la que entiende cualquier Compose v2) y sin él el arranque falla. Aunque el perfil
# «avisos» no se use, la API lo lee.
( umask 077
  printf 'TRAPS_KEY=%s\nTRAPS_DB_PASSWORD=%s\n' "$(openssl rand -hex 32)" \
    "$(openssl rand -hex 24)" > .env.traps )
[[ -s .env.traps ]] || { echo "[CT] No se pudo crear .env.traps"; exit 1; }

echo "[CT] Levantando el stack (docker compose build)…"
docker compose -f docker-compose.prod.yml up -d --build

echo "[CT] Esperando a que la API responda…"
for _ in $(seq 1 60); do
  curl -sf http://localhost/api/health >/dev/null 2>&1 && break
  sleep 3
done
curl -sf http://localhost/api/health >/dev/null 2>&1 || {
  echo "[CT] La API no respondió a tiempo"
  docker compose -f docker-compose.prod.yml ps
  exit 1
}

echo "[CT] Creando el ISP y su usuario administrador…"
# La contraseña entra por la entrada estándar de bootstrap_isp.py (`printf` es interno de
# bash: no crea proceso, no sale en `ps`). --falla-si-existe: si ese email ya tuviera
# usuario, su contraseña NO sería la que se va a enseñar al final.
# 🔴 Un fallo aquí NO se traga: sale con 42 y el instalador lo dice sin enseñar credenciales.
_rc=0
if grep -q -- '--admin-password-stdin' scripts/bootstrap_isp.py 2>/dev/null; then
  printf '%s\n' "$ADMIN_PASSWORD" | docker compose -f docker-compose.prod.yml exec -T api \
    python scripts/bootstrap_isp.py \
      --isp-name "$ISP_NAME" --slug "$ISP_SLUG" \
      --admin-email "$ADMIN_EMAIL" --admin-name "$ADMIN_NAME" \
      --admin-password-stdin --falla-si-existe || _rc=$?
else
  # Una versión de FibraOS anterior (REF=…) trae un bootstrap_isp.py sin entrada estándar:
  # la contraseña va como argumento (bien entrecomillada, pero visible en `ps` mientras
  # dura). En un contenedor recién creado ese email no puede existir todavía.
  echo "[CT] Esta versión de FibraOS no acepta la contraseña por la entrada estándar: va como argumento."
  docker compose -f docker-compose.prod.yml exec -T api \
    python scripts/bootstrap_isp.py \
      --isp-name "$ISP_NAME" --slug "$ISP_SLUG" \
      --admin-email "$ADMIN_EMAIL" --admin-name "$ADMIN_NAME" \
      --admin-password "$ADMIN_PASSWORD" </dev/null || _rc=$?
fi
unset ADMIN_PASSWORD
if [[ "$_rc" -ne 0 ]]; then
  echo "[CT] bootstrap_isp.py falló (código ${_rc}): no se creó el administrador."
  exit 42
fi

# Copia diaria de la base: se programa ya, ENCENDIDA y sin destino (el destino lo elige el
# ISP: su NAS o su disco). Cada noche sin destino queda registrado que no hubo copia, en
# vez de no decir nada. Un fallo aquí no tumba la instalación: se avisa.
echo "[CT] Programando la copia diaria de la base (falta elegir el destino)…"
if [[ -f deploy/copias.sh ]]; then
  APP_DIR=/opt/fibraos bash deploy/copias.sh --instalar \
    || echo "[CT] AVISO: no pude programar la copia diaria; luego: bash /opt/fibraos/deploy/copias.sh --instalar"
fi

echo "[CT] OK"
PROVISION_EOF

msg_info "Aprovisionando FibraOS dentro del contenedor (PVE ${PVE_MAJOR})…"
printf '%s' "$PROVISION" | pct exec "$CTID" -- bash -c 'cat > /root/fibraos-provision.sh'
PROV_RC=0
{ _linea_b64 "$FIBRAOS_TOKEN"; _linea_b64 "$REPO"; _linea_b64 "$TARBALL_REF"
  _linea_b64 "$VERSION_CORTA"; _linea_b64 "$USE_FUSE_OVERLAYFS"
  _linea_b64 "$ISP_NAME"; _linea_b64 "$ISP_SLUG"; _linea_b64 "$ADMIN_EMAIL"
  _linea_b64 "$ADMIN_PASSWORD"; _linea_b64 "$ADMIN_NAME"
} | pct exec "$CTID" -- bash /root/fibraos-provision.sh || PROV_RC=$?
pct exec "$CTID" -- rm -f /root/fibraos-provision.sh 2>/dev/null || true

if [[ "$PROV_RC" -eq 42 ]]; then
  # El stack está arriba y sano; lo que falta es el administrador. Se CONSERVA el
  # contenedor (destruirlo se llevaría el diagnóstico) y no se enseña ninguna credencial:
  # no hay ninguna que sirva.
  CREATED_CTID=""
  line
  msg_err "FibraOS se instaló y arranca en el contenedor ${CTID}, pero NO se pudo crear el"
  msg_err "usuario administrador: ahora mismo NO hay ningún usuario con el que entrar."
  msg_err "El motivo está justo encima («bootstrap_isp.py falló…» y la línea ERROR anterior)."
  echo
  printf '%s\n' \
    "  Para crearlo a mano (la contraseña se teclea sin verse y no queda en el historial):" \
    "    pct enter ${CTID}" \
    "    cd /opt/fibraos && read -rsp 'Contraseña (8+): ' C && echo && \\" \
    "      printf '%s\\n' \"\$C\" | docker compose -f docker-compose.prod.yml exec -T api \\" \
    "      python scripts/bootstrap_isp.py --isp-name $(printf '%q' "$ISP_NAME") --slug ${ISP_SLUG} \\" \
    "        --admin-email admin@tu-isp.example --admin-password-stdin; unset C" \
    "" \
    "  O descarta este contenedor y vuelve a lanzar el instalador:" \
    "    pct stop ${CTID} && pct destroy ${CTID}"
  line
  exit 1
elif [[ "$PROV_RC" -ne 0 ]]; then
  msg_err "El aprovisionamiento dentro del contenedor falló (código ${PROV_RC})."
  exit "$PROV_RC"
fi
msg_ok "FibraOS aprovisionado."

# ── Resumen ───────────────────────────────────────────────────────────────────
SUCCESS=1
line
msg_ok "FibraOS instalado en el contenedor ${CTID} (Proxmox VE ${PVE_MAJOR})."
line
echo -e "  ${BL}URL:${CL}          http://${IP}/"
echo -e "  ${BL}Admin:${CL}        ${ADMIN_EMAIL}"
echo -e "  ${BL}Password:${CL}     ${ADMIN_PASSWORD}"
echo -e "  ${BL}ISP:${CL}          ${ISP_NAME} (${ISP_SLUG})"
echo -e "  ${BL}Versión:${CL}      ${VERSION_CORTA:-desconocida}"
echo
echo -e "  ${BL}.env:${CL}         /opt/fibraos/.env  (dentro del CT)"
echo -e "  ${BL}Logs:${CL}         pct exec ${CTID} -- docker compose -f /opt/fibraos/docker-compose.prod.yml logs -f api"
echo -e "  ${BL}LXC config:${CL}   /etc/pve/lxc/${CTID}.conf"
echo
echo -e "  ${YW}Nota:${CL} para datos reales el contenedor debe alcanzar las OLTs/MikroTik"
echo -e "        del ISP (LAN directa o WireGuard). Para probar la UI no hace falta."
echo -e "  ${YW}HTTPS:${CL} opcional. Si entras desde fuera de tu red: INSTALL.md, sección 6."
echo
echo -e "  ${YW}Primer acceso:${CL} los administradores deben usar segundo factor. Al entrar"
echo -e "        por primera vez, FibraOS pedirá configurar una app de autenticación"
echo -e "        (Google Authenticator, Aegis…) y dará 10 códigos de respaldo: guárdalos."
echo -e "  ${YW}Reloj:${CL} los códigos dependen de la hora. En un LXC la pone este host:"
echo -e "        sincronízalo por NTP (${BL}timedatectl${CL} → «System clock synchronized: yes»)."
echo
echo -e "  ${RD}Copias:${CL} la copia diaria de la base está programada, pero SIN DESTINO: hasta"
echo -e "        que elijas dónde van (un NAS o un disco, fuera de este servidor) NO se hace"
echo -e "        ninguna. Y guarda aparte el .env y el .env.traps: sin ellos una copia no"
echo -e "        devuelve las contraseñas de tus equipos. Cómo: INSTALL.md, «Copias de"
echo -e "        seguridad fuera de la máquina»."
line
