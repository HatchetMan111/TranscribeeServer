#!/usr/bin/env bash
# =============================================================================
#  Transcribee-Proxmox – Inner-Installer (läuft als root im LXC)
#
#  Wird vom Host-Installer (install/transcribee.sh) per `pct exec` gestartet.
#  Aufgaben:
#    - Docker CE + Compose-Plugin aus dem offiziellen Docker-Apt-Repo installieren
#    - Korrigierte Compose-Datei + systemd-Unit nach /opt/transcribee bzw.
#      /etc/systemd/system installieren
#    - .env mit Zufalls-Secrets (POSTGRES_PASSWORD, SECRET_KEY) nur beim
#      ersten Lauf erzeugen (bleibt bei Updates erhalten)
#    - Stack starten, auf healthy Backend warten, Admin-Benutzer anlegen
#      (nur Install), Worker-Verbindung über worker.last_seen verifizieren
#
#  Umgebung (vom Host gesetzt):
#    MODE=install|update   HOST_PORT=8793   ADMIN_USER=admin
#    COMPOSE_SRC=…         SERVICE_SRC=…
#    /tmp/transcribee-install/admin_pass enthält das Admin-Passwort (nur Install)
# =============================================================================
set -Eeuo pipefail

OPT_DIR="/opt/transcribee"
ENV_FILE="${OPT_DIR}/.env"
CRED_FILE="${OPT_DIR}/admin-credentials.txt"
SERVICE_NAME="transcribee"
UNIT_FILE="/etc/systemd/system/${SERVICE_NAME}.service"
BASE_DIR="/tmp/transcribee-install"

MODE="${MODE:-install}"
HOST_PORT="${HOST_PORT:-8793}"
ADMIN_USER="${ADMIN_USER:-admin}"
COMPOSE_SRC="${COMPOSE_SRC:-${BASE_DIR}/docker-compose.yml}"
SERVICE_SRC="${SERVICE_SRC:-${BASE_DIR}/transcribee.service}"
PASS_FILE="${PASS_FILE:-${BASE_DIR}/admin_pass}"

# Mobiler CSS-Patch (wird in die index.html des Backend-Images injiziert und
# per Bind-Mount über /app/backend/public/index.html gelegt):
#   - Login-/New-Dialog (.w-96 = 384px) bleibt auf schmalen Displays im Viewport
#   - verstecktes Datei-Input auf /new (absolute, w-full) läuft nicht mehr rechts raus
#   - kein horizontales Scrollen/Overscroll der Seite
MOBILE_FIX_CSS='<style id="lv-mobile-fix">html,body{overflow-x:clip;overscroll-behavior-x:none}@media (max-width:480px){.w-96{width:24rem!important;max-width:calc(100vw - 16px)!important}}input[type="file"].absolute{left:0!important;right:0!important;width:100%!important}</style>'

STAGE="Initialisierung"

msg_info() { printf '[INFO] %s\n' "$*"; }
msg_ok()   { printf '[ OK ] %s\n' "$*"; }
msg_warn() { printf '[WARN] %s\n' "$*"; }
msg_err()  { printf '[FAIL] %s\n' "$*" >&2; }
die()      { msg_err "$*"; exit 1; }

on_error() {
  local ec=$1 line=$2 cmd=$3
  trap - ERR
  set +e
  rm -f "$PASS_FILE" 2>/dev/null || true
  {
    printf '\n==================== FEHLER (im Container) ====================\n'
    printf 'Exit-Code : %s\n' "$ec"
    printf 'Zeile     : %s\n' "$line"
    printf 'Befehl    : %s\n' "$cmd"
    printf 'Phase     : %s\n' "$STAGE"
    printf '===============================================================\n'
    systemctl status "$SERVICE_NAME" --no-pager -l 2>&1 || true
    if [[ -f "${OPT_DIR}/docker-compose.yml" ]]; then
      (cd "$OPT_DIR" && docker compose ps 2>&1) || true
      (cd "$OPT_DIR" && docker compose logs --tail=60 backend worker db redis 2>&1) || true
    fi
  } >&2
  exit "$ec"
}
trap 'on_error "$?" "$LINENO" "$BASH_COMMAND"' ERR
trap 'rm -f "$PASS_FILE" 2>/dev/null || true' EXIT

validate_inputs() {
  STAGE="Eingaben prüfen"
  [[ "$MODE" == "install" || "$MODE" == "update" ]] || die "Ungültiger Modus: $MODE"
  [[ "$HOST_PORT" =~ ^[0-9]+$ ]] || die "Ungültiger Port: $HOST_PORT"
  ((HOST_PORT >= 1024 && HOST_PORT <= 65535)) || die "Port außerhalb 1024-65535: $HOST_PORT"
  [[ -f "$COMPOSE_SRC" ]] || die "Compose-Datei fehlt: $COMPOSE_SRC"
  [[ -f "$SERVICE_SRC" ]] || die "Service-Unit fehlt: $SERVICE_SRC"
  if [[ "$MODE" == "install" ]]; then
    [[ -f "$PASS_FILE" ]] || die "Admin-Passwortdatei fehlt: $PASS_FILE"
    [[ -n "$ADMIN_USER" ]] || die "ADMIN_USER ist leer"
  fi
}

prepare_system() {
  STAGE="System vorbereiten"
  export DEBIAN_FRONTEND=noninteractive
  if [[ -w /etc/apt ]]; then
    chmod 0644 /etc/resolv.conf /etc/hosts 2>/dev/null || true
    printf 'APT::Sandbox::User "root";\n' > /etc/apt/apt.conf.d/99transcribee-apt || true
  fi
  if command -v timedatectl >/dev/null 2>&1; then
    timedatectl set-timezone Europe/Berlin >/dev/null 2>&1 || true
  fi
}

install_docker() {
  STAGE="Docker installieren"
  apt-get update -qq
  apt-get install -y -qq ca-certificates curl gnupg

  if command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
    msg_info "Docker + Compose-Plugin sind bereits installiert"
  else
    install -m 0755 -d /etc/apt/keyrings
    curl -fsSL https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc
    chmod a+r /etc/apt/keyrings/docker.asc
    # shellcheck disable=SC1091  # Systemdatei im Container
    . /etc/os-release
    local arch codename
    arch="$(dpkg --print-architecture)"
    codename="${VERSION_CODENAME:-bookworm}"
    printf 'deb [arch=%s signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/debian %s stable\n' \
      "$arch" "$codename" > /etc/apt/sources.list.d/docker.list
    apt-get update -qq
    apt-get install -y -qq docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
    systemctl enable --now docker
    msg_ok "Docker CE + Compose-Plugin installiert"
  fi


  for _ in $(seq 1 30); do
    if docker info >/dev/null 2>&1; then
      return 0
    fi
    sleep 2
  done
  die "Docker-Daemon ist nicht erreichbar."
}

install_files() {
  STAGE="Compose-Dateien installieren"
  install -d -m 0750 "$OPT_DIR"
  install -m 0640 "$COMPOSE_SRC" "${OPT_DIR}/docker-compose.yml"
  install -m 0644 "$SERVICE_SRC" "$UNIT_FILE"
  msg_ok "Compose-Datei und systemd-Unit installiert"
}

create_env() {
  STAGE="Secrets erzeugen"
  if [[ -f "$ENV_FILE" ]]; then
    msg_info ".env existiert bereits – Secrets bleiben unverändert"
    return 0
  fi
  local db_password secret_key old_umask
  db_password="$(openssl rand -hex 16)"
  secret_key="$(openssl rand -hex 32)"
  old_umask="$(umask)"
  umask 077
  {
    printf 'HOST_PORT=%s\n' "$HOST_PORT"
    printf 'POSTGRES_PASSWORD=%s\n' "$db_password"
    printf 'SECRET_KEY=%s\n' "$secret_key"
  } > "$ENV_FILE"
  chmod 600 "$ENV_FILE"
  umask "$old_umask"
  msg_ok ".env erzeugt (Zufalls-Secrets, Rechte 0600)"
}

pull_images() {
  STAGE="Images laden"
  cd "$OPT_DIR"
  docker compose pull
  msg_ok "Images geladen"
}

prepare_mobile_patch() {
  STAGE="Mobile-CSS-Patch vorbereiten"
  cd "$OPT_DIR"
  local backend_image
  backend_image="$(docker compose config --images 2>/dev/null | grep -F 'transcribee:' | head -n1 || true)"
  [[ -n "$backend_image" ]] || die "Backend-Image konnte nicht ermittelt werden (docker compose config --images)."

  if ! docker run --rm --entrypoint cat "$backend_image" /app/backend/public/index.html \
      > "${OPT_DIR}/index.upstream.html" 2>/dev/null || [[ ! -s "${OPT_DIR}/index.upstream.html" ]]; then
    rm -f "${OPT_DIR}/index.upstream.html"
    die "index.html wurde im Backend-Image nicht gefunden (${backend_image}) – Upstream-Layout geändert?"
  fi

  awk -v css="$MOBILE_FIX_CSS" '{ gsub(/<\/head>/, css "</head>"); print }' \
    "${OPT_DIR}/index.upstream.html" > "${OPT_DIR}/index-patched.html"
  rm -f "${OPT_DIR}/index.upstream.html"
  if ! grep -q 'lv-mobile-fix' "${OPT_DIR}/index-patched.html"; then
    rm -f "${OPT_DIR}/index-patched.html"
    die "Mobile-CSS-Patch konnte nicht in index.html injiziert werden."
  fi
  chmod 0644 "${OPT_DIR}/index-patched.html"
  msg_ok "Mobile-CSS-Patch in index.html injiziert (Bind-Mount)"
}

start_stack() {
  STAGE="Stack starten"
  systemctl daemon-reload
  systemctl enable "$SERVICE_NAME" >/dev/null 2>&1
  if systemctl is-active --quiet "$SERVICE_NAME"; then
    (cd "$OPT_DIR" && docker compose up -d --remove-orphans)
  else
    systemctl start "$SERVICE_NAME"
  fi
  msg_ok "Container gestartet"
}

wait_backend() {
  STAGE="Auf Backend warten"
  local id status=""
  for _ in $(seq 1 60); do
    id="$(cd "$OPT_DIR" && docker compose ps -q backend 2>/dev/null | head -n1 || true)"
    if [[ -n "$id" ]]; then
      status="$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "$id" 2>/dev/null || true)"
      if [[ "$status" == "healthy" ]]; then
        msg_ok "Backend ist gesund (healthy)"
        return 0
      fi
    fi
    sleep 3
  done
  (cd "$OPT_DIR" && docker compose ps 2>&1) || true
  die "Backend wurde nicht healthy (letzter Status: ${status:-unbekannt})."
}

create_admin() {
  STAGE="Admin-Benutzer anlegen"
  if [[ "$MODE" != "install" ]]; then
    return 0
  fi
  local password out="" rc=0 had_x=0
  password="$(cat "$PASS_FILE")"
  [[ -n "$password" ]] || die "Admin-Passwort ist leer."
  chmod 600 "$PASS_FILE" 2>/dev/null || true

  # Kein Passwort im Trace (--debug) ausgeben:
  if [[ "$-" == *x* ]]; then had_x=1; fi
  set +x
  out="$(cd "$OPT_DIR" && docker compose exec -T backend transcribee-admin create_user --user "$ADMIN_USER" --password "$password" 2>&1)" || rc=$?
  if [[ "$had_x" == "1" ]]; then set -x; fi
  rm -f "$PASS_FILE"

  if ((rc != 0)); then
    printf '%s\n' "$out" >&2
    die "Admin-Benutzer konnte nicht angelegt werden (Exit $rc)."
  fi

  if grep -q "User created" <<<"$out"; then
    local old_umask
    old_umask="$(umask)"
    umask 077
    {
      printf 'username=%s\n' "$ADMIN_USER"
      printf 'password=%s\n' "$password"
    } > "$CRED_FILE"
    chmod 600 "$CRED_FILE"
    umask "$old_umask"
    msg_ok "Admin-Benutzer '${ADMIN_USER}' angelegt (Zugangsdaten in ${CRED_FILE}, 0600)"
  elif grep -qi "already exists" <<<"$out"; then
    msg_warn "Admin-Benutzer '${ADMIN_USER}' existiert bereits – Passwort bleibt unverändert."
  else
    printf '%s\n' "$out" >&2
    die "Admin-Benutzer konnte nicht angelegt werden."
  fi
}

wait_worker() {
  STAGE="Worker-Verbindung prüfen"
  local count=""
  for _ in $(seq 1 30); do
    count="$(cd "$OPT_DIR" && docker compose exec -T db psql -U transcribee -d transcribee -tAc \
      "SELECT count(*) FROM worker WHERE last_seen IS NOT NULL AND last_seen > now() - interval '60 seconds'" \
      2>/dev/null | tr -d '[:space:]' || true)"
    if [[ "$count" =~ ^[0-9]+$ ]] && ((count >= 1)); then
      msg_ok "Worker ist verbunden (last_seen aktuell)"
      return 0
    fi
    sleep 2
  done
  (cd "$OPT_DIR" && docker compose logs --tail=50 worker 2>&1) || true
  die "Worker hat sich nicht beim Backend gemeldet (last_seen nicht aktuell)."
}

main() {
  validate_inputs
  prepare_system
  install_docker
  install_files
  create_env
  pull_images
  prepare_mobile_patch
  start_stack
  wait_backend
  create_admin
  wait_worker
  rm -rf "$BASE_DIR"
  msg_ok "Transcribee (${MODE}) im Container fertig eingerichtet."
}

main "$@"
