#!/usr/bin/env bash
# =============================================================================
#  🎤 Transcribee – Proxmox VE One-Liner Installer (Community-Scripts-Stil)
#  Installer-Repo: https://github.com/HatchetMan111/TranscribeeServer
#  Upstream:       https://github.com/bugbakery/transcribee (AGPL-3.0)
#
#  Legt einen unprivilegierten Debian-12-LXC an (Docker CE + Compose-Plugin,
#  Features nesting=1,keyctl=1, onboot=1) und betreibt transcribee web als
#  Docker-Compose-Stack:
#    - Backend (FastAPI + eingebautes React-Frontend) auf Port 8793
#    - CPU-Worker (faster-whisper + SpeechBrain-Diarisierung, Modelle im Volume)
#    - PostgreSQL 18 + Redis 8
#  Die Upstream-Deploy-Compose hat Lücken (Worker-Token-Pfad fehlt, kein
#  Storage-/Modell-Volume, unsicheres Secret, keine Restart-Policies); dieser
#  Installer schreibt eine korrigierte Compose-Datei, erzeugt Zufalls-Secrets
#  in /opt/transcribee/.env (0600) und legt automatisch einen Admin-Benutzer an.
#
#  Aufruf auf dem Proxmox-Host (root):
#    bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/TranscribeeServer/main/install/transcribee.sh)"
#  Mit Optionen (hinter dem schließenden Anführungszeichen):
#    ... " --id 115 --port 8793 --memory 4096
#  Update / Status / Reboot-Test / Deinstall:
#    ... " --update   |  ... " --status  |  ... " --reboot-test  |  ... " --uninstall
# =============================================================================
set -Eeuo pipefail

APP_DISPLAY="Transcribee"
APP_SLUG="transcribee"
INSTALLER_VERSION="1.0.0"
UPSTREAM_URL="https://github.com/bugbakery/transcribee"
REPO_URL="https://github.com/HatchetMan111/TranscribeeServer"
REPO_REF="main"
RAW_BASE="https://raw.githubusercontent.com/HatchetMan111/TranscribeeServer/${REPO_REF}"

DEFAULT_OS="debian-12-standard"
FEATURES="nesting=1,keyctl=1"
SERVICE_NAME="transcribee"

# ── Defaults (per Umgebungsvariable oder CLI überschreibbar) ────────────────
CT_ID="${CT_ID:-${CTID:-}}"
CT_HOSTNAME="${CT_HOSTNAME:-${GUEST_NAME:-transcribee}}"
UI_PORT="${UI_PORT:-8793}"
CT_CORES="${CT_CORES:-4}"
CT_MEMORY="${CT_MEMORY:-4096}"
CT_SWAP="${CT_SWAP:-2048}"
CT_ROOTFS="${CT_ROOTFS:-12}"
CT_STORAGE="${CT_STORAGE:-}"
TEMPLATE_STORE="${TEMPLATE_STORE:-local}"
CT_BRIDGE="${CT_BRIDGE:-vmbr0}"
CT_IP="${CT_IP:-}"
CT_GATEWAY="${CT_GATEWAY:-}"
CT_PASSWORD="${CT_PASSWORD:-}"
CT_SSHKEY="${CT_SSHKEY:-}"
ADMIN_USER="${ADMIN_USER:-admin}"
ADMIN_PASSWORD="${ADMIN_PASSWORD:-}"
ASSUME_YES="${ASSUME_YES:-0}"
NON_INTERACTIVE="${NON_INTERACTIVE:-0}"
DEBUG="${DEBUG:-0}"

# ── Zustand ─────────────────────────────────────────────────────────────────
ACTION="install"
DRY_RUN="0"
CT_IP_ADDR=""
TEMPLATE_VOLID=""
ASSET_DIR=""
SUMMARY_ADMIN_USER=""
SUMMARY_ADMIN_PASS=""
SECRET_STORE="/root"

if [[ -t 1 ]]; then
  C_RESET=$'\033[0m'; C_BLUE=$'\033[0;34m'; C_GREEN=$'\033[0;32m'
  C_YELLOW=$'\033[1;33m'; C_RED=$'\033[0;31m'; C_CYAN=$'\033[0;36m'
else
  C_RESET=""; C_BLUE=""; C_GREEN=""; C_YELLOW=""; C_RED=""; C_CYAN=""
fi
msg_info()  { printf '%s[INFO]%s  %s\n' "$C_BLUE" "$C_RESET" "$*"; }
msg_ok()    { printf '%s[ OK ]%s  %s\n' "$C_GREEN" "$C_RESET" "$*"; }
msg_warn()  { printf '%s[WARN]%s  %s\n' "$C_YELLOW" "$C_RESET" "$*"; }
msg_error() { printf '%s[FAIL]%s  %s\n' "$C_RED" "$C_RESET" "$*" >&2; }
die()       { msg_error "$*"; exit 1; }

# ── Logging (vor set -u-sicherer Pfadwahl; Harness fällt auf /tmp zurück) ───
if [[ -w /var/log ]]; then LOG_DIR="/var/log"; else LOG_DIR="${TMPDIR:-/tmp}"; fi
LOG_FILE="${LOG_FILE:-${LOG_DIR}/${APP_SLUG}-install-$(date +%F-%H%M%S)-$$.log}"
exec > >(tee -i "$LOG_FILE") 2>&1

STAGE="Initialisierung"

cleanup_tmp() {
  if [[ -n "${ASSET_DIR:-}" && -d "${ASSET_DIR:-}" ]]; then
    rm -rf "$ASSET_DIR"
  fi
}
trap cleanup_tmp EXIT

print_diagnostics() {
  {
    printf '\n---- Diagnose ----\n'
    pct status "$CT_ID" 2>&1 || true
    pct config "$CT_ID" 2>&1 | grep -E '^(hostname|onboot|unprivileged|rootfs|net0|features):' || true
    pct exec "$CT_ID" -- systemctl status "$SERVICE_NAME" --no-pager -l 2>&1 || true
    pct exec "$CT_ID" -- bash -c 'journalctl -u transcribee -n 60 --no-pager 2>&1 || true; cd /opt/transcribee 2>/dev/null && docker compose ps 2>&1 && docker compose logs --tail=60 backend worker db redis 2>&1' || true
  } >&2
}

on_error() {
  local ec=$1 line=$2 cmd=$3
  trap - ERR
  set +e
  {
    printf '\n==================== FEHLER ====================\n'
    printf 'Exit-Code : %s\n' "$ec"
    printf 'Zeile     : %s\n' "$line"
    printf 'Befehl    : %s\n' "$cmd"
    printf 'Phase     : %s\n' "$STAGE"
    printf 'CTID      : %s\n' "${CT_ID:-<noch nicht gesetzt>}"
    printf 'Logdatei  : %s\n' "$LOG_FILE"
    printf '================================================\n'
  } >&2
  if [[ -n "${CT_ID:-}" ]] && command -v pct >/dev/null 2>&1 && pct status "$CT_ID" &>/dev/null; then
    print_diagnostics
  fi
  exit "$ec"
}
trap 'on_error "$?" "$LINENO" "$BASH_COMMAND"' ERR

usage() {
  cat <<EOF
${APP_DISPLAY}-Installer für Proxmox VE (v${INSTALLER_VERSION})

  bash ${APP_SLUG}.sh [Optionen]

Optionen:
  --id ID              Container-ID (Default: nächste freie ID via pvesh)
  --hostname NAME      Hostname (Default: ${CT_HOSTNAME})
  --port PORT          HTTP-Port der Web-UI (Default: ${UI_PORT})
  --cores N            vCPU (Default: ${CT_CORES})
  --memory MB          RAM in MB (Default: ${CT_MEMORY})
  --swap MB            Swap in MB (Default: ${CT_SWAP})
  --disk GB            Disk in GB (Default: ${CT_ROOTFS})
  --storage NAME       Storage (Default: auto – Thin-Pool mit Reserve, sonst dir)
  --template-store N   Template-Storage (Default: ${TEMPLATE_STORE})
  --bridge NAME        Netzwerk-Bridge (Default: ${CT_BRIDGE})
  --ip CIDR            Statische IP, z. B. 10.120.1.150/24 (Default: DHCP)
  --gateway IP         Gateway (bei statischer IP)
  --password PW        Root-Passwort des CT (Default: zufällig)
  --sshkey PATH        SSH-Public-Key für root
  --admin-user NAME    Admin-Benutzer der Web-UI (Default: ${ADMIN_USER})
  --admin-password PW  Admin-Passwort (Default: zufällig)
  --update             Bestehende Installation aktualisieren
  --status             Status der bestehenden Installation anzeigen
  --reboot-test        CT neu starten und Service/HTTP/Worker prüfen
  --uninstall          CT stoppen und löschen (Rückfrage, oder --yes)
  --dry-run            Nur Plan ausgeben, nichts verändern
  --yes, -y            Rückfragen automatisch bestätigen
  --non-interactive    Keine Rückfragen (Defaults/Env-Variablen)
  --debug, -x          Bash-Trace (set -x)
  -h, --help           Diese Hilfe

Umgebungsvariablen: CT_ID CT_HOSTNAME UI_PORT CT_CORES CT_MEMORY CT_SWAP CT_ROOTFS
                    CT_STORAGE TEMPLATE_STORE CT_BRIDGE CT_IP CT_GATEWAY
                    CT_PASSWORD CT_SSHKEY ADMIN_USER ADMIN_PASSWORD
EOF
}

parse_args() {
  local i=1 arg="" val=""
  while ((i <= $#)); do
    arg="${!i}"
    case "$arg" in
      --update)          ACTION="update"; i=$((i + 1)) ;;
      --status)          ACTION="status"; i=$((i + 1)) ;;
      --reboot-test)     ACTION="reboot"; i=$((i + 1)) ;;
      --uninstall)       ACTION="uninstall"; i=$((i + 1)) ;;
      --dry-run)         DRY_RUN="1"; i=$((i + 1)) ;;
      --yes|-y)          ASSUME_YES="1"; i=$((i + 1)) ;;
      --non-interactive) NON_INTERACTIVE="1"; i=$((i + 1)) ;;
      --debug|-x)        DEBUG="1"; i=$((i + 1)) ;;
      -h|--help)         usage; exit 0 ;;
      --)                i=$((i + 1)) ;;
      --id|--ctid|--hostname|--port|--cores|--memory|--swap|--disk|--storage|--template-store|--bridge|--ip|--gateway|--password|--sshkey|--ssh-key|--admin-user|--admin-password)
        if ((i + 1 > $#)); then
          msg_error "Wert fehlt für ${arg}"
          usage
          exit 1
        fi
        i=$((i + 1))
        val="${!i}"
        case "$arg" in
          --id|--ctid)       CT_ID="$val" ;;
          --hostname)        CT_HOSTNAME="$val" ;;
          --port)            UI_PORT="$val" ;;
          --cores)           CT_CORES="$val" ;;
          --memory)          CT_MEMORY="$val" ;;
          --swap)            CT_SWAP="$val" ;;
          --disk)            CT_ROOTFS="$val" ;;
          --storage)         CT_STORAGE="$val" ;;
          --template-store)  TEMPLATE_STORE="$val" ;;
          --bridge)          CT_BRIDGE="$val" ;;
          --ip)              CT_IP="$val" ;;
          --gateway)         CT_GATEWAY="$val" ;;
          --password)        CT_PASSWORD="$val" ;;
          --sshkey|--ssh-key) CT_SSHKEY="$val" ;;
          --admin-user)      ADMIN_USER="$val" ;;
          --admin-password)  ADMIN_PASSWORD="$val" ;;
        esac
        i=$((i + 1)) ;;
      *)
        msg_error "Unbekannte Option: ${arg}"
        usage
        exit 1 ;;
    esac
  done
}

require_root() {
  [[ ${EUID:-$(id -u)} -eq 0 ]] || die "Bitte als root ausführen (Proxmox-Shell oder sudo -i)."
  command -v pct >/dev/null 2>&1 || die "pct nicht gefunden – läuft das auf einem Proxmox-VE-Host?"
  command -v pvesh >/dev/null 2>&1 || die "pvesh nicht gefunden – läuft das auf einem Proxmox-VE-Host?"
  command -v pvesm >/dev/null 2>&1 || die "pvesm nicht gefunden – läuft das auf einem Proxmox-VE-Host?"
  command -v pveam >/dev/null 2>&1 || die "pveam nicht gefunden – läuft das auf einem Proxmox-VE-Host?"
}

validate_args() {
  if [[ -n "$CT_ID" ]]; then
    [[ "$CT_ID" =~ ^[0-9]+$ ]] || die "CT-ID muss numerisch sein: $CT_ID"
    ((CT_ID >= 100 && CT_ID <= 999999999)) || die "CT-ID muss zwischen 100 und 999999999 liegen."
  fi
  [[ "$CT_HOSTNAME" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] || die "Ungültiger Hostname: $CT_HOSTNAME"
  [[ "$UI_PORT" =~ ^[0-9]+$ ]] || die "Ungültiger Port: $UI_PORT"
  ((UI_PORT >= 1024 && UI_PORT <= 65535)) || die "Port muss zwischen 1024 und 65535 liegen: $UI_PORT"
  [[ "$CT_CORES" =~ ^[0-9]+$ ]] || die "Ungültige CPU-Anzahl: $CT_CORES"
  ((CT_CORES >= 1 && CT_CORES <= 64)) || die "CPU-Anzahl muss zwischen 1 und 64 liegen: $CT_CORES"
  [[ "$CT_MEMORY" =~ ^[0-9]+$ ]] || die "Ungültiger RAM-Wert: $CT_MEMORY"
  ((CT_MEMORY >= 1024 && CT_MEMORY <= 1048576)) || die "RAM muss zwischen 1024 und 1048576 MB liegen: $CT_MEMORY"
  [[ "$CT_SWAP" =~ ^[0-9]+$ ]] || die "Ungültiger Swap-Wert: $CT_SWAP"
  ((CT_SWAP <= 1048576)) || die "Swap zu groß: $CT_SWAP"
  [[ "$CT_ROOTFS" =~ ^[0-9]+$ ]] || die "Ungültige Disk-Größe: $CT_ROOTFS"
  ((CT_ROOTFS >= 8 && CT_ROOTFS <= 4096)) || die "Disk muss zwischen 8 und 4096 GB liegen: $CT_ROOTFS"
  [[ "$ADMIN_USER" =~ ^[A-Za-z0-9._@-]+$ ]] || die "Ungültiger Admin-Benutzername: $ADMIN_USER"
  if [[ -n "$ADMIN_PASSWORD" && "$ADMIN_PASSWORD" == *$'\n'* ]]; then
    die "Admin-Passwort darf keine Zeilenumbrüche enthalten."
  fi
  if [[ -n "$CT_IP" && ! "$CT_IP" =~ ^[0-9./]+$ ]]; then
    die "Ungültige statische IP (CIDR erwartet, z. B. 10.120.1.150/24): $CT_IP"
  fi
}

id_in_use() {
  local id=$1
  pct status "$id" &>/dev/null && return 0
  command -v qm >/dev/null 2>&1 && qm status "$id" &>/dev/null && return 0
  return 1
}

next_free_id() {
  local id
  id="$(pvesh get /cluster/nextid --output-format json 2>/dev/null | tr -d '"' || true)"
  [[ "$id" =~ ^[0-9]+$ ]] || id=100
  while id_in_use "$id"; do
    id=$((id + 1))
  done
  printf '%s\n' "$id"
}

find_ctid_by_hostname() {
  pct list 2>/dev/null | awk -v n="$CT_HOSTNAME" 'NR > 1 && $NF == n { print $1; exit }'
}

ct_is_running() {
  pct status "$1" 2>/dev/null | grep -q 'status: running'
}

write_secret_file() {
  local path=$1 content=$2
  (
    umask 077
    printf '%s\n' "$content" > "$path"
  ) 2>/dev/null || msg_warn "Konnte ${path} nicht schreiben."
}

# ── Storage: Thin-Pools zuerst, aber nur mit Reserve ───────────────────────
select_storage() {
  if [[ -n "$CT_STORAGE" ]]; then
    if ! pvesm status --content rootdir 2>/dev/null | awk 'NR > 1 { print $1 }' | grep -qx "$CT_STORAGE"; then
      die "Storage '${CT_STORAGE}' existiert nicht oder unterstützt kein rootdir."
    fi
    msg_warn "Storage '${CT_STORAGE}' explizit vorgegeben – Platz/Reserve selbst geprüft?"
    return 0
  fi

  local -a rows=()
  mapfile -t rows < <(pvesm status --content rootdir 2>/dev/null | LC_ALL=C awk '
    NR == 1 { kib = ($0 ~ /KiB/) ? 1 : 0; next }
    $3 != "active" { next }
    {
      div = kib ? 1048576 : 1073741824
      printf "%s %s %.1f %.1f\n", $1, $2, $4 / div, $(NF - 1) / div
    }')

  local thin_pick="" thin_avail="" other_pick="" other_avail=""
  local row name type total_gb avail_gb reserve_gb fits
  for row in "${rows[@]}"; do
    read -r name type total_gb avail_gb <<<"$row"
    case "$type" in
      lvmthin|zfspool|btrfs)
        reserve_gb="$(LC_ALL=C awk -v t="$total_gb" 'BEGIN { r = t * 0.25; if (r < 5) r = 5; printf "%.1f", r }')"
        fits="$(LC_ALL=C awk -v a="$avail_gb" -v d="$CT_ROOTFS" -v r="$reserve_gb" \
          'BEGIN { print (a - d >= r) ? "1" : "0" }')"
        if [[ "$fits" == "1" && -z "$thin_pick" ]]; then
          thin_pick="$name"; thin_avail="$avail_gb"
        fi
        ;;
      dir|lvm)
        fits="$(LC_ALL=C awk -v a="$avail_gb" -v d="$CT_ROOTFS" \
          'BEGIN { print (a - d >= 1) ? "1" : "0" }')"
        if [[ "$fits" == "1" && -z "$other_pick" ]]; then
          other_pick="$name"; other_avail="$avail_gb"
        fi
        ;;
    esac
  done

  if [[ -n "$thin_pick" ]]; then
    CT_STORAGE="$thin_pick"
    msg_info "Storage automatisch gewählt: ${CT_STORAGE} (Thin-Pool, ${thin_avail} GB frei)"
  elif [[ -n "$other_pick" ]]; then
    CT_STORAGE="$other_pick"
    msg_info "Storage automatisch gewählt: ${CT_STORAGE} (${other_avail} GB frei)"
    msg_info "Hinweis: Thin-Pool hatte nicht genug Platz/Reserve – daher ${CT_STORAGE}."
  else
    msg_error "Kein Storage hat genug freien Platz für ${CT_ROOTFS} GB (Thin-Pool zusätzlich mit 25 %/min. 5 GB Reserve)."
    msg_info "pvesm status prüfen, aufräumen, kleineres --disk wählen oder --storage explizit setzen."
    exit 1
  fi
}

select_template() {
  STAGE="Template"
  msg_info "Aktualisiere Template-Liste (pveam update)"
  pveam update >/dev/null 2>&1 || msg_warn "pveam update fehlgeschlagen – nutze vorhandene Templates."

  local tpl=""
  tpl="$(pveam available --section system 2>/dev/null \
    | awk -v p="^${DEFAULT_OS}_" '$2 ~ p && $2 ~ /amd64/ { print $2 }' \
    | sort -V | tail -n1 || true)"
  if [[ -z "$tpl" ]]; then
    tpl="$(pveam list "$TEMPLATE_STORE" 2>/dev/null \
      | grep -oE "${DEFAULT_OS}_[^ ]*amd64[^ ]*" | sort -V | tail -n1 || true)"
  fi
  [[ -n "$tpl" ]] || die "Kein Debian-12-Standard-Template gefunden (pveam update / Netz prüfen)."

  if ! pveam list "$TEMPLATE_STORE" 2>/dev/null | grep -qF "$tpl"; then
    msg_info "Lade Template ${tpl} nach ${TEMPLATE_STORE}"
    pveam download "$TEMPLATE_STORE" "$tpl"
  fi

  TEMPLATE_VOLID="$(pveam list "$TEMPLATE_STORE" 2>/dev/null | awk '{ print $1 }' | grep -F "$tpl" | head -n1 || true)"
  [[ -n "$TEMPLATE_VOLID" ]] || die "Template ${tpl} wurde in '${TEMPLATE_STORE}' nicht gefunden."
  msg_ok "Template: ${TEMPLATE_VOLID}"
}

generate_secrets() {
  local had_x=0
  if [[ "$-" == *x* ]]; then had_x=1; fi
  set +x
  if [[ -z "$CT_PASSWORD" ]]; then
    CT_PASSWORD="$(openssl rand -hex 12)"
  fi
  if [[ -z "$ADMIN_PASSWORD" ]]; then
    ADMIN_PASSWORD="$(openssl rand -hex 12)"
  fi
  if [[ "$had_x" == "1" ]]; then set -x; fi
  return 0
}

create_ct() {
  STAGE="Container erstellen"
  local net="name=eth0,bridge=${CT_BRIDGE}"
  if [[ -n "$CT_IP" ]]; then
    net+=",ip=${CT_IP}"
    if [[ -n "$CT_GATEWAY" ]]; then net+=",gw=${CT_GATEWAY}"; fi
  else
    net+=",ip=dhcp"
  fi

  local had_x=0
  if [[ "$-" == *x* ]]; then had_x=1; fi
  set +x
  pct create "$CT_ID" "$TEMPLATE_VOLID" \
    --hostname "$CT_HOSTNAME" \
    --cores "$CT_CORES" \
    --memory "$CT_MEMORY" \
    --swap "$CT_SWAP" \
    --rootfs "${CT_STORAGE}:${CT_ROOTFS}" \
    --net0 "$net" \
    --unprivileged 1 \
    --features "$FEATURES" \
    --onboot 1 \
    --start 1 \
    --password "$CT_PASSWORD" \
    --description "${APP_DISPLAY} – ${REPO_URL}"
  if [[ "$had_x" == "1" ]]; then set -x; fi

  write_secret_file "${SECRET_STORE}/${APP_SLUG}-root-password" "$CT_PASSWORD"
  msg_ok "Container ${CT_ID} (${CT_HOSTNAME}) erstellt und gestartet"
}

wait_for_ct() {
  STAGE="Container-Start"
  local i ip=""
  for i in $(seq 1 60); do
    if ct_is_running "$CT_ID"; then break; fi
    sleep 1
  done
  ct_is_running "$CT_ID" || die "Container ${CT_ID} läuft nach 60 s nicht."

  for i in $(seq 1 90); do
    ip="$(pct exec "$CT_ID" -- ip -4 -o addr show dev eth0 2>/dev/null \
      | awk '{ print $4 }' | cut -d/ -f1 | head -n1 || true)"
    if [[ -n "$ip" ]]; then
      CT_IP_ADDR="$ip"
      break
    fi
    sleep 1
  done
  [[ -n "$CT_IP_ADDR" ]] || {
    msg_error "Container ${CT_ID} hat keine IPv4-Adresse erhalten."
    pct exec "$CT_ID" -- ip addr 2>&1 || true
    exit 1
  }
  msg_ok "Container-IP: ${CT_IP_ADDR}"
}

# ── Installer-Dateien (Inner-Script, Compose, Unit) in den CT bringen ───────
prepare_assets() {
  STAGE="Installer-Dateien vorbereiten"
  local tmp src_dir="" cb=""
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/${APP_SLUG}-install.XXXXXX")"
  chmod 700 "$tmp"
  ASSET_DIR="$tmp"

  if [[ -n "${BASH_SOURCE[0]:-}" ]]; then
    src_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd || true)"
  fi

  if [[ -n "$src_dir" && -f "${src_dir}/transcribee-inner.sh" \
        && -f "${src_dir}/../deploy/docker-compose.yml" \
        && -f "${src_dir}/../deploy/transcribee.service" ]]; then
    cp "${src_dir}/transcribee-inner.sh" "${tmp}/transcribee-inner.sh"
    cp "${src_dir}/../deploy/docker-compose.yml" "${tmp}/docker-compose.yml"
    cp "${src_dir}/../deploy/transcribee.service" "${tmp}/transcribee.service"
    msg_info "Verwende lokale Installer-Dateien aus ${src_dir}"
  else
    cb="$(date +%s)"
    msg_info "Lade Installer-Dateien von GitHub (${RAW_BASE})"
    curl -fsSL --max-time 60 "${RAW_BASE}/install/transcribee-inner.sh?cb=${cb}" -o "${tmp}/transcribee-inner.sh"
    curl -fsSL --max-time 60 "${RAW_BASE}/deploy/docker-compose.yml?cb=${cb}" -o "${tmp}/docker-compose.yml"
    curl -fsSL --max-time 60 "${RAW_BASE}/deploy/transcribee.service?cb=${cb}" -o "${tmp}/transcribee.service"
  fi
  [[ -s "${tmp}/transcribee-inner.sh" && -s "${tmp}/docker-compose.yml" && -s "${tmp}/transcribee.service" ]] \
    || die "Installer-Dateien sind leer oder unvollständig."
}

push_assets() {
  local mode=$1
  STAGE="Installer-Dateien in Container übertragen"
  pct exec "$CT_ID" -- mkdir -p /tmp/transcribee-install
  pct push "$CT_ID" "${ASSET_DIR}/transcribee-inner.sh" /tmp/transcribee-install/transcribee-inner.sh
  pct push "$CT_ID" "${ASSET_DIR}/docker-compose.yml" /tmp/transcribee-install/docker-compose.yml
  pct push "$CT_ID" "${ASSET_DIR}/transcribee.service" /tmp/transcribee-install/transcribee.service
  if [[ "$mode" == "install" ]]; then
    (
      umask 077
      printf '%s' "$ADMIN_PASSWORD" > "${ASSET_DIR}/admin_pass"
    )
    pct push "$CT_ID" "${ASSET_DIR}/admin_pass" /tmp/transcribee-install/admin_pass
  fi
  msg_ok "Installer-Dateien übertragen"
}

run_inner() {
  local mode=$1
  local -a envs=(
    MODE="$mode"
    HOST_PORT="$UI_PORT"
    ADMIN_USER="$ADMIN_USER"
    COMPOSE_SRC="/tmp/transcribee-install/docker-compose.yml"
    SERVICE_SRC="/tmp/transcribee-install/transcribee.service"
  )
  if [[ "$DEBUG" == "1" ]]; then envs+=(DEBUG=1); fi
  if [[ "$NON_INTERACTIVE" == "1" ]]; then envs+=(NON_INTERACTIVE=1); fi

  STAGE="Container-Installer (${mode})"
  pct exec "$CT_ID" -- env "${envs[@]}" bash /tmp/transcribee-install/transcribee-inner.sh
  msg_ok "Container-Installer abgeschlossen (${mode})"

  if [[ "$mode" == "install" && -n "$SECRET_STORE" ]]; then
    write_secret_file "${SECRET_STORE}/${APP_SLUG}-admin-credentials.txt" \
      "url=http://${CT_IP_ADDR}:${UI_PORT}
username=${ADMIN_USER}
password=${ADMIN_PASSWORD}"
  fi
}

verify_stack() {
  STAGE="Verifikation"
  local ok=1 i active=0 http_ok=0 code="" svcs="" s missing=0

  # Nach einem Reboot wartet die oneshot-Unit (docker compose up inkl.
  # Backend-Health) auf belasteten Hosts auch mal 60-120 s – daher großzügig.
  for i in $(seq 1 60); do
    if pct exec "$CT_ID" -- systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null; then
      active=1
      break
    fi
    sleep 3
  done
  if ((active)); then
    msg_ok "systemd-Service ${SERVICE_NAME} ist aktiv"
  else
    msg_error "systemd-Service ${SERVICE_NAME} ist NICHT aktiv"
    ok=0
  fi

  for i in $(seq 1 60); do
    code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 10 \
      "http://${CT_IP_ADDR}:${UI_PORT}/api/v1/config/" 2>/dev/null || true)"
    if [[ "$code" == "200" ]]; then
      http_ok=1
      break
    fi
    sleep 2
  done
  if ((http_ok)); then
    msg_ok "HTTP-Check: GET /api/v1/config/ -> 200 (Port ${UI_PORT})"
  else
    msg_error "HTTP-Check fehlgeschlagen (Status: ${code:-keine Antwort}) auf http://${CT_IP_ADDR}:${UI_PORT}/api/v1/config/"
    ok=0
  fi

  svcs="$(pct exec "$CT_ID" -- bash -c 'cd /opt/transcribee && docker compose ps --services --status running 2>/dev/null | sort | tr "\n" " "' 2>/dev/null || true)"
  for s in backend worker db redis; do
    if ! grep -qw "$s" <<<"$svcs"; then
      msg_error "Container '${s}' läuft nicht (laufend: ${svcs:-?})"
      missing=1
    fi
  done
  if ((missing)); then
    ok=0
  else
    msg_ok "Container laufen: backend worker db redis"
  fi

  if ((!ok)); then
    print_diagnostics
    die "Verifikation fehlgeschlagen – Installation unvollständig."
  fi
}

load_ct_info() {
  local p=""
  p="$(pct exec "$CT_ID" -- sed -n 's/^HOST_PORT=//p' /opt/transcribee/.env 2>/dev/null \
    | tr -d '[:space:]' | head -n1 || true)"
  if [[ "$p" =~ ^[0-9]+$ ]]; then
    UI_PORT="$p"
  fi
  SUMMARY_ADMIN_USER="$(pct exec "$CT_ID" -- sed -n 's/^username=//p' /opt/transcribee/admin-credentials.txt 2>/dev/null | head -n1 || true)"
  SUMMARY_ADMIN_PASS="$(pct exec "$CT_ID" -- sed -n 's/^password=//p' /opt/transcribee/admin-credentials.txt 2>/dev/null | head -n1 || true)"
}

ensure_existing_ct() {
  if [[ -z "$CT_ID" ]]; then
    CT_ID="$(find_ctid_by_hostname)"
  fi
  [[ -n "$CT_ID" ]] || die "Kein Container mit Hostname '${CT_HOSTNAME}' gefunden – bitte --id angeben."
  pct status "$CT_ID" >/dev/null 2>&1 || die "Container ${CT_ID} existiert nicht."
  if ! ct_is_running "$CT_ID"; then
    msg_info "Starte Container ${CT_ID} ..."
    pct start "$CT_ID"
  fi
  wait_for_ct
}

print_summary() {
  local mode=$1 storage_info=""
  storage_info="$(pct config "$CT_ID" 2>/dev/null | awk -F': ' '/^rootfs/ { split($2, a, ":"); print a[1]; exit }' || true)"
  printf '\n'
  case "$mode" in
    update) msg_ok "${APP_DISPLAY} wurde aktualisiert." ;;
    reboot) msg_ok "Reboot-Test erfolgreich – ${APP_DISPLAY} läuft wieder." ;;
    *)      msg_ok "${APP_DISPLAY} wurde erfolgreich installiert." ;;
  esac
  printf '  URL       : %shttp://%s:%s%s\n' "$C_GREEN" "$CT_IP_ADDR" "$UI_PORT" "$C_RESET"
  printf '  Hostname  : %s\n' "$CT_HOSTNAME"
  printf '  CTID      : %s\n' "$CT_ID"
  printf '  Ressourcen: %s vCPU, %s MB RAM, %s MB Swap, %s GB Disk' "$CT_CORES" "$CT_MEMORY" "$CT_SWAP" "$CT_ROOTFS"
  if [[ -n "$storage_info" ]]; then printf ' (%s)' "$storage_info"; fi
  printf '\n'
  if [[ -n "$SUMMARY_ADMIN_USER" ]]; then
    printf '  Admin     : %s' "$SUMMARY_ADMIN_USER"
    if [[ -n "$SUMMARY_ADMIN_PASS" ]]; then
      printf ' / %s' "$SUMMARY_ADMIN_PASS"
    fi
    printf '  (Login unter /login – Passwort danach ändern)\n'
  fi
  if [[ -n "$CT_PASSWORD" && -f "${SECRET_STORE}/${APP_SLUG}-root-password" ]]; then
    printf '  Root-PW   : %s (Datei %s/%s-root-password, 0600)\n' "$CT_PASSWORD" "$SECRET_STORE" "$APP_SLUG"
  fi
  printf '  Update    : Installer mit --id %s --update erneut ausführen\n' "$CT_ID"
  printf '  Reboot-Test: Installer mit --id %s --reboot-test erneut ausführen\n' "$CT_ID"
  printf '  Deinstall : Installer mit --id %s --uninstall erneut ausführen\n' "$CT_ID"
  printf '  Log       : %s\n' "$LOG_FILE"
  printf '  Hinweise  : Whisper-Modelle lädt der Worker beim ersten Auftrag in das Volume\n'
  printf '              transcribee_models (tiny/base/small/large; large braucht 6–8 GB RAM).\n'
  printf '              Upstream: %s (AGPL-3.0)\n' "$UPSTREAM_URL"
}

print_plan() {
  printf '\n%s%s – Installationsplan%s\n' "$C_CYAN" "$APP_DISPLAY" "$C_RESET"
  printf '  CTID/Name : %s / %s\n' "${CT_ID:-<nächste freie>}" "$CT_HOSTNAME"
  printf '  Ressourcen: %s vCPU, %s MB RAM, %s MB Swap, %s GB Disk\n' "$CT_CORES" "$CT_MEMORY" "$CT_SWAP" "$CT_ROOTFS"
  printf '  Storage   : %s\n' "${CT_STORAGE:-auto (Thin-Pool mit Reserve, sonst dir)}"
  printf '  Netzwerk  : %s, Bridge %s\n' "${CT_IP:+statisch ${CT_IP}}${CT_IP:-DHCP}" "$CT_BRIDGE"
  printf '  Web-Port  : %s\n' "$UI_PORT"
  printf '  Admin     : %s%s\n' "$ADMIN_USER" "${ADMIN_PASSWORD:+ (Passwort vorgegeben)}"
  printf '  Stack     : Backend + Worker + PostgreSQL 18 + Redis 8 (Docker Compose)\n'
}

action_install() {
  validate_args
  if [[ -z "$CT_ID" ]]; then
    CT_ID="$(next_free_id)"
  fi
  if id_in_use "$CT_ID"; then
    die "ID ${CT_ID} ist bereits belegt (CT oder VM)."
  fi
  generate_secrets
  print_plan
  if [[ "$DRY_RUN" == "1" ]]; then
    msg_ok "Dry-Run – nichts verändert."
    exit 0
  fi

  select_storage
  select_template
  create_ct
  wait_for_ct

  if [[ -n "$CT_SSHKEY" ]]; then
    [[ -f "$CT_SSHKEY" ]] || die "SSH-Key nicht gefunden: ${CT_SSHKEY}"
    pct exec "$CT_ID" -- mkdir -p /root/.ssh
    pct exec "$CT_ID" -- chmod 700 /root/.ssh
    pct push "$CT_ID" "$CT_SSHKEY" /root/.ssh/authorized_keys
    pct exec "$CT_ID" -- chmod 600 /root/.ssh/authorized_keys
  fi

  prepare_assets
  push_assets install
  run_inner install
  verify_stack

  SUMMARY_ADMIN_USER="$ADMIN_USER"
  SUMMARY_ADMIN_PASS="$ADMIN_PASSWORD"
  print_summary install
}

action_update() {
  validate_args
  ensure_existing_ct
  load_ct_info
  prepare_assets
  push_assets update
  run_inner update
  load_ct_info
  verify_stack
  print_summary update
}

action_status() {
  validate_args
  ensure_existing_ct
  load_ct_info
  msg_info "Status von ${APP_DISPLAY} (CT ${CT_ID}) – IP ${CT_IP_ADDR}, Port ${UI_PORT}"
  pct status "$CT_ID" 2>&1 || true
  pct config "$CT_ID" 2>/dev/null | grep -E '^(hostname|onboot|unprivileged|rootfs|net0|features):' || true
  if pct exec "$CT_ID" -- systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null; then
    msg_ok "systemd-Service ${SERVICE_NAME} ist aktiv"
  else
    msg_error "systemd-Service ${SERVICE_NAME} ist NICHT aktiv"
  fi
  local svcs="" code=""
  svcs="$(pct exec "$CT_ID" -- bash -c 'cd /opt/transcribee && docker compose ps --services --status running 2>/dev/null | sort | tr "\n" " "' 2>/dev/null || true)"
  msg_info "Laufende Container: ${svcs:-keine}"
  code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 10 \
    "http://${CT_IP_ADDR}:${UI_PORT}/api/v1/config/" 2>/dev/null || true)"
  msg_info "HTTP GET /api/v1/config/: ${code:-keine Antwort}"
  if [[ -n "$SUMMARY_ADMIN_USER" ]]; then
    msg_info "Admin-Benutzer: ${SUMMARY_ADMIN_USER} (Passwort in /opt/transcribee/admin-credentials.txt im CT)"
  fi
}

action_reboot_test() {
  validate_args
  ensure_existing_ct
  load_ct_info
  msg_info "Reboote Container ${CT_ID} ..."
  pct reboot "$CT_ID"
  sleep 2
  CT_IP_ADDR=""
  wait_for_ct
  verify_stack
  print_summary reboot
}

action_uninstall() {
  validate_args
  if [[ -z "$CT_ID" ]]; then
    CT_ID="$(find_ctid_by_hostname)"
  fi
  [[ -n "$CT_ID" ]] || die "Kein Container mit Hostname '${CT_HOSTNAME}' gefunden – bitte --id angeben."
  pct status "$CT_ID" >/dev/null 2>&1 || die "Container ${CT_ID} existiert nicht."

  if [[ "$ASSUME_YES" != "1" ]]; then
    if [[ "$NON_INTERACTIVE" == "1" || ! -t 0 ]]; then
      die "Nicht-interaktiv: zum Löschen --yes ergänzen."
    fi
    local answer=""
    read -r -p "Container ${CT_ID} (${CT_HOSTNAME}) wirklich stoppen und löschen? (ja/NEIN): " answer
    [[ "$answer" == "ja" ]] || die "Abgebrochen – nichts gelöscht."
  fi

  if ct_is_running "$CT_ID"; then
    pct stop "$CT_ID" || msg_warn "pct stop meldete einen Fehler – versuche destroy."
  fi
  pct destroy "$CT_ID" --purge
  rm -f "${SECRET_STORE}/${APP_SLUG}-root-password" \
        "${SECRET_STORE}/${APP_SLUG}-admin-credentials.txt" 2>/dev/null || true
  msg_ok "Container ${CT_ID} gestoppt und gelöscht (Storage freigegeben)."
}

main() {
  parse_args "$@"
  if [[ "$DEBUG" == "1" ]]; then
    echo "--- DEBUG: set -x aktiv ---"
    set -x
  fi
  require_root

  if [[ -z "$CT_HOSTNAME" ]]; then
    CT_HOSTNAME="$APP_SLUG"
  fi
  if [[ ! -w /root ]]; then
    SECRET_STORE="${HOME:-${TMPDIR:-/tmp}}"
  fi

  case "$ACTION" in
    uninstall) action_uninstall ;;
    status)    action_status ;;
    reboot)    action_reboot_test ;;
    update)    action_update ;;
    install)
      if [[ -n "$CT_ID" ]] && id_in_use "$CT_ID"; then
        msg_warn "Container ${CT_ID} existiert bereits – starte Update (Daten bleiben erhalten)."
        action_update
      else
        action_install
      fi
      ;;
  esac
}

main "$@"
