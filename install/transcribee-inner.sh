#!/usr/bin/env bash
# =============================================================================
#  TranscribeeServer – Inner-Installer (läuft als root im LXC)
#
#  Wird vom Host-Installer (install/transcribee.sh) per `pct exec` gestartet.
#  Aufgaben:
#    - Docker CE + Compose-Plugin aus dem offiziellen Docker-Apt-Repo installieren
#    - Korrigierte Compose-Datei + systemd-Unit nach /opt/transcribee bzw.
#      /etc/systemd/system installieren
#    - UI-Patch in die index.html des Backend-Images injizieren: mobiler
#      CSS-Fix, PWA-Meta-Tags, Manifest/Icon-Mounts, Service-Worker-
#      Registrierung und Offline-Banner (kein Fake-Offline)
#    - .env mit Zufalls-Secrets (POSTGRES_PASSWORD, SECRET_KEY) nur beim
#      ersten Lauf erzeugen (bleibt bei Updates erhalten)
#    - Stack starten, auf healthy Backend warten, Admin-Benutzer anlegen
#      (nur Install), Login mit dem Admin-Passwort verifizieren,
#      Worker-Verbindung über worker.last_seen verifizieren
#
#  Umgebung (vom Host gesetzt):
#    MODE=install|update   HOST_PORT=8793   ADMIN_USER=admin
#    COMPOSE_SRC=…         SERVICE_SRC=…
#    /tmp/transcribee-install/admin_pass enthält das Admin-Passwort (nur Install)
# =============================================================================
set -Eeuo pipefail

# pct exec liefert einen minimalen PATH – Standardverzeichnisse sicherstellen
# (bestehende PATH-Einträge zuerst, damit Test-Harness-Mocks gefunden werden).
export PATH="${PATH:+$PATH:}/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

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
PWA_SRC_DIR="${BASE_DIR}/pwa"
ADMIN_CREATED="0"

# UI-Patch (wird in die index.html des Backend-Images injiziert und per
# Bind-Mount über /app/backend/public/index.html gelegt):
#   - Login-/New-Dialog (.w-96 = 384px) bleibt auf schmalen Displays im Viewport
#   - verstecktes Datei-Input auf /new (absolute, w-full) läuft nicht rechts raus
#   - kein horizontales Scrollen/Overscroll der Seite
#   - Offline-Banner deutlich sichtbar (online-only App, keine Fake-Daten)
UI_FIX_CSS='<style id="lv-mobile-fix">
html,body{overflow-x:clip;overscroll-behavior-x:none}
@media (max-width:480px){.w-96{width:24rem!important;max-width:calc(100vw - 16px)!important}}
input[type="file"].absolute{left:0!important;right:0!important;width:100%!important}
:where(button,a,input,select,textarea,[role="button"]):focus-visible{outline:2px solid #2563eb;outline-offset:2px}
select{font-size:16px!important}
@media (max-width:768px){
button,[role="button"]{min-width:40px!important;min-height:40px!important}
input:not([type="hidden"]):not([type="checkbox"]):not([type="radio"]):not([type="file"]),select,textarea{min-height:40px}
}
#lv-offline{position:fixed;top:0;left:0;right:0;z-index:9999;background:#7c2d12;color:#fff;padding:10px 16px;padding-top:calc(10px + env(safe-area-inset-top));font:600 14px/1.4 system-ui,-apple-system,sans-serif;text-align:center;box-shadow:0 2px 10px rgba(0,0,0,.35)}
#lv-offline[hidden]{display:none}
@media (prefers-color-scheme:dark){#lv-offline{background:#9a3412}}
</style>'

PWA_HEAD_TAGS='<meta name="theme-color" content="#171717">
<meta name="description" content="Audio- und Videodateien transkribieren, Sprecher erkennen und Transkripte im Browser bearbeiten.">
<link rel="manifest" href="/manifest.webmanifest">
<link rel="apple-touch-icon" href="/icons/apple-touch-icon-180.png">
<meta name="apple-mobile-web-app-capable" content="yes">
<meta name="apple-mobile-web-app-status-bar-style" content="default">
<meta name="apple-mobile-web-app-title" content="Transcribee">
<meta name="mobile-web-app-capable" content="yes">'

PWA_BODY_TAGS='<div id="lv-offline" role="status" aria-live="polite" hidden>Offline: Keine Verbindung zum Transcribee-Server. Transkription und Bearbeitung brauchen eine Verbindung – bitte Netzwerk prüfen und die Seite neu laden.</div>
<script id="lv-pwa-init">
(function () {
  var banner = document.getElementById("lv-offline");
  function update() { if (banner) { banner.hidden = navigator.onLine; } }
  window.addEventListener("offline", update);
  window.addEventListener("online", update);
  update();
  // Upstream belegt Tab global mit Play/Pause und blockiert die
  // Tastaturnavigation. Im Capture-Modus abfangen, damit Tab wieder Fokus
  // verschiebt (Play/Pause bleibt über Player-Buttons/Enter/Leertaste).
  window.addEventListener("keydown", function (event) {
    if (event.key === "Tab") { event.stopPropagation(); }
  }, true);
  if ("serviceWorker" in navigator) {
    window.addEventListener("load", function () {
      navigator.serviceWorker.register("/sw.js").catch(function () {});
    });
  }
})();
</script>'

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
      (cd "$OPT_DIR" && docker compose logs --tail=40 backend worker db 2>&1) || true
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
  [[ -s "${PWA_SRC_DIR}/manifest.webmanifest" ]] || die "PWA-Manifest fehlt: ${PWA_SRC_DIR}/manifest.webmanifest"
  [[ -s "${PWA_SRC_DIR}/sw.template.js" ]] || die "Service-Worker-Template fehlt: ${PWA_SRC_DIR}/sw.template.js"
  local icon
  for icon in icon-192.png icon-512.png icon-maskable-512.png apple-touch-icon-180.png; do
    [[ -s "${PWA_SRC_DIR}/icons/${icon}" ]] || die "PWA-Icon fehlt: ${icon}"
  done
  if [[ "$MODE" == "install" ]]; then
    [[ -f "$PASS_FILE" ]] || die "Admin-Passwortdatei fehlt: $PASS_FILE"
    [[ -s "$PASS_FILE" ]] || die "Admin-Passwort ist leer."
    [[ -n "$ADMIN_USER" ]] || die "ADMIN_USER ist leer"
  elif [[ -f "$PASS_FILE" ]]; then
    [[ -s "$PASS_FILE" ]] || die "Admin-Passwort ist leer."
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

apt_install_retry() {
  local attempt=1 rc=0
  while (( attempt <= 5 )); do
    if apt-get -o DPkg::Lock::Timeout=60 "$@"; then
      return 0
    else
      rc=$?
    fi
    if (( attempt < 5 )); then
      msg_warn "apt-get $* fehlgeschlagen (Exit $rc) – neuer Versuch in 10 s (${attempt}/5)"
      sleep 10
    fi
    attempt=$((attempt + 1))
  done
  msg_err "apt-get $* endgültig fehlgeschlagen (Exit $rc)"
  return "$rc"
}

install_docker() {
  STAGE="Docker installieren"
  if ! command -v curl >/dev/null 2>&1 \
      || ! command -v jq >/dev/null 2>&1 \
      || ! command -v gpg >/dev/null 2>&1; then
    apt_install_retry update -qq
    apt_install_retry install -y -qq ca-certificates curl gnupg jq
  else
    msg_info "Basis-Werkzeuge (curl, gpg, jq) bereits vorhanden"
  fi

  if command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
    msg_info "Docker + Compose-Plugin sind bereits installiert"
  else
    install -m 0755 -d /etc/apt/keyrings
    curl -fsSL --retry 3 --retry-delay 2 --max-time 60 \
      https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc
    chmod a+r /etc/apt/keyrings/docker.asc
    # shellcheck disable=SC1091  # Systemdatei im Container
    . /etc/os-release
    local arch codename
    arch="$(dpkg --print-architecture)"
    codename="${VERSION_CODENAME:-bookworm}"
    printf 'deb [arch=%s signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/debian %s stable\n' \
      "$arch" "$codename" > /etc/apt/sources.list.d/docker.list
    apt_install_retry update -qq
    apt_install_retry install -y -qq docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
    systemctl enable --now docker
    msg_ok "Docker CE + Compose-Plugin installiert"
  fi

  apt_install_retry check
  local pkg
  for pkg in docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin jq; do
    if ! dpkg -s "$pkg" >/dev/null 2>&1; then
      die "Paket '${pkg}' fehlt nach der Installation (dpkg -s)."
    fi
  done
  apt-get clean

  local attempt
  for attempt in $(seq 1 60); do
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

  # PWA-Dateien in bestehende Pfade schreiben (nicht löschen/neu anlegen):
  # manifest.webmanifest und sw.js sind einzelne Bind-Mounts in den Container;
  # ein Löschen/Ersetzen würde dort den alten Inode stehen lassen. In-place-
  # Schreiben (>) aktualisiert den gemounteten Inode ohne Recreate.
  install -d -m 0755 "${OPT_DIR}/pwa" "${OPT_DIR}/pwa/icons"
  cat "${PWA_SRC_DIR}/manifest.webmanifest" > "${OPT_DIR}/pwa/manifest.webmanifest"
  chmod 0644 "${OPT_DIR}/pwa/manifest.webmanifest"
  local icon
  for icon in icon-192.png icon-512.png icon-maskable-512.png apple-touch-icon-180.png; do
    cat "${PWA_SRC_DIR}/icons/${icon}" > "${OPT_DIR}/pwa/icons/${icon}"
    chmod 0644 "${OPT_DIR}/pwa/icons/${icon}"
  done
  msg_ok "Compose-Datei, systemd-Unit und PWA-Dateien installiert"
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
  docker compose pull --quiet
  msg_ok "Images geladen"
}

prepare_ui_patch() {
  STAGE="UI-Patch und PWA vorbereiten"
  cd "$OPT_DIR"
  local backend_image refs=""
  refs="$(docker compose config --images 2>/dev/null || true)"
  backend_image="$(printf '%s\n' "$refs" | awk '/transcribee:/ { print; exit }')"
  [[ -n "$backend_image" ]] || die "Backend-Image konnte nicht ermittelt werden (docker compose config --images)."

  if ! docker run --rm --entrypoint cat "$backend_image" /app/backend/public/index.html \
      > "${OPT_DIR}/index.upstream.html" 2>/dev/null || [[ ! -s "${OPT_DIR}/index.upstream.html" ]]; then
    rm -f "${OPT_DIR}/index.upstream.html"
    die "index.html wurde im Backend-Image nicht gefunden (${backend_image}) – Upstream-Layout geändert?"
  fi

  local work="${BASE_DIR}/patch"
  mkdir -p "$work"
  {
    printf '%s\n' "$UI_FIX_CSS"
    printf '%s\n' "$PWA_HEAD_TAGS"
  } > "${work}/head.html"
  printf '%s\n' "$PWA_BODY_TAGS" > "${work}/body.html"

  awk -v headfile="${work}/head.html" -v bodyfile="${work}/body.html" '
    function emit(file, line) {
      while ((getline line < file) > 0) print line
      close(file)
    }
    {
      gsub(/<meta name="viewport" content="[^"]*"[^>]*>/, "<meta name=\"viewport\" content=\"width=device-width, initial-scale=1, viewport-fit=cover\" />")
      if ($0 ~ /<\/head>/) emit(headfile)
      if ($0 ~ /<\/body>/) emit(bodyfile)
      print
    }' "${OPT_DIR}/index.upstream.html" > "${OPT_DIR}/index-patched.html"
  rm -f "${OPT_DIR}/index.upstream.html"
  rm -rf "$work"

  local marker
  for marker in lv-mobile-fix viewport-fit=cover manifest.webmanifest lv-offline serviceWorker; do
    if ! grep -qF -- "$marker" "${OPT_DIR}/index-patched.html"; then
      rm -f "${OPT_DIR}/index-patched.html"
      die "UI-Patch unvollständig (Marker '${marker}' fehlt in index.html) – Upstream-Layout geändert?"
    fi
  done
  chmod 0644 "${OPT_DIR}/index-patched.html"

  local version=""
  version="$(cat "${OPT_DIR}/index-patched.html" "${PWA_SRC_DIR}/sw.template.js" | sha256sum | cut -c1-12)"
  [[ -n "$version" ]] || die "Cache-Version für den Service Worker konnte nicht berechnet werden."
  sed "s/__CACHE_VERSION__/${version}/g" "${PWA_SRC_DIR}/sw.template.js" > "${OPT_DIR}/pwa/sw.js"
  chmod 0644 "${OPT_DIR}/pwa/sw.js"
  if grep -qF '__CACHE_VERSION__' "${OPT_DIR}/pwa/sw.js" \
      || ! grep -qF "transcribee-shell-${version}" "${OPT_DIR}/pwa/sw.js"; then
    rm -f "${OPT_DIR}/pwa/sw.js"
    die "Service-Worker-Datei konnte nicht aus dem Template erzeugt werden."
  fi

  local pwa_file
  for pwa_file in \
    pwa/manifest.webmanifest pwa/sw.js \
    pwa/icons/icon-192.png pwa/icons/icon-512.png \
    pwa/icons/icon-maskable-512.png pwa/icons/apple-touch-icon-180.png; do
    [[ -s "${OPT_DIR}/${pwa_file}" ]] || die "PWA-Datei fehlt nach Installation: ${pwa_file}"
  done
  msg_ok "UI-Patch in index.html injiziert + PWA-Dateien erzeugt (Cache ${version})"
}

start_stack() {
  STAGE="Stack starten"
  systemctl daemon-reload
  systemctl enable "$SERVICE_NAME" >/dev/null 2>&1
  local attempt=1
  while (( attempt <= 3 )); do
    if systemctl is-active --quiet "$SERVICE_NAME"; then
      if [[ "$MODE" == "update" ]]; then
        if (cd "$OPT_DIR" && docker compose up -d --remove-orphans --force-recreate backend worker); then
          msg_ok "Container gestartet (Update: backend/worker neu erstellt, Bind-Mounts frisch)"
          return 0
        fi
      elif (cd "$OPT_DIR" && docker compose up -d --remove-orphans); then
        msg_ok "Container gestartet"
        return 0
      fi
    else
      if systemctl start "$SERVICE_NAME"; then
        if [[ "$MODE" == "update" ]]; then
          if (cd "$OPT_DIR" && docker compose up -d --remove-orphans --force-recreate backend worker); then
            msg_ok "Container gestartet (Update: backend/worker neu erstellt, Bind-Mounts frisch)"
            return 0
          fi
        else
          msg_ok "Container gestartet"
          return 0
        fi
      fi
    fi
    if (( attempt < 3 )); then
      msg_warn "Stack-Start fehlgeschlagen – neuer Versuch in 15 s (${attempt}/3)"
      sleep 15
    fi
    attempt=$((attempt + 1))
  done
  die "Stack konnte nach 3 Versuchen nicht gestartet werden (systemctl/docker compose)."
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

verify_web_assets() {
  STAGE="Web-UI/PWA prüfen"
  local base="http://localhost:${HOST_PORT}"
  local root_hdr="" manifest_hdr="" sw_hdr="" icon_hdr=""
  root_hdr="$(curl -sS --max-time 15 -o /dev/null -w '%{http_code} %{content_type}' "$base/" 2>/dev/null || true)"
  manifest_hdr="$(curl -sS --max-time 15 -o /dev/null -w '%{http_code} %{content_type}' "$base/manifest.webmanifest" 2>/dev/null || true)"
  sw_hdr="$(curl -sS --max-time 15 -o /dev/null -w '%{http_code} %{content_type}' "$base/sw.js" 2>/dev/null || true)"
  icon_hdr="$(curl -sS --max-time 15 -o /dev/null -w '%{http_code} %{content_type}' "$base/icons/icon-192.png" 2>/dev/null || true)"
  if [[ "$root_hdr" == 200*text/html* \
        && "$manifest_hdr" == 200*manifest* \
        && "$sw_hdr" == 200*javascript* \
        && "$icon_hdr" == 200*image/png* ]]; then
    msg_ok "Web-UI/PWA-Inhalte geprüft (HTML, Manifest, Service Worker, Icons)"
  else
    die "Web-UI/PWA-Prüfung fehlgeschlagen: / ${root_hdr:-?}, manifest ${manifest_hdr:-?}, sw.js ${sw_hdr:-?}, icon ${icon_hdr:-?}"
  fi
}

create_admin() {
  STAGE="Admin-Benutzer anlegen"
  if [[ ! -f "$PASS_FILE" ]]; then
    return 0
  fi
  local password out="" rc=0 had_x=0
  chmod 600 "$PASS_FILE" 2>/dev/null || true
  password="$(cat "$PASS_FILE")"
  [[ -n "$password" ]] || die "Admin-Passwort ist leer."
  if [[ "$password" == *$'\n'* || "$password" == *$'\r'* ]]; then
    die "Admin-Passwort enthält unerwartete Zeilenumbrüche."
  fi

  # Passwort per stdin an die Container-Shell übergeben – nicht als Argument
  # des docker-compose-Clients (sonst in der Prozessliste sichtbar) und nicht
  # im Trace (--debug).
  if [[ "$-" == *x* ]]; then had_x=1; fi
  set +x
  out="$(cd "$OPT_DIR" && printf '%s\n' "$password" | \
    docker compose exec -T backend sh -c \
      'pw=$(cat); exec transcribee-admin create_user --user "$1" --password "$pw"' \
      _ "$ADMIN_USER" 2>&1)" || rc=$?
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
    ADMIN_CREATED="1"
    msg_ok "Admin-Benutzer '${ADMIN_USER}' angelegt (Zugangsdaten in ${CRED_FILE}, 0600)"
  elif grep -qi "already exists" <<<"$out"; then
    msg_warn "Admin-Benutzer '${ADMIN_USER}' existiert bereits – Passwort bleibt unverändert."
    msg_warn "Login-Prüfung übersprungen, da kein neuer Benutzer angelegt wurde."
  else
    printf '%s\n' "$out" >&2
    die "Admin-Benutzer konnte nicht angelegt werden."
  fi
}

verify_login() {
  STAGE="Login verifizieren"
  if [[ "${ADMIN_CREATED:-0}" != "1" ]]; then
    return 0
  fi
  if [[ ! -f "$CRED_FILE" ]]; then
    msg_warn "Keine neuen Admin-Zugangsdaten vorhanden – Login-Prüfung übersprungen."
    return 0
  fi

  local password="" login_json="" token="" me_json="" me_user="" had_x=0
  if [[ "$-" == *x* ]]; then had_x=1; fi
  set +x
  password="$(sed -n 's/^password=//p' "$CRED_FILE")"
  login_json="$(printf '%s' "$password" | jq -Rs --arg u "$ADMIN_USER" '{username:$u,password:.}' \
    | curl -sS --max-time 15 -H 'Content-Type: application/json' --data-binary @- \
      "http://localhost:${HOST_PORT}/api/v1/users/login/" 2>/dev/null || true)"
  token="$(printf '%s' "$login_json" | jq -r '.token // empty' 2>/dev/null || true)"
  if [[ -z "$token" ]]; then
    if [[ "$had_x" == "1" ]]; then set -x; fi
    die "Login-Verifikation fehlgeschlagen: POST /api/v1/users/login/ lieferte kein Token."
  fi

  me_json="$(printf 'header = "Authorization: Token %s"\n' "$token" \
    | curl -sS --max-time 15 -K - "http://localhost:${HOST_PORT}/api/v1/users/me/" 2>/dev/null || true)"
  me_user="$(printf '%s' "$me_json" | jq -r '.username // empty' 2>/dev/null || true)"
  if [[ "$me_user" != "$ADMIN_USER" ]]; then
    if [[ "$had_x" == "1" ]]; then set -x; fi
    die "Login-Verifikation fehlgeschlagen: /api/v1/users/me/ lieferte '${me_user:-leer}' statt '${ADMIN_USER}'."
  fi

  printf 'header = "Authorization: Token %s"\n' "$token" \
    | curl -sS --max-time 10 -X POST -o /dev/null -K - \
      "http://localhost:${HOST_PORT}/api/v1/users/logout/" >/dev/null 2>&1 || true
  if [[ "$had_x" == "1" ]]; then set -x; fi
  msg_ok "Login mit Admin-Benutzer '${ADMIN_USER}' verifiziert"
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
  prepare_ui_patch
  start_stack
  wait_backend
  verify_web_assets
  create_admin
  verify_login
  wait_worker
  rm -rf "$BASE_DIR"
  msg_ok "Transcribee (${MODE}) im Container fertig eingerichtet."
}

main "$@"
