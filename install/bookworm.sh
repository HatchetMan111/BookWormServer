#!/usr/bin/env bash
# =============================================================================
#  📚 BookWormServer – One-Click-Installer (Proxmox VE)
#  https://github.com/HatchetMan111/BookWormServer
#
#  Erstellt einen unprivilegierten Debian-LXC und installiert darin:
#    • bookworm-arr (https://github.com/mottipython/bookworm-arr, AGPL-3.0)
#      Audible-Bibliothek mit dem eigenen Konto anmelden, alle gekauften
#      Hörbücher als .aax/.aaxc holen und nach M4B/MP3 befreien. Web-UI :8484.
#    • dufs (https://github.com/sigoden/dufs, MIT)
#      Dateibrowser auf denselben Hörbuch-Ordner: ansehen, Ordner als ZIP
#      herunterladen, optional per WebDAV einbinden. Port :8081.
#
#  Bewusst Docker im LXC (nesting=1,keyctl=1) – dieselben Images wie upstream,
#  kein Build im Container. Die Hörbücher können per --media-path auf einen
#  großen Host-Datenträger gelegt werden (empfohlen: der LXC-Rootfs ist klein).
#
#  Installation (auf dem Proxmox-Host als root):
#    bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/BookWormServer/main/install/bookworm.sh)"
#
#  Optionen direkt hinter dem schließenden Anführungszeichen:
#    ... " --id 140 --memory 2048 --disk 12 --media-path /mnt/hoerbuecher
#
#  Update / Status / Deinstall / Debug:
#    ... " --update  |  ... " --status  |  ... " --uninstall  |  ... " --debug
# =============================================================================

set -Eeuo pipefail

# Optionen hinter dem One-Liner landen bei `bash -c "$(wget ...)" --media-path /x`
# nicht in $@, sondern in $0 (erster Token) + $@ (Rest). Wieder zusammensetzen.
if [[ "${0:-}" == -* ]]; then
  set -- "$0" "$@"
fi

# ── Defaults ────────────────────────────────────────────────────────────────
INSTALLER_VERSION="1.0.0"
APP_NAME="Bookworm"
APP_SLUG="bookworm"
APP_DIR="/opt/bookworm"
COMPOSE_FILE="${APP_DIR}/docker-compose.yml"
REPO_OWNER="HatchetMan111"
REPO_NAME="BookWormServer"
REPO_REF="main"
BOOKWORM_IMAGE="ghcr.io/mottipython/bookworm-arr"
DUFS_IMAGE="sigoden/dufs"
BOOKWORM_TAG="latest"
DUFS_TAG="latest"

CT_ID="${CTID:-}"
LXC_DIR="${LXC_DIR:-/var/lib/lxc}"   # nur für den Mock-Harness überschrieben
CT_HOSTNAME="${APP_SLUG}"
CT_CORES="${CPU:-2}"
CT_MEMORY="${RAM:-2048}"          # MB – Rust-Server + ffmpeg-Remux
CT_SWAP="${SWAP:-1024}"           # MB Puffer für Pull-/Entpack-Spitzen
CT_DISK="${DISK:-8}"              # GB – Images + .aax-Zwischendownloads
CT_STORAGE="${STORAGE:-}"
CT_BRIDGE="${BRIDGE:-vmbr0}"
CT_IP_MODE="${STATIC_IP:-dhcp}"   # dhcp oder CIDR (192.168.1.50/24)
CT_GATEWAY="${GATEWAY:-}"
CT_PASSWORD="${CT_PASSWORD:-}"
CT_UNPRIV=1
TEMPLATE_VOLID=""
CT_IP=""

BOOKWORM_PORT="${BOOKWORM_PORT:-8484}"
FILES_PORT="${FILES_PORT:-8081}"
FILES_USER="${FILES_USER:-admin}"
FILES_PASS="${FILES_PASSWORD:-}"
TZ_VALUE="${TZ:-Europe/Berlin}"
MEDIA_PATH="${MEDIA_PATH:-}"      # Host-Pfad, leer = im Container
MEDIA_DIR=""                      # Pfad im Container (nach Entscheidung)
DOWNLOAD_DIR=""
MEDIA_MOUNTED=0
PUID_OVERRIDE="${PUID:-}"
PGID_OVERRIDE="${PGID:-}"
PUID=1000
PGID=1000

ACTION="install"
ASSUME_YES=0
FORCE_RECREATE=0
NON_INTERACTIVE=0
PRINT_INNER=0
TMP_DIR=""
LOG_FILE="/tmp/${APP_SLUG}-installer-$(date +%Y%m%d-%H%M%S).log"
CURRENT_STAGE="Initialisierung"

# shellcheck disable=SC2016  # $(...) soll literal ausgegeben werden
ONE_LINER="bash -c \"\$(wget -qLO - https://raw.githubusercontent.com/${REPO_OWNER}/${REPO_NAME}/${REPO_REF}/install/bookworm.sh)\""

# ── Farben & Logging ───────────────────────────────────────────────────────
if [[ -t 1 ]]; then
  RED=$'\033[0;31m'; GREEN=$'\033[0;32m'; YELLOW=$'\033[1;33m'
  BLUE=$'\033[0;34m'; CYAN=$'\033[0;36m'; BOLD=$'\033[1m'; NC=$'\033[0m'
else
  RED=""; GREEN=""; YELLOW=""; BLUE=""; CYAN=""; BOLD=""; NC=""
fi

info()  { printf '%sℹ%s  %s\n' "$BLUE" "$NC" "$*"; }
ok()    { printf '%s✔%s  %s\n' "$GREEN" "$NC" "$*"; }
warn()  { printf '%s⚠%s  %s\n' "$YELLOW" "$NC" "$*"; }
err()   { printf '%s✘%s  %s\n' "$RED" "$NC" "$*" >&2; }
die()   { err "$*"; exit 1; }
header(){ printf '\n%s%s━━━ %s ━━━%s\n' "$CYAN" "$BOLD" "$*" "$NC"; }

# Kein globales restriktives umask: pct create legt /var/lib/lxc/<id> an; ein solches
# umask macht den rootfs für die User-Namespace-UID (100000) unzugänglich.
mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true
: > "$LOG_FILE"
chmod 0600 "$LOG_FILE"
exec > >(tee -a "$LOG_FILE") 2>&1

cleanup() {
  if [[ -n "${TMP_DIR:-}" && -d "$TMP_DIR" ]]; then
    rm -rf "$TMP_DIR"
  fi
  sleep 0.2 2>/dev/null || true
}
trap cleanup EXIT

on_error() {
  local exit_code=$1 line=$2 cmd=$3
  {
    printf '\n==================== FEHLER ====================\n'
    printf 'Exit-Code : %s\n' "$exit_code"
    printf 'Zeile     : %s\n' "$line"
    printf 'Befehl    : %s\n' "$cmd"
    printf 'Phase     : %s\n' "$CURRENT_STAGE"
    printf 'CTID      : %s\n' "${CT_ID:-<noch nicht gesetzt>}"
    printf 'Log       : %s\n' "$LOG_FILE"
    printf '================================================\n'
    printf 'Für den vollen Trace: Installer mit --debug erneut starten.\n'
  } >&2
}
trap 'on_error "$?" "$LINENO" "$BASH_COMMAND"' ERR

usage() {
  cat <<EOF
${APP_NAME}-Installer für Proxmox VE

  ${ONE_LINER}

Optionen:
  --id ID             Container-ID (Default: nächste freie)
  --cores N           vCPU-Kerne (Default: ${CT_CORES})
  --memory MB         RAM in MB (Default: ${CT_MEMORY})
  --disk GB           Root-Disk in GB (Default: ${CT_DISK}; Hörbücher besser per --media-path)
  --storage NAME      Proxmox-Storage für den Rootfs (Default: Thin-Pool automatisch)
  --bridge BR         Netzwerk-Bridge (Default: ${CT_BRIDGE})
  --ip CIDR           Statische IP statt DHCP, z. B. 192.168.1.50/24
  --gateway GW        Gateway für die statische IP
  --password PW       Root-Passwort des Containers (Default: generiert)
  --port PORT         Bookworm-Web-UI (Default: ${BOOKWORM_PORT})
  --files-port PORT   Dateibrowser dufs (Default: ${FILES_PORT})
  --files-user NAME   Login des Dateibrowsers (Default: ${FILES_USER})
  --files-password PW Login-Passwort des Dateibrowsers (Default: generiert)
  --media-path PFAD   Host-Ordner für die Hörbücher, wird nach /mnt/audiobooks
                      gebunden (empfohlen; leer = im Container)
  --tz ZONE           Zeitzone (Default: ${TZ_VALUE})
  --yes / -y          Rückfragen überspringen
  --force             Vorhandenen bookworm-Container ersetzen (Datenverlust im CT!)
  --update            Images aktualisieren, Container neu erstellen (Daten bleiben)
  --status            Status, IP und Container anzeigen
  --uninstall         Container stoppen und löschen (Host-Medienordner bleibt!)
  --non-interactive   Keine Rückfragen; Werte aus Umgebungsvariablen
  --debug             Vollständiges bash -x-Trace
  --print-inner       Nur das In-Container-Skript ausgeben (für Tests)
  -h, --help          Diese Hilfe

Umgebungsvariablen (nicht-interaktiv):
  CTID CPU RAM DISK STORAGE BRIDGE STATIC_IP GATEWAY CT_PASSWORD
  BOOKWORM_PORT FILES_PORT FILES_USER FILES_PASSWORD MEDIA_PATH PUID PGID TZ
EOF
}

# ── Argumente ───────────────────────────────────────────────────────────────
while (($#)); do
  case "$1" in
    --id)              CT_ID="${2:?--id braucht eine Zahl}"; shift 2 ;;
    --cores)           CT_CORES="${2:?--cores braucht eine Zahl}"; shift 2 ;;
    --memory)          CT_MEMORY="${2:?--memory braucht MB}"; shift 2 ;;
    --disk)            CT_DISK="${2:?--disk braucht GB}"; shift 2 ;;
    --storage)         CT_STORAGE="${2:?--storage braucht einen Namen}"; shift 2 ;;
    --bridge)          CT_BRIDGE="${2:?--bridge braucht einen Namen}"; shift 2 ;;
    --ip)              CT_IP_MODE="${2:?--ip braucht CIDR}"; shift 2 ;;
    --gateway)         CT_GATEWAY="${2:?--gateway braucht eine IP}"; shift 2 ;;
    --password)        CT_PASSWORD="${2:?--password braucht einen Wert}"; shift 2 ;;
    --port)            BOOKWORM_PORT="${2:?--port braucht eine Zahl}"; shift 2 ;;
    --files-port)      FILES_PORT="${2:?--files-port braucht eine Zahl}"; shift 2 ;;
    --files-user)      FILES_USER="${2:?--files-user braucht einen Namen}"; shift 2 ;;
    --files-password)  FILES_PASS="${2:?--files-password braucht einen Wert}"; shift 2 ;;
    --media-path)      MEDIA_PATH="${2:?--media-path braucht einen Pfad}"; shift 2 ;;
    --tz)              TZ_VALUE="${2:?--tz braucht eine Zone}"; shift 2 ;;
    --yes|-y)          ASSUME_YES=1; shift ;;
    --force)           FORCE_RECREATE=1; shift ;;
    --update)          ACTION="update"; shift ;;
    --status)          ACTION="status"; shift ;;
    --uninstall)       ACTION="uninstall"; shift ;;
    --non-interactive) NON_INTERACTIVE=1; shift ;;
    --debug|-x)        set -x; shift ;;
    --print-inner)     PRINT_INNER=1; shift ;;
    -h|--help)         usage; exit 0 ;;
    *)                 die "Unbekannte Option: $1 (siehe --help)" ;;
  esac
done

# ── Interaktion ─────────────────────────────────────────────────────────────
ask() { # <prompt> <default> <zielvariable>
  local prompt=$1 default=$2 __var=$3 answer=""
  if ((NON_INTERACTIVE)); then
    printf -v "$__var" '%s' "$default"
    return
  fi
  if [[ -n "$default" ]]; then
    read -erp "${prompt} [${default}]: " answer
  else
    read -erp "${prompt}: " answer
  fi
  printf -v "$__var" '%s' "${answer:-$default}"
}

ask_yes_no() { # <prompt> <default: y|n>
  local prompt=$1 default=${2:-n} answer=""
  if ((ASSUME_YES)); then
    return 0
  fi
  if ((NON_INTERACTIVE)); then
    [[ "$default" == "y" ]]
    return
  fi
  read -r -p "${prompt} [j/N]: " answer
  answer=${answer:-$default}
  [[ "$answer" =~ ^[jJyY]$ ]]
}

gen_password() {
  openssl rand -base64 32 | tr -dc 'A-Za-z0-9' | cut -c1-20
}

require_root() {
  # BOOKWORM_TEST=1 nur für den Mock-Harness (pct wird ohnehin gemockt).
  if [[ "${BOOKWORM_TEST:-0}" == "1" ]]; then
    command -v pct >/dev/null || die "pct nicht gefunden (Mock-Harness)."
    return 0
  fi
  [[ ${EUID:-$(id -u)} -eq 0 ]] || die "Bitte als root ausführen (Proxmox-Shell oder sudo -i)."
  command -v pct >/dev/null || die "pct nicht gefunden – läuft das auf einem Proxmox-VE-Host?"
}

# ── Container-Helfer ────────────────────────────────────────────────────────
next_free_id() {
  local id
  id=$(pvesh get /cluster/nextid --output-format json 2>/dev/null | tr -d '"' || true)
  [[ "$id" =~ ^[0-9]+$ ]] || id=100
  while pct status "$id" &>/dev/null || qm status "$id" &>/dev/null; do
    ((id++))
  done
  printf '%s\n' "$id"
}

find_ct_by_hostname() {
  pct list 2>/dev/null | awk -v n="$CT_HOSTNAME" 'NR>1 && $NF==n {print $1; exit}'
}

validate_ctid() {
  local id=$1
  [[ "$id" =~ ^[0-9]+$ ]] || { err "CTID muss numerisch sein."; return 1; }
  ((id >= 100 && id <= 999999999)) || { err "CTID muss zwischen 100 und 999999999 liegen."; return 1; }
  return 0
}

ct_is_occupied() {
  local id=$1
  pct status "$id" &>/dev/null || qm status "$id" &>/dev/null
}

ct_hostname() {
  pct config "$1" 2>/dev/null | awk -F': ' '/^hostname/{print $2; exit}'
}

# Wert aus /opt/bookworm/.env im Container lesen (nur vorhandene Installation).
env_value() {
  pct exec "$CT_ID" -- sed -n "s/^$1=//p" "${APP_DIR}/.env" 2>/dev/null | head -n1 || true
}

# Ports/Ordner aus einer bestehenden Installation übernehmen (Update/Status).
hydrate_from_ct() {
  local v mp cfg rootfs
  v=$(env_value BOOKWORM_PORT); [[ -n "$v" ]] && BOOKWORM_PORT="$v"
  v=$(env_value FILES_PORT);    [[ -n "$v" ]] && FILES_PORT="$v"
  v=$(env_value FILES_USER);    [[ -n "$v" ]] && FILES_USER="$v"
  v=$(env_value MEDIA_DIR);     [[ -n "$v" ]] && MEDIA_DIR="$v"
  v=$(env_value DOWNLOAD_DIR);  [[ -n "$v" ]] && DOWNLOAD_DIR="$v"

  cfg=$(pct config "$CT_ID" 2>/dev/null || true)
  v=$(awk -F': ' '/^cores:/{print $2; exit}' <<< "$cfg")
  [[ "$v" =~ ^[0-9]+$ ]] && CT_CORES="$v"
  v=$(awk -F': ' '/^memory:/{print $2; exit}' <<< "$cfg")
  [[ "$v" =~ ^[0-9]+$ ]] && CT_MEMORY="$v"
  rootfs=$(awk -F': ' '/^rootfs:/{print $2; exit}' <<< "$cfg")
  if [[ -n "$rootfs" ]]; then
    CT_STORAGE="${rootfs%%:*}"
    [[ "$rootfs" =~ size=([0-9]+)G ]] && CT_DISK="${BASH_REMATCH[1]}"
  fi

  mp=$(awk -F': ' '/^mp0:/{print $2; exit}' <<< "$cfg" | cut -d, -f1)
  if [[ -n "$mp" ]]; then
    MEDIA_PATH="$mp"
    MEDIA_MOUNTED=1
  fi
}

select_storage() {
  if [[ -n "$CT_STORAGE" ]]; then
    pvesm status --content rootdir 2>/dev/null | awk 'NR>1 {print $1}' \
      | grep -qx "$CT_STORAGE" \
      || die "Storage '${CT_STORAGE}' existiert nicht oder unterstützt kein rootdir."
    return
  fi

  local -a thin=() other=()
  local name type
  while read -r name type; do
    case "$type" in
      lvmthin|zfspool|btrfs) thin+=("$name") ;;
      dir|lvm)               other+=("$name") ;;
    esac
  done < <(pvesm status --content rootdir 2>/dev/null | awk 'NR>1 {print $1, $2}')

  if ((${#thin[@]})); then
    CT_STORAGE="${thin[0]}"
    info "Storage automatisch gewählt: ${CT_STORAGE} (Thin-Pool)"
  elif ((${#other[@]})); then
    CT_STORAGE="${other[0]}"
    warn "Kein Thin-Pool verfügbar – nutze '${CT_STORAGE}'. Freien Platz prüfen!"
  else
    die "Kein Storage mit rootdir-Unterstützung gefunden."
  fi
}

check_storage_space() {
  local avail_kb need_kb
  avail_kb=$(pvesm status 2>/dev/null | awk -v s="$CT_STORAGE" 'NR>1 && $1==s {print $6; exit}')
  [[ "$avail_kb" =~ ^[0-9]+$ ]] || return 0
  need_kb=$(( (CT_DISK + 4) * 1024 * 1024 ))
  if ((avail_kb < need_kb)); then
    warn "Storage '${CT_STORAGE}' hat nur $((avail_kb / 1024 / 1024)) GB frei; ${CT_DISK} GB + Puffer sind knapp."
  fi
}

select_template() {
  CURRENT_STAGE="Template"
  info "Aktualisiere Template-Liste (pveam update)"
  pveam update >/dev/null 2>&1 || warn "pveam update fehlgeschlagen – nutze vorhandene Liste."

  local ver tpl=""
  for ver in 12 13; do
    tpl=$(pveam available --section system 2>/dev/null \
      | awk -v p="^debian-${ver}-standard_" '$2 ~ p {print $2}' | sort -V | tail -n1)
    [[ -n "$tpl" ]] && break
  done
  [[ -n "$tpl" ]] || die "Kein Debian-12/13-Standard-Template verfügbar."

  info "Lade Template ${tpl}"
  pveam download local "$tpl" >/dev/null 2>&1 || true
  TEMPLATE_VOLID=$(pveam list local 2>/dev/null | awk '{print $1}' | grep -F "$tpl" | head -n1 || true)
  [[ -n "$TEMPLATE_VOLID" ]] || die "Template ${tpl} wurde nicht in 'local' gefunden."
  ok "Template: ${TEMPLATE_VOLID}"
}

# ── Medienordner auf dem Host ───────────────────────────────────────────────
prepare_media_path() {
  [[ -n "$MEDIA_PATH" ]] || return 0

  [[ "$MEDIA_PATH" == /* ]] || die "--media-path muss absolut sein (z. B. /mnt/hoerbuecher)."
  [[ "$MEDIA_PATH" != *","* ]] || die "--media-path darf kein Komma enthalten (Proxmox-Mount-Syntax)."
  [[ "$MEDIA_PATH" != *[[:space:]]* ]] || die "--media-path darf keine Leerzeichen enthalten."
  case "$MEDIA_PATH" in
    /|/var/lib/vz|/var/lib/vz/*|/etc|/etc/*|/proc|/proc/*|/sys|/sys/*|/dev|/dev/*|/root|/root/*)
      die "--media-path '${MEDIA_PATH}' ist kein sinnvoller Datenordner." ;;
  esac
  [[ -e "$MEDIA_PATH" && ! -d "$MEDIA_PATH" ]] && die "--media-path '${MEDIA_PATH}' ist eine Datei, kein Ordner."

  if [[ ! -d "$MEDIA_PATH" ]]; then
    info "Lege Host-Ordner ${MEDIA_PATH} an"
    mkdir -p "$MEDIA_PATH"
    chown "${PUID}:${PGID}" "$MEDIA_PATH"
  else
    [[ -z "$PUID_OVERRIDE" ]] && PUID=$(stat -c '%u' "$MEDIA_PATH")
    [[ -z "$PGID_OVERRIDE" ]] && PGID=$(stat -c '%g' "$MEDIA_PATH")
  fi

  ((PUID != 0)) || die "${MEDIA_PATH} gehört root – bitte einem normalen Benutzer geben (chown 1000:1000 ...)."

  if [[ "${BOOKWORM_TEST:-0}" == "1" ]]; then
    test -w "$MEDIA_PATH" || die "${MEDIA_PATH} ist nicht beschreibbar."
  elif command -v setpriv >/dev/null 2>&1; then
    setpriv --reuid "$PUID" --regid "$PGID" --clear-groups test -w "$MEDIA_PATH" \
      || die "${MEDIA_PATH} ist für UID ${PUID} nicht beschreibbar. Bitte: chown -R ${PUID}:${PGID} ${MEDIA_PATH}"
  else
    warn "setpriv fehlt – Schreibrechte auf ${MEDIA_PATH} werden nicht vorab geprüft."
  fi

  MEDIA_DIR="/mnt/audiobooks"
  DOWNLOAD_DIR="${MEDIA_DIR}/.bookworm-downloads"
  MEDIA_MOUNTED=1
  ok "Hörbücher: ${MEDIA_PATH} → ${MEDIA_DIR} (UID ${PUID}, GID ${PGID})"
}

prepare_local_media() {
  [[ -z "$MEDIA_PATH" ]] || return 0
  PUID="${PUID_OVERRIDE:-1000}"
  PGID="${PGID_OVERRIDE:-1000}"
  MEDIA_DIR="${APP_DIR}/bookworm/audiobooks"
  DOWNLOAD_DIR="${MEDIA_DIR}/.bookworm-downloads"
  MEDIA_MOUNTED=0
  warn "Kein --media-path: Hörbücher liegen im Container (${CT_DISK} GB)."
  warn "Für eine große Bibliothek einen Host-Ordner binden, z. B. --media-path /mnt/hoerbuecher"
}

# ── Container anlegen ───────────────────────────────────────────────────────
cleanup_orphan_ct_dir() {
  local dir="${LXC_DIR}/${CT_ID}"
  [[ -d "$dir" ]] || return 0
  [[ -f "/etc/pve/lxc/${CT_ID}.conf" ]] && return 0
  ct_is_occupied "$CT_ID" && return 0

  # pct destroy lässt manchmal rules.seccomp + leere rootfs/passthrough-Ordner
  # stehen. Nur diese bekannten Reste räumen; alles andere ist Handarbeit.
  local leftover nested
  leftover=$(find "$dir" -mindepth 1 ! -type d ! -name rules.seccomp -print -quit 2>/dev/null || true)
  [[ -z "$leftover" ]] \
    || die "Verwaistes ${dir} mit Dateien gefunden (${leftover}) – bitte manuell prüfen und entfernen."

  leftover=$(find "$dir" -mindepth 1 -type d ! -name rootfs ! -name passthrough -print -quit 2>/dev/null || true)
  [[ -z "$leftover" ]] \
    || die "Verwaistes ${dir} mit unbekanntem Ordner gefunden (${leftover}) – bitte manuell prüfen."

  nested=$(find "$dir/rootfs" "$dir/passthrough" -mindepth 1 -print -quit 2>/dev/null || true)
  [[ -z "$nested" ]] \
    || die "Verwaistes ${dir} enthält noch Daten (${nested}) – bitte manuell prüfen."

  warn "Entferne verwaiste LXC-Reste ${dir} (kein CT konfiguriert)"
  rm -rf "$dir"
}

create_container() {
  CURRENT_STAGE="Container-Erstellung"
  local net="name=eth0,bridge=${CT_BRIDGE}"
  if [[ "$CT_IP_MODE" != "dhcp" ]]; then
    net+=",ip=${CT_IP_MODE}"
    [[ -n "$CT_GATEWAY" ]] && net+=",gw=${CT_GATEWAY}"
  else
    net+=",ip=dhcp"
  fi

  local -a args=(
    "$CT_ID" "$TEMPLATE_VOLID"
    --hostname "$CT_HOSTNAME"
    --cores "$CT_CORES"
    --memory "$CT_MEMORY"
    --swap "$CT_SWAP"
    --rootfs "${CT_STORAGE}:${CT_DISK}"
    --net0 "$net"
    --unprivileged "$CT_UNPRIV"
    --features "nesting=1,keyctl=1"
    --onboot 1
    --start 1
    --password "$CT_PASSWORD"
    --description "${APP_NAME}: bookworm-arr + dufs (${REPO_OWNER}/${REPO_NAME})"
  )

  info "Erstelle Container ${CT_ID}: ${CT_CORES} vCPU, ${CT_MEMORY} MB RAM, ${CT_DISK} GB, ${CT_STORAGE}"
  pct create "${args[@]}"
  ok "Container ${CT_ID} erstellt und gestartet"
}

wait_for_container() {
  CURRENT_STAGE="Container-Start"
  local i
  for ((i = 1; i <= 60; i++)); do
    pct status "$CT_ID" 2>/dev/null | grep -q running && break
    sleep 1
  done
  pct status "$CT_ID" 2>/dev/null | grep -q running || die "Container ${CT_ID} läuft nach 60 s nicht."

  for ((i = 1; i <= 120; i++)); do
    CT_IP=$(pct exec "$CT_ID" -- ip -4 -o addr show dev eth0 2>/dev/null \
      | awk '{print $4}' | cut -d/ -f1 | head -n1 || true)
    [[ -n "$CT_IP" ]] && break
    sleep 1
  done
  [[ -n "$CT_IP" ]] || {
    pct exec "$CT_ID" -- ip addr || true
    die "Container ${CT_ID} hat keine IPv4-Adresse erhalten."
  }
  ok "Container-IP: ${CT_IP}"
}

mount_media_into_ct() {
  ((MEDIA_MOUNTED)) || return 0
  CURRENT_STAGE="Bind-Mount"
  if pct config "$CT_ID" 2>/dev/null | grep -q '^mp0:'; then
    info "Bind-Mount mp0 existiert bereits – lasse ihn unverändert."
    return 0
  fi
  info "Binde ${MEDIA_PATH} nach ${MEDIA_DIR}"
  pct set "$CT_ID" -mp0 "${MEDIA_PATH},mp=${MEDIA_DIR},backup=0" \
    || die "Bind-Mount fehlgeschlagen. Debug: pct set ${CT_ID} -mp0 ${MEDIA_PATH},mp=${MEDIA_DIR},backup=0"
  pct exec "$CT_ID" -- test -d "$MEDIA_DIR" \
    || die "Bind-Mount ${MEDIA_DIR} ist im Container nicht sichtbar."
  ok "Bind-Mount aktiv: ${MEDIA_PATH} → ${MEDIA_DIR} (backup=0)"
}

# ── In-Container-Skript ─────────────────────────────────────────────────────
write_inner_script() {
  local dest=$1
  cat > "$dest" <<'INNEREOF'
#!/usr/bin/env bash
# =============================================================================
#  Bookworm In-Container-Setup (idempotent)
#  Werte kommen als Umgebungsvariablen – dieser Heredoc wird NICHT expandiert.
# =============================================================================
set -Eeuo pipefail
export DEBIAN_FRONTEND=noninteractive
export LC_ALL=C
export PATH="${PATH}:/usr/local/sbin:/usr/local/bin"

err()  { echo "✘ $1" >&2; }
ok()   { echo "✔ $1"; }
warn() { echo "⚠ $1"; }
die()  { err "$1"; exit 1; }

: "${APP_DIR:?APP_DIR fehlt}"
: "${PUID:?PUID fehlt}"
: "${PGID:?PGID fehlt}"
: "${TZ:?TZ fehlt}"
: "${BOOKWORM_PORT:?BOOKWORM_PORT fehlt}"
: "${FILES_PORT:?FILES_PORT fehlt}"
: "${FILES_USER:?FILES_USER fehlt}"
: "${FILES_PASS:?FILES_PASS fehlt}"
: "${MEDIA_DIR:?MEDIA_DIR fehlt}"
: "${DOWNLOAD_DIR:?DOWNLOAD_DIR fehlt}"
MEDIA_MOUNTED="${MEDIA_MOUNTED:-0}"
BOOKWORM_TAG="${BOOKWORM_TAG:-latest}"
DUFS_TAG="${DUFS_TAG:-latest}"
COMPOSE_FILE="${APP_DIR}/docker-compose.yml"
SYSTEMD_DIR="${SYSTEMD_DIR:-/etc/systemd/system}"
# Nur für den Mock-Harness: keine chown/setpriv-Aufrufe als normaler User.
TEST_MODE="${BOOKWORM_TEST:-0}"
OWN=()
((TEST_MODE)) || OWN=(-o "$PUID" -g "$PGID")

echo ">>> Basis-Pakete"
apt_update() {
  if apt-get update -qq; then return 0; fi
  warn "apt-get update fehlgeschlagen – schalte die apt-Sandbox ab"
  mkdir -p /etc/apt/apt.conf.d
  echo 'APT::Sandbox::User "root";' > /etc/apt/apt.conf.d/99bookworm-sandbox
  if apt-get update -qq; then return 0; fi
  warn "apt-get update erneut fehlgeschlagen – setze DNS-Fallback (1.1.1.1)"
  printf 'nameserver 1.1.1.1\nnameserver 9.9.9.9\n' > /etc/resolv.conf
  apt-get update -qq
}
apt_update || die "apt-get update schlägt fehl (DNS/Netz prüfen: cat /etc/resolv.conf)."
apt-get install -y -qq curl ca-certificates openssl tzdata util-linux >/dev/null
ok "curl, ca-certificates, openssl, tzdata vorhanden"

echo ">>> Zeitzone ${TZ}"
timedatectl set-timezone "$TZ" 2>/dev/null \
  || ln -sf "/usr/share/zoneinfo/${TZ}" /etc/localtime
ok "Zeitzone gesetzt"

echo ">>> Benutzer für die Container-Prozesse"
if ! getent group "$PGID" >/dev/null; then
  groupadd -g "$PGID" bookworm
fi
if ! getent passwd "$PUID" >/dev/null; then
  useradd -u "$PUID" -g "$PGID" -M -s /usr/sbin/nologin -c "Bookworm" bookworm
fi
ok "UID ${PUID} / GID ${PGID} vorhanden"

echo ">>> Verzeichnisse"
install -d -m 0750 "${OWN[@]}" "$APP_DIR"
install -d -m 0750 "${OWN[@]}" "${APP_DIR}/bookworm"
install -d -m 0750 "${OWN[@]}" "${APP_DIR}/bookworm/config"
if [[ "$MEDIA_MOUNTED" == "1" ]]; then
  [[ -d "$MEDIA_DIR" ]] || die "Bind-Mount ${MEDIA_DIR} fehlt im Container."
  if ((TEST_MODE)); then
    test -w "$MEDIA_DIR" || die "${MEDIA_DIR} ist nicht beschreibbar."
  else
    command -v setpriv >/dev/null 2>&1 || die "setpriv fehlt (util-linux)."
    setpriv --reuid "$PUID" --regid "$PGID" --clear-groups test -w "$MEDIA_DIR" \
      || die "${MEDIA_DIR} ist für UID ${PUID} nicht beschreibbar (NFS-Root-Squash?)."
  fi
else
  install -d -m 0755 "${OWN[@]}" "$MEDIA_DIR"
fi
install -d -m 0750 "${OWN[@]}" "$DOWNLOAD_DIR"
ok "Verzeichnisse angelegt"

echo ">>> Docker installieren / prüfen"
if ! command -v docker >/dev/null 2>&1 || ! docker compose version >/dev/null 2>&1; then
  echo "    lade get.docker.com ..."
  curl -fsSL --retry 3 --retry-delay 2 -o /tmp/get-docker.sh https://get.docker.com \
    || die "get.docker.com nicht ladbar."
  sh /tmp/get-docker.sh || die "Docker-Installation fehlgeschlagen."
else
  echo "    Docker bereits vorhanden: $(docker --version 2>/dev/null || echo unbekannt)"
fi
command -v docker >/dev/null 2>&1 || die "docker fehlt nach der Installation."
docker compose version >/dev/null 2>&1 || die "docker compose (v2-Plugin) fehlt."
DOCKER_BIN=$(command -v docker)

systemctl enable docker >/dev/null 2>&1 || true
systemctl start docker >/dev/null 2>&1 || true
for _ in $(seq 1 30); do
  docker info >/dev/null 2>&1 && break
  sleep 1
done
docker info >/dev/null 2>&1 || die "Docker-Daemon startet nicht (LXC-Features nesting/keyctl prüfen)."
ok "Docker bereit: $(docker --version 2>/dev/null | head -1)"

echo ">>> Compose-Datei und .env schreiben"
cat > "$COMPOSE_FILE" <<'COMPOSE'
# =============================================================================
#  BookWormServer – Docker-Stack im LXC
#  bookworm-arr : Audible-Bibliothek holen + nach M4B/MP3 befreien  (:8484)
#  dufs         : Dateibrowser für die fertigen Hörbücher          (:8081)
#
#  Die Werte kommen aus /opt/bookworm/.env (schreibt der Installer).
#  Manuell: .env.example -> .env kopieren, Werte setzen, `docker compose up -d`.
# =============================================================================

services:
  bookworm:
    image: "ghcr.io/mottipython/bookworm-arr:${BOOKWORM_TAG:-latest}"
    container_name: bookworm
    environment:
      PUID: "${PUID:-1000}"
      PGID: "${PGID:-1000}"
      TZ: "${TZ:-Europe/Berlin}"
    volumes:
      - ./bookworm/config:/config
      # .aax/.aaxc-Zwischendownloads liegen auf demselben großen Datenträger
      - "${DOWNLOAD_DIR:-/opt/bookworm/bookworm/audiobooks/.bookworm-downloads}:/downloads"
      # fertige M4B/MP3 – diesen Ordner bekommt auch Audiobookshelf
      - "${MEDIA_DIR:-/opt/bookworm/bookworm/audiobooks}:/audiobooks"
    ports:
      - "${BOOKWORM_PORT:-8484}:8484"
    restart: unless-stopped
    security_opt:
      - no-new-privileges:true

  files:
    image: "sigoden/dufs:${DUFS_TAG:-latest}"
    container_name: bookworm-files
    # :ro = nur lesen/herunterladen; gelöscht wird über Bookworm/Dateisystem
    command:
      - /data
      - -a
      - "${FILES_USER:-admin}:${FILES_PASS:?FILES_PASS fehlt – .env prüfen}@/:ro"
      - --hidden
      - .bookworm-downloads
    volumes:
      - "${MEDIA_DIR:-/opt/bookworm/bookworm/audiobooks}:/data:ro"
    ports:
      - "${FILES_PORT:-8081}:5000"
    restart: unless-stopped
    security_opt:
      - no-new-privileges:true
COMPOSE
chmod 0640 "$COMPOSE_FILE"

umask 077
{
  printf 'PUID=%s\n' "$PUID"
  printf 'PGID=%s\n' "$PGID"
  printf 'TZ=%s\n' "$TZ"
  printf 'BOOKWORM_PORT=%s\n' "$BOOKWORM_PORT"
  printf 'FILES_PORT=%s\n' "$FILES_PORT"
  printf 'FILES_USER=%s\n' "$FILES_USER"
  printf 'FILES_PASS=%s\n' "$FILES_PASS"
  printf 'MEDIA_DIR=%s\n' "$MEDIA_DIR"
  printf 'DOWNLOAD_DIR=%s\n' "$DOWNLOAD_DIR"
  printf 'BOOKWORM_TAG=%s\n' "$BOOKWORM_TAG"
  printf 'DUFS_TAG=%s\n' "$DUFS_TAG"
} > "${APP_DIR}/.env"
chmod 0600 "${APP_DIR}/.env"
((TEST_MODE)) || chown root:root "${APP_DIR}/.env"
ok "Compose-Datei + .env geschrieben"

cd "$APP_DIR"
docker compose config -q || die "docker compose config meldet einen Fehler."
ok "Compose-Konfiguration gültig"

echo ">>> Images laden"
pulled=0
for attempt in 1 2 3; do
  if docker compose pull; then pulled=1; break; fi
  warn "Pull-Versuch ${attempt}/3 fehlgeschlagen – neuer Versuch in 5 s"
  sleep 5
done
((pulled)) || warn "Pull fehlgeschlagen – versuche Start mit lokal vorhandenen Images."

echo ">>> Stack starten"
docker compose up -d --remove-orphans || die "docker compose up fehlgeschlagen."

echo ">>> Health-Checks"
book_ok=0
for _ in $(seq 1 90); do
  if curl -fsS --max-time 5 "http://127.0.0.1:${BOOKWORM_PORT}/api/health" >/dev/null 2>&1; then
    book_ok=1; break
  fi
  sleep 2
done
((book_ok)) || {
  docker compose logs --tail 60 bookworm || true
  die "bookworm-arr antwortet nicht auf /api/health."
}
ok "bookworm-arr antwortet"

files_ok=0
for _ in $(seq 1 30); do
  if curl -fsS --max-time 5 -u "${FILES_USER}:${FILES_PASS}" "http://127.0.0.1:${FILES_PORT}/" >/dev/null 2>&1; then
    files_ok=1; break
  fi
  sleep 1
done
((files_ok)) || {
  docker compose logs --tail 60 files || true
  die "dufs antwortet nicht (Login prüfen)."
}
ok "dufs antwortet mit Login"

echo ">>> systemd-Unit"
cat > "${SYSTEMD_DIR}/bookworm.service" <<UNIT
[Unit]
Description=Bookworm Audible stack (bookworm-arr + dufs)
Requires=docker.service
After=docker.service network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=${APP_DIR}
ExecStart=${DOCKER_BIN} compose up -d --remove-orphans
ExecStop=${DOCKER_BIN} compose down
TimeoutStartSec=300

[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
systemctl enable bookworm.service >/dev/null 2>&1
systemctl restart bookworm.service
ok "Autostart aktiv (bookworm.service)"
echo "✔ In-Container-Setup fertig"
INNEREOF
  chmod 0700 "$dest"
}

# ── Verifikation vom Host ───────────────────────────────────────────────────
verify_install() {
  CURRENT_STAGE="Verifikation"
  local okflag=1 i

  if pct exec "$CT_ID" -- systemctl is-active --quiet bookworm.service; then
    ok "Service bookworm.service ist aktiv"
  else
    err "Service bookworm.service ist NICHT aktiv"
    okflag=0
  fi

  local states
  states=$(pct exec "$CT_ID" -- docker inspect -f '{{.Name}}={{.State.Running}}' bookworm bookworm-files 2>/dev/null || true)
  if grep -q '/bookworm=true' <<< "$states" && grep -q '/bookworm-files=true' <<< "$states"; then
    ok "Container bookworm + bookworm-files laufen"
  else
    err "Nicht beide Container laufen: ${states:-<keine Ausgabe>}"
    okflag=0
  fi

  for ((i = 1; i <= 60; i++)); do
    if curl -fsS --max-time 5 "http://${CT_IP}:${BOOKWORM_PORT}/api/health" >/dev/null 2>&1; then
      ok "Bookworm-UI erreichbar: http://${CT_IP}:${BOOKWORM_PORT}"
      break
    fi
    sleep 2
  done
  if ((i > 60)); then
    err "Bookworm-UI antwortet nicht auf Port ${BOOKWORM_PORT}"
    okflag=0
  fi

  local files_pass
  files_pass=$(pct exec "$CT_ID" -- sed -n 's/^FILES_PASS=//p' "${APP_DIR}/.env" 2>/dev/null | head -n1 || true)
  for ((i = 1; i <= 30; i++)); do
    if curl -fsS --max-time 5 -u "${FILES_USER}:${files_pass}" "http://${CT_IP}:${FILES_PORT}/" >/dev/null 2>&1; then
      ok "Dateibrowser erreichbar: http://${CT_IP}:${FILES_PORT}"
      break
    fi
    sleep 1
  done
  if ((i > 30)); then
    err "Dateibrowser antwortet nicht auf Port ${FILES_PORT}"
    okflag=0
  fi

  if ((!okflag)); then
    warn "---- Diagnose ----"
    pct exec "$CT_ID" -- docker compose -f "$COMPOSE_FILE" ps -a || true
    pct exec "$CT_ID" -- docker compose -f "$COMPOSE_FILE" logs --tail 40 || true
    die "Installation unvollständig – siehe Ausgabe oben."
  fi
}

# ── Zusammenfassung ─────────────────────────────────────────────────────────
summary() {
  local files_pass
  files_pass=$(pct exec "$CT_ID" -- sed -n 's/^FILES_PASS=//p' "${APP_DIR}/.env" 2>/dev/null | head -n1 || true)

  printf '\n'
  ok "${APP_NAME} ist bereit."
  printf '  Bookworm-UI  : %shttp://%s:%s%s\n' "$GREEN" "$CT_IP" "$BOOKWORM_PORT" "$NC"
  printf '  Dateibrowser : %shttp://%s:%s%s  (%s / %s)\n' "$GREEN" "$CT_IP" "$FILES_PORT" "$NC" "$FILES_USER" "${files_pass:-siehe .env}"
  printf '  Hostname     : %s\n' "$CT_HOSTNAME"
  printf '  CTID         : %s\n' "$CT_ID"
  printf '  Installer    : v%s\n' "$INSTALLER_VERSION"
  printf '  Ressourcen   : %s vCPU, %s MB RAM, %s GB Disk (%s)\n' "$CT_CORES" "$CT_MEMORY" "$CT_DISK" "$CT_STORAGE"
  if ((MEDIA_MOUNTED)); then
    printf '  Hörbücher    : %s → %s (backup=0)\n' "$MEDIA_PATH" "$MEDIA_DIR"
  else
    printf '  Hörbücher    : %s (im Container)\n' "$MEDIA_DIR"
  fi
  if [[ -n "$CT_PASSWORD" ]]; then
    printf '  Container-PW : %s (root; bitte ändern)\n' "$CT_PASSWORD"
  fi
  printf '  Log          : %s\n' "$LOG_FILE"
  printf '\n'
  printf '  Nächster Schritt:\n'
  printf '   1. http://%s:%s öffnen und ein Passwort (mind. 10 Zeichen) setzen.\n' "$CT_IP" "$BOOKWORM_PORT"
  printf '   2. „Library card“: Store = de, „Sign me in“, Amazon-Login.\n'
  printf '   3. Fehlerseite ist normal: komplette Adresse kopieren, zurück einfügen.\n'
  printf '   4. Shelf → „Bust '\''em all out!“\n'
  printf '\n'
  printf '  Update   : %s --update\n' "$ONE_LINER"
  printf '  Status   : %s --status\n' "$ONE_LINER"
  printf '  Konsole  : pct enter %s\n' "$CT_ID"
}

# ── Update / Status / Uninstall ────────────────────────────────────────────
resolve_existing_ct() {
  [[ -n "$CT_ID" ]] || CT_ID=$(find_ct_by_hostname)
  [[ -n "$CT_ID" ]] || die "Kein bookworm-Container gefunden. Mit --id <CTID> angeben."
  ct_is_occupied "$CT_ID" || die "Container ${CT_ID} existiert nicht."
}

ensure_running() {
  pct status "$CT_ID" 2>/dev/null | grep -q running || {
    info "Starte Container ${CT_ID}"
    pct start "$CT_ID"
  }
  wait_for_container
}

do_status() {
  CURRENT_STAGE="Status"
  resolve_existing_ct
  local status
  status=$(pct status "$CT_ID" 2>/dev/null | awk '{print $2}')
  printf '\n%s%s – Status%s\n' "$CYAN" "$APP_NAME" "$NC"
  printf '  CTID       : %s\n' "$CT_ID"
  printf '  Status     : %s\n' "$status"
  if [[ "$status" == "running" ]]; then
    hydrate_from_ct
    CT_IP=$(pct exec "$CT_ID" -- ip -4 -o addr show dev eth0 2>/dev/null \
      | awk '{print $4}' | cut -d/ -f1 | head -n1 || true)
    printf '  IP         : %s\n' "${CT_IP:-unbekannt}"
    printf '  Bookworm   : http://%s:%s\n' "${CT_IP:-<ip>}" "$BOOKWORM_PORT"
    printf '  Dateien    : http://%s:%s\n' "${CT_IP:-<ip>}" "$FILES_PORT"
    printf '  Service    : %s\n' "$(pct exec "$CT_ID" -- systemctl is-active bookworm.service 2>/dev/null || echo unbekannt)"
    printf '  Container  :\n'
    pct exec "$CT_ID" -- docker ps --format '    {{.Names}}: {{.Status}}' 2>/dev/null || true
  fi
  printf '\n'
}

do_update() {
  CURRENT_STAGE="Update"
  resolve_existing_ct
  ensure_running
  hydrate_from_ct
  info "Lade neue Images und erstelle die Container neu (Daten bleiben)"
  pct exec "$CT_ID" -- bash -c '
    set -Eeuo pipefail
    cd /opt/bookworm
    for i in 1 2 3; do docker compose pull && break; sleep 5; done
    docker compose up -d --remove-orphans
    systemctl restart bookworm.service
  '
  verify_install
  ok "Update abgeschlossen."
  summary
}

do_uninstall() {
  CURRENT_STAGE="Deinstall"
  resolve_existing_ct
  local host
  host=$(ct_hostname "$CT_ID")
  [[ "$host" == "$CT_HOSTNAME" ]] || die "CT ${CT_ID} heißt '${host}', nicht '${CT_HOSTNAME}'. Abbruch."

  if ! ask_yes_no "Container ${CT_ID} wirklich löschen? Daten im CT gehen verloren, ${MEDIA_PATH:-der Medienordner} bleibt." n; then
    info "Abgebrochen."
    exit 0
  fi

  if pct status "$CT_ID" 2>/dev/null | grep -q running; then
    pct exec "$CT_ID" -- systemctl disable --now bookworm.service >/dev/null 2>&1 || true
    pct exec "$CT_ID" -- bash -c 'cd /opt/bookworm && docker compose down --remove-orphans' >/dev/null 2>&1 || true
  fi
  pct stop "$CT_ID" >/dev/null 2>&1 || true
  pct destroy "$CT_ID" || die "Container ${CT_ID} ließ sich nicht löschen."
  if [[ -n "$MEDIA_PATH" ]]; then
    ok "Container ${CT_ID} gelöscht. Host-Ordner ${MEDIA_PATH} bleibt erhalten."
  else
    ok "Container ${CT_ID} gelöscht."
  fi
}

# ── Installation ────────────────────────────────────────────────────────────
interactive_config() {
  ((!NON_INTERACTIVE)) || return 0
  local input

  ask "Container-ID" "$CT_ID" input
  while ! validate_ctid "$input"; do
    ask "Container-ID" "$CT_ID" input
  done
  CT_ID="$input"

  ask "vCPU-Kerne" "$CT_CORES" CT_CORES
  ask "RAM in MB" "$CT_MEMORY" CT_MEMORY
  ask "Root-Disk in GB (Hörbücher besser per --media-path)" "$CT_DISK" CT_DISK

  local ip_default=""
  [[ "$CT_IP_MODE" != "dhcp" ]] && ip_default="$CT_IP_MODE"
  ask "Statische IP (CIDR, leer = DHCP)" "$ip_default" input
  if [[ -n "$input" ]]; then
    CT_IP_MODE="$input"
    ask "Gateway" "$CT_GATEWAY" CT_GATEWAY
  else
    CT_IP_MODE="dhcp"
  fi

  ask "Host-Ordner für Hörbücher (leer = im Container, z. B. /mnt/hoerbuecher)" "$MEDIA_PATH" MEDIA_PATH
}

do_install() {
  CURRENT_STAGE="Installation"
  info "BookWormServer Installer v${INSTALLER_VERSION} – Images: ${BOOKWORM_IMAGE}:${BOOKWORM_TAG}, ${DUFS_IMAGE}:${DUFS_TAG}"

  [[ -n "$CT_ID" ]] || CT_ID=$(next_free_id)
  validate_ctid "$CT_ID" || die "Ungültige CTID: ${CT_ID}"

  if ct_is_occupied "$CT_ID"; then
    local host
    host=$(ct_hostname "$CT_ID")
    if [[ "$FORCE_RECREATE" == "1" ]]; then
      [[ "$host" == "$CT_HOSTNAME" ]] \
        || die "CT ${CT_ID} heißt '${host}', nicht '${CT_HOSTNAME}'. --force verweigert."
      warn "Container ${CT_ID} (${host}) existiert – wird ersetzt."
      if ask_yes_no "Wirklich löschen und neu installieren? Daten im CT gehen verloren." n; then
        pct stop "$CT_ID" >/dev/null 2>&1 || true
        pct destroy "$CT_ID"
        ok "Alter Container ${CT_ID} gelöscht."
      else
        die "Abbruch – CT ${CT_ID} bleibt bestehen."
      fi
    elif [[ "$host" == "$CT_HOSTNAME" ]] \
         && ask_yes_no "Container ${CT_ID} existiert (${host}). Update statt Neuinstallation?" y; then
      ACTION="update"
      do_update
      exit 0
    else
      die "CT ${CT_ID} ist belegt (${host:-unbekannt}). Andere ID wählen oder --force (nur für bookworm)."
    fi
  fi

  interactive_config
  validate_ctid "$CT_ID" || die "Ungültige CTID: ${CT_ID}"
  ct_is_occupied "$CT_ID" && die "CT ${CT_ID} ist inzwischen belegt."

  [[ "$BOOKWORM_PORT" =~ ^[0-9]+$ ]] || die "--port muss eine Zahl sein."
  [[ "$FILES_PORT" =~ ^[0-9]+$ ]] || die "--files-port muss eine Zahl sein."
  ((BOOKWORM_PORT <= 65535 && FILES_PORT <= 65535)) || die "Ports müssen ≤ 65535 sein."
  [[ "$BOOKWORM_PORT" != "$FILES_PORT" ]] || die "Bookworm- und Dateibrowser-Port müssen verschieden sein."
  [[ "$FILES_USER" =~ ^[A-Za-z0-9._-]+$ ]] || die "--files-user: nur Buchstaben, Zahlen, . _ - erlaubt."

  [[ -n "$FILES_PASS" ]] || FILES_PASS=$(gen_password)
  [[ "$FILES_PASS" =~ ^[A-Za-z0-9]+$ ]] \
    || die "--files-password: nur Buchstaben/Zahlen (Dufs-Login-Syntax)."
  [[ -n "$CT_PASSWORD" ]] || CT_PASSWORD=$(gen_password)

  prepare_media_path
  prepare_local_media
  select_storage
  check_storage_space
  select_template

  if ! ask_yes_no "Jetzt CT ${CT_ID} erstellen und installieren?" y; then
    info "Abgebrochen."
    exit 0
  fi

  cleanup_orphan_ct_dir
  create_container
  wait_for_container
  mount_media_into_ct
  TMP_DIR=$(mktemp -d /tmp/bookworm-installer.XXXXXX)
  write_inner_script "${TMP_DIR}/provision.sh"

  CURRENT_STAGE="In-Container-Setup"
  info "Kopiere Setup-Skript in den Container"
  pct push "$CT_ID" "${TMP_DIR}/provision.sh" /tmp/bookworm-provision.sh --perms 700

  info "Führe In-Container-Setup aus (Images werden geladen, das dauert ein paar Minuten)"
  pct exec "$CT_ID" -- /usr/bin/env \
    APP_DIR="$APP_DIR" \
    PUID="$PUID" PGID="$PGID" TZ="$TZ_VALUE" \
    BOOKWORM_PORT="$BOOKWORM_PORT" FILES_PORT="$FILES_PORT" \
    FILES_USER="$FILES_USER" FILES_PASS="$FILES_PASS" \
    MEDIA_DIR="$MEDIA_DIR" DOWNLOAD_DIR="$DOWNLOAD_DIR" MEDIA_MOUNTED="$MEDIA_MOUNTED" \
    BOOKWORM_TAG="$BOOKWORM_TAG" DUFS_TAG="$DUFS_TAG" \
    bash /tmp/bookworm-provision.sh

  verify_install
  summary
}

# ── Main ────────────────────────────────────────────────────────────────────
main() {
  if ((PRINT_INNER)); then
    local tmp
    tmp=$(mktemp /tmp/bookworm-inner.XXXXXX)
    write_inner_script "$tmp"
    cat "$tmp"
    rm -f "$tmp"
    exit 0
  fi

  require_root
  case "$ACTION" in
    status)    do_status ;;
    update)    do_update ;;
    uninstall) do_uninstall ;;
    install)   do_install ;;
    *)         die "Unbekannte Aktion: ${ACTION}" ;;
  esac
}

main "$@"
