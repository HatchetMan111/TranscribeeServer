#!/usr/bin/env bash
# =============================================================================
#  🧪 TranscribeeServer – Mock-Harness
#
#  Testet install/transcribee.sh + install/transcribee-inner.sh End-to-End
#  gegen eine gemockte Proxmox-/Docker-Umgebung:
#    - `unshare -rm` + `setpriv` mappt den Harness-User auf root (EUID-Check)
#    - pct/pvesh/pvesm/pveam/curl/systemctl/apt-get/docker sind Mocks
#    - pct push schreibt Dateien in einen Mock-Root ($MK/mockroot) und
#      schreibt absolute Pfade im Inner-Script auf den Mock-Root um
#    - pct exec führt das (umgeschriebene) Inner-Script ECHT aus – mit
#      Fake-Binaries für apt-get, docker, systemctl, curl, ip, dpkg-Umgebung
#    - Docker-/apt-/systemctl-Aufrufe landen in Logs und werden geprüft
#
#  Usage: bash harness/run.sh [-v]   (Exit 0 = alle Cases grün)
# =============================================================================
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(dirname "$HERE")"
SCRIPT="$ROOT/install/transcribee.sh"
[[ -f "$SCRIPT" ]] || { echo "✘ Installer nicht gefunden: $SCRIPT"; exit 1; }
command -v unshare >/dev/null 2>&1 || { echo "✘ unshare fehlt (util-linux)"; exit 1; }

MK="$(mktemp -d /tmp/tr-harness.XXXXXX)"
KEEP="${HARNESS_KEEP:-0}"
cleanup() {
  if [[ "$KEEP" == "1" ]]; then echo "(Behalten: $MK)"; else rm -rf "$MK"; fi
}
trap cleanup EXIT

HS="$MK/state"
HOSTBIN="$MK/bin-host"
INNERBIN="$MK/bin-inner"
MKROOT="$MK/mockroot"
CASES="$MK/cases"
mkdir -p "$HS" "$HOSTBIN" "$INNERBIN" "$CASES" "$MKROOT" "$MK/tmp"

CT_IP="10.120.5.42"
NEXT_ID="150"
echo "$CT_IP" > "$HS/ct_ip"
echo "$NEXT_ID" > "$HS/nextid"
echo "$ROOT" > "$HS/repo_root"

PASSED=0; FAILED=0; CUR_NAME=""; CUR_DIR=""; N=0
pass() { PASSED=$((PASSED + 1)); echo "  ✔ $CUR_NAME – $1"; }
fail() { FAILED=$((FAILED + 1)); echo "  ✘ $CUR_NAME – $1"; [[ -n "${2:-}" ]] && echo "      ↳ $2"; }
t() {
  N=$((N + 1)); CUR_NAME="$1"
  CUR_DIR="$(mktemp -d "$CASES/case.$(printf %02d "$N").XXXXXX")"
  KEEP_CASE="${HARNESS_CASE:-0}"
  if [[ "$KEEP_CASE" != "0" && "$KEEP_CASE" != "$N" ]]; then SKIP_CASE=1; else SKIP_CASE=0; fi
}
assert_exit() {
  [[ "${SKIP_CASE:-0}" == "1" ]] && return 0
  local want="$1" got="$2"
  if [[ "$got" == "$want" ]]; then pass "exit=$got"; else fail "exit=$got, erwartet $want"; fi
}
assert_nonzero() {
  [[ "${SKIP_CASE:-0}" == "1" ]] && return 0
  if [[ "${2:-0}" != "0" ]]; then pass "exit=$2 (nonzero)"; else fail "exit=0, erwartet nonzero"; fi
}
assert_out() {
  [[ "${SKIP_CASE:-0}" == "1" ]] && return 0
  if /bin/grep -qF -- "$1" "$CUR_DIR/out.log" 2>/dev/null; then pass "Ausgabe enthält: $1"
  else fail "Ausgabe enthält NICHT: $1"; fi
}
assert_no_out() {
  [[ "${SKIP_CASE:-0}" == "1" ]] && return 0
  if /bin/grep -qF -- "$1" "$CUR_DIR/out.log" 2>/dev/null; then fail "Ausgabe enthält (sollte nicht): $1"
  else pass "Ausgabe enthält nicht: $1"; fi
}
assert_calls() {
  [[ "${SKIP_CASE:-0}" == "1" ]] && return 0
  local want="$1" needle="$2" got
  got=$(/bin/grep -cF -- "$needle" "$HS/calls.log" 2>/dev/null || true)
  if [[ "$got" -ge "$want" ]]; then pass "Calls ≥$want: $needle (ist $got)"
  else fail "Calls <$want: $needle (ist $got)"; fi
}
assert_no_calls() {
  [[ "${SKIP_CASE:-0}" == "1" ]] && return 0
  local got
  got=$(/bin/grep -cF -- "$1" "$HS/calls.log" 2>/dev/null || true)
  if [[ "$got" -eq 0 ]]; then pass "keine Calls: $1"; else fail "Calls (sollten nicht): $1 ($got)"; fi
}
assert_docker() {
  [[ "${SKIP_CASE:-0}" == "1" ]] && return 0
  local want="$1" needle="$2" got
  got=$(/bin/grep -cF -- "$needle" "$HS/docker_calls.log" 2>/dev/null || true)
  if [[ "$got" -ge "$want" ]]; then pass "Docker-Calls ≥$want: $needle (ist $got)"
  else fail "Docker-Calls <$want: $needle (ist $got)"; fi
}
assert_no_docker() {
  [[ "${SKIP_CASE:-0}" == "1" ]] && return 0
  local got
  got=$(/bin/grep -cF -- "$1" "$HS/docker_calls.log" 2>/dev/null || true)
  if [[ "$got" -eq 0 ]]; then pass "keine Docker-Calls: $1"; else fail "Docker-Calls (sollten nicht): $1 ($got)"; fi
}
assert_file() {
  [[ "${SKIP_CASE:-0}" == "1" ]] && return 0
  if [[ -f "$1" ]]; then pass "Datei: ${1#"$MKROOT"}"; else fail "Datei fehlt: ${1#"$MKROOT"}"; fi
}
assert_no_file() {
  [[ "${SKIP_CASE:-0}" == "1" ]] && return 0
  if [[ -f "$1" ]]; then fail "Datei existiert (sollte nicht): ${1#"$MKROOT"}"; else pass "Datei fehlt (korrekt): ${1#"$MKROOT"}"; fi
}
assert_fcontains() {
  [[ "${SKIP_CASE:-0}" == "1" ]] && return 0
  if [[ -f "$1" ]] && /bin/grep -qF -- "$2" "$1"; then pass "${1#"$MKROOT"} enthält: $2"
  else fail "${1#"$MKROOT"} enthält NICHT: $2"; fi
}
assert_not_fcontains() {
  [[ "${SKIP_CASE:-0}" == "1" ]] && return 0
  if [[ -f "$1" ]] && /bin/grep -qF -- "$2" "$1"; then fail "${1#"$MKROOT"} enthält (sollte nicht): $2"
  else pass "${1#"$MKROOT"} enthält nicht: $2"; fi
}
assert_perm() {
  [[ "${SKIP_CASE:-0}" == "1" ]] && return 0
  local got
  got="$(stat -c '%a' "$1" 2>/dev/null || echo '?')"
  if [[ "$got" == "$2" ]]; then pass "Rechte $got: ${1#"$MKROOT"}"; else fail "Rechte $got statt $2: ${1#"$MKROOT"}"; fi
}
assert_log_no() {
  [[ "${SKIP_CASE:-0}" == "1" ]] && return 0
  if /bin/grep -qF -- "$1" "$CUR_DIR/installer.log" 2>/dev/null; then
    fail "installer.log enthält (sollte nicht): $1"
  else
    pass "installer.log enthält nicht: $1"
  fi
}

reset_state() {
  : > "$HS/ct_list"; : > "$HS/calls.log"; : > "$HS/docker_calls.log"
  : > "$HS/systemctl_calls.log"; : > "$HS/apt_calls.log"
  rm -f "$HS"/ct_*.status "$HS"/ct_*.hostname "$HS"/ct_*.rootfs "$HS"/ct_*.template \
        "$HS"/ct_*.cores "$HS"/ct_*.memory "$HS"/ct_*.swap "$HS"/ct_*.onboot "$HS"/ct_*.dhcp \
        "$HS"/transcribee_active "$HS"/installed "$HS"/docker_installed \
        "$HS"/worker_missing "$HS"/backend_unhealthy "$HS"/admin_exists \
        "$HS"/create_fail "$HS"/http_fail "$HS"/http_code "$HS"/reboot_broken \
        "$HS"/docker_gpg_fail "$HS"/pveam_download_fail "$HS"/pvesm_custom \
        "$HS"/chpasswd_ok "$HS"/login_fail "$HS"/login_user "$HS"/onboot_ignored \
        "$HS"/apt_fail_once "$HS"/vm_list "$HS"/systemctl_fail_once
  echo "$CT_IP" > "$HS/ct_ip"
  echo "$NEXT_ID" > "$HS/nextid"
  rm -rf "${MKROOT:?}"/*
  mkdir -p "$MKROOT/opt" "$MKROOT/etc/apt/sources.list.d" "$MKROOT/etc/apt/keyrings" \
           "$MKROOT/etc/apt/apt.conf.d" "$MKROOT/etc/systemd/system" "$MKROOT/var/log" \
           "$MKROOT/tmp" "$MKROOT/root" "$MKROOT/usr/bin"
  printf 'ID=debian\nVERSION_CODENAME=bookworm\n' > "$MKROOT/etc/os-release"
  printf 'nameserver 1.1.1.1\n' > "$MKROOT/etc/resolv.conf"
  : > "$MKROOT/etc/hosts"
  cat > "$HS/pvesm_out" <<'EOF'
Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %
local             dir     active        71126168        47562440        19904976   66.87%
local-lvm     lvmthin     active       165195776       121518012        43677763   73.56%
EOF
  rm -f "$HS/pvesm_custom"
  printf 'local:vztmpl/debian-12-standard_12.12-1_amd64.tar.zst  118.00MB\n' > "$HS/templates_local"
  rm -f "$HS"/templates_*
  printf 'local:vztmpl/debian-12-standard_12.12-1_amd64.tar.zst  118.00MB\n' > "$HS/templates_local"
}

# ── Echte Binaries per Symlink ──────────────────────────────────────────────
realbin() {
  local p b="$1"
  p="$(env -i /bin/sh -c "command -v $b" 2>/dev/null || true)"
  if [[ -z "$p" || "$p" != /* ]]; then
    for p in "/usr/bin/$b" "/bin/$b" "/usr/sbin/$b" "/sbin/$b"; do
      [[ -x "$p" ]] && break
      p=""
    done
  fi
  [[ -n "$p" ]] || { echo "✘ real binary fehlt: $b" >&2; exit 1; }
  printf '%s\n' "$p"
}
link_real() {
  local dest="$1"; shift
  local b
  for b in "$@"; do
    [[ -x "$(command -v "$b" 2>/dev/null || true)" ]] || continue
    ln -sf "$(realbin "$b")" "$dest/$b"
  done
}
link_real "$HOSTBIN" bash sh env awk sed grep cut head tail tr od mktemp tee openssl \
  seq cat mv cp rm mkdir chmod dirname basename sort uniq readlink date printf ls touch \
  stat id hostname tar sleep wc timeout dpkg uname
link_real "$INNERBIN" bash sh env awk sed grep cut head tail tr od seq cat mv cp rm \
  mkdir chmod dirname basename sort uniq printf ls touch readlink stat uname tee openssl \
  wc ln base64 tar sleep install dpkg mktemp id jq sha256sum

# ── Mock-Binaries ───────────────────────────────────────────────────────────
cat > "$MK/mock-sleep" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF

cat > "$MK/mock-curl" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
out=""; write=""; url="" method="GET"; data=""; data_stdin=0; config_stdin=0
args=("$@"); i=0
while ((i < ${#args[@]})); do
  a="${args[$i]}"
  case "$a" in
    -o|--output) i=$((i + 1)); out="${args[$i]:-}" ;;
    -w|--write-out) i=$((i + 1)); write="${args[$i]:-}" ;;
    -X|--request) i=$((i + 1)); method="${args[$i]:-}" ;;
    -H|--header) i=$((i + 1)) ;;
    -d|--data) i=$((i + 1)); data="${args[$i]:-}" ;;
    --data-binary)
      i=$((i + 1))
      if [[ "${args[$i]:-}" == "@-" ]]; then data_stdin=1; else data="${args[$i]:-}"; fi ;;
    -K|--config)
      i=$((i + 1))
      if [[ "${args[$i]:-}" == "-" ]]; then config_stdin=1; fi ;;
    --max-time|--connect-timeout|--retry|--retry-delay) i=$((i + 1)) ;;
    http://*|https://*) url="$a" ;;
  esac
  i=$((i + 1))
done
if (( data_stdin )); then data="$(cat)"; fi
if (( config_stdin )); then cat >/dev/null; fi
echo "curl $*" >> "$HS/calls.log"
case "$url" in
  *"/api/v1/users/login/"*)
    if [[ -f "$HS/login_fail" ]]; then printf '{"detail":"Forbidden"}\n'; exit 0; fi
    user="$(printf '%s' "$data" | sed -n 's/.*"username"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | /bin/cat)"
    user="${user%%$'\n'*}"
    printf '%s' "${user:-admin}" > "$HS/login_user"
    printf '{"token":"mock-token"}\n'
    exit 0 ;;
  *"/api/v1/users/me/"*)
    printf '{"username":"%s"}\n' "$(/bin/cat "$HS/login_user" 2>/dev/null || echo admin)"
    exit 0 ;;
  *"/api/v1/users/logout/"*)
    printf '{}\n'; exit 0 ;;
  *"/api/v1/config/"*)
    if [[ -f "$HS/http_fail" ]]; then echo "curl: (7) mock connection refused" >&2; exit 7; fi
    code="$(/bin/cat "$HS/http_code" 2>/dev/null || echo 200)"
    if [[ -n "$out" && "$out" != "/dev/null" ]]; then printf '{}\n' > "$out"; fi
    if [[ -n "$write" && "$write" == *http_code* ]]; then printf '%s' "$code"; fi
    exit 0 ;;
  *"download.docker.com"*)
    if [[ -f "$HS/docker_gpg_fail" ]]; then echo "curl: (22) mock gpg fail" >&2; exit 22; fi
    if [[ -n "$out" && "$out" != "/dev/null" ]]; then printf 'MOCK-GPG-KEY' > "$out"; fi
    exit 0 ;;
  *"raw.githubusercontent.com"*)
    root="$(/bin/cat "$HS/repo_root")"
    path="${url#*/main/}"
    path="${path%%\?*}"
    src="${root}/${path}"
    if [[ ! -f "$src" ]]; then echo "curl: (22) mock raw nicht gefunden: $url" >&2; exit 22; fi
    if [[ -n "$out" && "$out" != "/dev/null" ]]; then cp "$src" "$out"; else cat "$src"; fi
    exit 0 ;;
esac
ct="text/html; charset=utf-8"
case "$url" in
  */manifest.webmanifest*) ct="application/manifest+json" ;;
  */sw.js*) ct="text/javascript" ;;
  */icons/*) ct="image/png" ;;
esac
code="$(/bin/cat "$HS/http_code" 2>/dev/null || echo 200)"
if [[ -n "$write" && "$write" == *http_code* && "$write" == *content_type* ]]; then
  printf '%s %s' "$code" "$ct"
elif [[ -n "$write" && "$write" == *http_code* ]]; then
  printf '%s' "$code"
elif [[ -n "$write" && "$write" == *content_type* ]]; then
  printf '%s' "$ct"
fi
if [[ -n "$out" && "$out" != "/dev/null" ]]; then printf '<!DOCTYPE html><html><head></head><body></body></html>\n' > "$out"; fi
exit 0
EOF

cat > "$MK/mock-pvesh" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "pvesh $*" >> "$HS/calls.log"
if [[ "$*" == *"/cluster/nextid"* ]]; then
  /bin/cat "$HS/nextid" 2>/dev/null || echo 150
fi
exit 0
EOF

cat > "$MK/mock-pvesm" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "pvesm $*" >> "$HS/calls.log"
if [[ -f "$HS/pvesm_custom" ]]; then
  /bin/cat "$HS/pvesm_custom"
else
  /bin/cat "$HS/pvesm_out" 2>/dev/null || true
fi
exit 0
EOF

cat > "$MK/mock-pveam" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "pveam $*" >> "$HS/calls.log"
cmd="${1:-}"; shift || true
case "$cmd" in
  update) exit 0 ;;
  available)
    printf 'system debian-12-standard_12.10-1_amd64.tar.zst\n'
    printf 'system debian-12-standard_12.12-1_amd64.tar.zst\n'
    printf 'system debian-12-standard_12.12-1_arm64.tar.zst\n'
    printf 'system debian-13-standard_13.6-1_amd64.tar.zst\n' ;;
  list)
    store="${1:-local}"
    /bin/cat "$HS/templates_${store}" 2>/dev/null || true ;;
  download)
    store="${1:-local}"; tpl="${2:-}"
    if [[ -f "$HS/pveam_download_fail" ]]; then echo "mock: download fehlgeschlagen" >&2; exit 1; fi
    printf '%s:vztmpl/%s  118.00MB\n' "$store" "$tpl" >> "$HS/templates_${store}" ;;
esac
exit 0
EOF

cat > "$MK/mock-pct" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?HARNESS_STATE fehlt}"
MKROOT="${MKROOT:?MKROOT fehlt}"
MK="$(dirname "$HS")"
INNERBIN="${HARNESS_MK:-$MK}/bin-inner"
echo "pct $*" >> "$HS/calls.log"

rewrite_str() {
  local s="$1"
  s="${s//\/opt\/transcribee/$MKROOT/opt/transcribee}"
  s="${s//\/tmp\/transcribee-install/$MKROOT/tmp/transcribee-install}"
  s="${s//\/root\//$MKROOT/root/}"
  s="${s//\/etc\//$MKROOT/etc/}"
  s="${s//\/var\/log/$MKROOT/var/log}"
  printf '%s' "$s"
}
rewrite_file() {
  /bin/sed \
    -e "s|/opt/transcribee|$MKROOT/opt/transcribee|g" \
    -e "s|/tmp/transcribee-install|$MKROOT/tmp/transcribee-install|g" \
    -e "s|/root/|$MKROOT/root/|g" \
    -e "s|/etc/|$MKROOT/etc/|g" \
    -e "s|/var/log|$MKROOT/var/log|g" "$1"
}

cmd="${1:-}"; shift || true
case "$cmd" in
  list)
    printf 'VMID       Status     Lock Name\n'
    /bin/cat "$HS/ct_list" 2>/dev/null || true ;;
  status)
    id="${1:-}"; f="$HS/ct_${id}.status"
    [[ -f "$f" ]] || exit 2
    echo "status: $(/bin/cat "$f")" ;;
  config)
    id="${1:-}"; f="$HS/ct_${id}.status"
    [[ -f "$f" ]] || exit 2
    raw="$(/bin/cat "$HS/ct_${id}.rootfs" 2>/dev/null || echo "local:12")"
    storage="${raw%%:*}"
    size="${raw##*:}"
    size="${size%G}"
    [[ "$size" =~ ^[0-9]+$ ]] || size=12
    [[ -n "$storage" ]] || storage=local
    echo "hostname: $(/bin/cat "$HS/ct_${id}.hostname" 2>/dev/null || echo "ct-$id")"
    echo "cores: $(/bin/cat "$HS/ct_${id}.cores" 2>/dev/null || echo 1)"
    echo "memory: $(/bin/cat "$HS/ct_${id}.memory" 2>/dev/null || echo 512)"
    echo "swap: $(/bin/cat "$HS/ct_${id}.swap" 2>/dev/null || echo 512)"
    echo "onboot: $(/bin/cat "$HS/ct_${id}.onboot" 2>/dev/null || echo 0)"
    echo "unprivileged: 1"
    echo "rootfs: ${storage}:vm-${id}-disk-0,size=${size}G"
    echo "net0: name=eth0,bridge=vmbr0,ip=dhcp"
    echo "features: nesting=1,keyctl=1" ;;
  set)
    id="${1:-}"; shift || true
    onboot=""
    while (( $# )); do
      case "$1" in
        --onboot) onboot="${2:-}"; shift 2 ;;
        --*) shift; (( $# )) && shift || true ;;
        *) shift ;;
      esac
    done
    [[ -f "$HS/ct_${id}.status" ]] || exit 2
    if [[ -n "$onboot" && ! -f "$HS/onboot_ignored" ]]; then
      echo "$onboot" > "$HS/ct_${id}.onboot"
    fi
    exit 0 ;;
  create)
    id="${1:-}"; shift || true
    tmpl="${1:-}"; shift || true
    if [[ -f "$HS/create_fail" ]]; then echo "mock: create fehlgeschlagen" >&2; exit 255; fi
    tmpl_base="$(basename "$tmpl")"
    if ! /bin/grep -qF "$tmpl_base" "$HS/templates_${TEMPLATE_STORE:-local}" 2>/dev/null; then
      echo "mock: Template $tmpl nicht vorhanden" >&2; exit 2
    fi
    hostname=""; rootfs=""; net=""; cores=""; memory=""; swap=""
    while (( $# )); do
      case "$1" in
        --hostname) hostname="${2:-}"; shift 2 ;;
        --rootfs) rootfs="${2:-}"; shift 2 ;;
        --net0) net="${2:-}"; shift 2 ;;
        --cores) cores="${2:-}"; shift 2 ;;
        --memory) memory="${2:-}"; shift 2 ;;
        --swap) swap="${2:-}"; shift 2 ;;
        --onboot) shift 2 ;; # PVE 9: --onboot bei create ignorieren (kommt per pct set)
        --password) echo "mock: pct create --password darf nicht verwendet werden" >&2; exit 99 ;;
        --*) shift; (( $# )) && shift || true ;;
        *) shift ;;
      esac
    done
    echo "$hostname" > "$HS/ct_${id}.hostname"
    echo "$rootfs" > "$HS/ct_${id}.rootfs"
    echo "${cores:-4}" > "$HS/ct_${id}.cores"
    echo "${memory:-4096}" > "$HS/ct_${id}.memory"
    echo "${swap:-2048}" > "$HS/ct_${id}.swap"
    echo "$tmpl" > "$HS/ct_${id}.template"
    echo "running" > "$HS/ct_${id}.status"
    /bin/grep -qE "^${id} " "$HS/ct_list" 2>/dev/null || echo "$id running $hostname" >> "$HS/ct_list"
    /bin/grep -q 'ip=dhcp' <<< "$net" && touch "$HS/ct_${id}.dhcp" ;;
  start)
    id="${1:-}"; [[ -f "$HS/ct_${id}.status" ]] || exit 2
    echo "running" > "$HS/ct_${id}.status"
    if [[ -f "$HS/installed" ]]; then touch "$HS/transcribee_active"; fi
    /bin/sed -i "s|^${id} .*|${id} running $(/bin/cat "$HS/ct_${id}.hostname")|" "$HS/ct_list" ;;
  stop)
    id="${1:-}"; [[ -f "$HS/ct_${id}.status" ]] || exit 2
    echo "stopped" > "$HS/ct_${id}.status"
    rm -f "$HS/transcribee_active"
    /bin/sed -i "s|^${id} .*|${id} stopped $(/bin/cat "$HS/ct_${id}.hostname")|" "$HS/ct_list" ;;
  reboot)
    id="${1:-}"; [[ -f "$HS/ct_${id}.status" ]] || exit 2
    rm -f "$HS/transcribee_active"
    if [[ -f "$HS/installed" && ! -f "$HS/reboot_broken" ]]; then touch "$HS/transcribee_active"; fi
    echo "running" > "$HS/ct_${id}.status" ;;
  destroy)
    id="${1:-}"
    /bin/sed -i "/^${id} /d" "$HS/ct_list"
    rm -f "$HS"/ct_"${id}".status "$HS"/ct_"${id}".hostname "$HS"/ct_"${id}".rootfs \
          "$HS"/ct_"${id}".template "$HS"/ct_"${id}".dhcp "$HS"/ct_"${id}".cores \
          "$HS"/ct_"${id}".memory "$HS"/ct_"${id}".swap "$HS"/ct_"${id}".onboot \
          "$HS/transcribee_active" "$HS/installed" ;;
  push)
    id="${1:-}"; src="${2:-}"; dest="${3:-}"
    dest="$(rewrite_str "$dest")"
    /bin/mkdir -p "$(/usr/bin/dirname "$dest")"
    case "$(basename "$dest")" in
      *.sh|*.yml|*.service) rewrite_file "$src" > "$dest" ;;
      *) cp "$src" "$dest" ;;
    esac ;;
  exec)
    id="${1:-}"; shift || true
    [[ "${1:-}" == "--" ]] && shift
    if [[ ! -f "$HS/ct_${id}.status" || "$(/bin/cat "$HS/ct_${id}.status" 2>/dev/null)" != "running" ]]; then
      echo "mock: CT $id läuft nicht" >&2; exit 255
    fi
    envs=(); cmdarr=("$@")
    if [[ "${cmdarr[0]:-}" == "env" ]]; then
      cmdarr=("${cmdarr[@]:1}")
      while (( ${#cmdarr[@]} > 0 )) && [[ "${cmdarr[0]}" == *=* ]]; do
        envs+=("${cmdarr[0]}")
        cmdarr=("${cmdarr[@]:1}")
      done
    fi
    newcmd=(); newenvs=()
    for a in ${cmdarr[@]+"${cmdarr[@]}"}; do newcmd+=("$(rewrite_str "$a")"); done
    for a in ${envs[@]+"${envs[@]}"}; do
      k="${a%%=*}"; v="${a#*=}"; newenvs+=("${k}=$(rewrite_str "$v")")
    done
    exec env -i PATH="$INNERBIN" HARNESS_STATE="$HS" MKROOT="$MKROOT" \
      HARNESS_MK="$MK" HOME="$MKROOT/root" TMPDIR="$MKROOT/tmp" TERM=dumb \
      LANG=C.UTF-8 LC_ALL=C.UTF-8 \
      ${newenvs[@]+"${newenvs[@]}"} ${newcmd[@]+"${newcmd[@]}"} ;;
  *)
    exit 0 ;;
esac
exit 0
EOF

cat > "$MK/mock-aptget" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "apt-get $*" >> "$HS/apt_calls.log"
if [[ -f "$HS/apt_fail_once" ]]; then
  rm -f "$HS/apt_fail_once"
  echo "E: Could not get lock /var/lib/dpkg/lock-frontend" >&2
  exit 100
fi
case "$*" in
  *install*docker-ce*) touch "$HS/docker_installed" ;;
esac
exit 0
EOF

cat > "$MK/mock-systemctl" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "systemctl $*" >> "$HS/systemctl_calls.log"
cmd="${1:-}"; shift || true
case "$cmd" in
  daemon-reload) exit 0 ;;
  enable)
    if [[ "$*" == *transcribee* ]]; then touch "$HS/installed"; fi
    exit 0 ;;
  start)
    unit="${1:-}"
    if [[ "$unit" == "transcribee" ]]; then
      if [[ -f "$HS/systemctl_fail_once" ]]; then
        rm -f "$HS/systemctl_fail_once"
        exit 1
      fi
      touch "$HS/transcribee_active" "$HS/installed"
    fi
    exit 0 ;;
  stop)
    rm -f "$HS/transcribee_active"; exit 0 ;;
  restart)
    touch "$HS/transcribee_active"; exit 0 ;;
  is-active)
    quiet=0; unit=""
    for a in "$@"; do
      case "$a" in
        --quiet|-q) quiet=1 ;;
        -*) ;;
        *) unit="$a" ;;
      esac
    done
    if [[ "$unit" == "docker" ]]; then
      if [[ -f "$HS/docker_installed" ]]; then [[ $quiet == 1 ]] || echo active; exit 0; fi
      [[ $quiet == 1 ]] || echo inactive; exit 3
    fi
    if [[ -f "$HS/transcribee_active" ]]; then
      [[ $quiet == 1 ]] || echo active; exit 0
    fi
    [[ $quiet == 1 ]] || echo inactive; exit 3 ;;
  status)
    echo "● transcribee.service - Transcribee (Docker Compose)"
    if [[ -f "$HS/transcribee_active" ]]; then echo "   Active: active (exited)"; exit 0; fi
    echo "   Active: inactive (dead)"; exit 3 ;;
  *) exit 0 ;;
esac
EOF

cat > "$MK/mock-docker" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "docker $*" >> "$HS/docker_calls.log"
if [[ ! -f "$HS/docker_installed" ]]; then
  echo "docker: command not found" >&2; exit 127
fi
cmd="${1:-}"; shift || true
case "$cmd" in
  info) exit 0 ;;
  inspect)
    if [[ -f "$HS/backend_unhealthy" ]]; then echo "starting"; else echo "healthy"; fi
    exit 0 ;;
  run)
    if [[ "$*" == *"/app/backend/public/index.html"* ]]; then
      cat <<'HTML'
<!DOCTYPE html>
<html lang="en">
  <head>
    <meta charset="UTF-8" />
    <meta name="viewport" content="width=device-width, initial-scale=1.0" />
    <title>transcribee</title>
  </head>
  <body class="bg-white">
    <div id="root"></div>
    <script type="module" src="/assets/index-abc123.js"></script>
  </body>
</html>
HTML
    fi
    exit 0 ;;
  compose)
    sub="${1:-}"; shift || true
    case "$sub" in
      version) echo "Docker Compose version v2.30.0" ;;
      config)
        if [[ "$*" == *"--images"* ]]; then
          printf 'ghcr.io/bugbakery/transcribee:latest\nghcr.io/bugbakery/transcribee-worker:latest\npostgres:18\nredis:8\n'
        fi ;;
      pull|up|down) ;;
      ps)
        if [[ "$*" == *"--services"* ]]; then
          printf 'worker\nbackend\ndb\nredis\n'
        elif [[ "$*" == *"-q"* ]]; then
          echo "mock-backend-container"
        else
          printf 'NAME              STATUS\nbackend           running\nworker            running\ndb                running\nredis             running\n'
        fi ;;
      exec)
        if [[ "$*" == *"transcribee-admin"* ]]; then
          pw="$(cat)"
          if [[ -n "$pw" ]]; then
            echo "admin_password_via_stdin=1" >> "$HS/docker_calls.log"
          else
            echo "admin_password_via_stdin=0" >> "$HS/docker_calls.log"
          fi
          if [[ -f "$HS/admin_exists" ]]; then
            echo "Could not create user. A user with that name already exists."
          else
            echo "User created"
          fi
        elif [[ "$*" == *"psql"* ]]; then
          if [[ -f "$HS/worker_missing" ]]; then echo 0; else echo 1; fi
        fi ;;
      logs) echo "mock logs" ;;
    esac
    exit 0 ;;
  *) exit 0 ;;
esac
EOF

cat > "$MK/mock-ip" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:-}"
IP=$(/bin/cat "${HS:+$HS/}ct_ip" 2>/dev/null || echo "10.120.5.42")
printf '2: eth0    inet %s/24 scope global eth0\n' "$IP"
exit 0
EOF

cat > "$MK/mock-journalctl" <<'EOF'
#!/usr/bin/env bash
echo "mock journalctl: transcribee.service active (exited)"
exit 0
EOF

cat > "$MK/mock-timedatectl" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF

cat > "$MK/mock-runner.sh" <<'EOF'
#!/usr/bin/env bash
# Wird mit env -i gestartet: HARNESS_STATE, MKROOT, SCRIPT, HOSTBIN, INNERBIN, TMPDIR, LOG_FILE
set -u
export PATH="${HARNESS_PATH:-$HOSTBIN}"
if [[ "${HARNESS_REALROOT:-0}" != "1" ]] && [[ "$EUID" != "0" ]]; then
  exec /usr/bin/unshare -rm /usr/bin/setpriv --reuid 0 --regid 0 --keep-groups \
    "$HOSTBIN/bash" "$0" "$@"
fi
exec "$HOSTBIN/bash" "$SCRIPT" "$@"
EOF

cat > "$MK/mock-runner-c.sh" <<'EOF'
#!/usr/bin/env bash
# Simuliert `bash -c "$(wget ...)" <args>`: erster Parameter wird $0.
set -u
export PATH="${HARNESS_PATH:-$HOSTBIN}"
if [[ "${HARNESS_REALROOT:-0}" != "1" ]] && [[ "$EUID" != "0" ]]; then
  exec /usr/bin/unshare -rm /usr/bin/setpriv --reuid 0 --regid 0 --keep-groups \
    "$HOSTBIN/bash" "$0" "$@"
fi
exec "$HOSTBIN/bash" -c "$(/bin/cat "$SCRIPT")" "$@"
EOF

cat > "$MK/mock-chpasswd" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
line="$(cat)"
if [[ "$line" == root:* && ${#line} -gt 5 ]]; then
  touch "$HS/chpasswd_ok"
fi
exit 0
EOF

cat > "$MK/mock-dpkg" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
case "${1:-}" in
  --print-architecture) echo amd64 ;;
  -s)
    pkg="${2:-}"
    case "$pkg" in
      docker-ce|docker-ce-cli|containerd.io|docker-buildx-plugin|docker-compose-plugin)
        if [[ -f "$HS/docker_installed" ]]; then exit 0; else echo "dpkg-query: package '$pkg' is not installed" >&2; exit 1; fi ;;
      jq) exit 0 ;;
      *) exit 1 ;;
    esac ;;
  *) exit 0 ;;
esac
EOF

cat > "$MK/mock-qm" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "qm $*" >> "$HS/calls.log"
cmd="${1:-}"; shift || true
case "$cmd" in
  status)
    id="${1:-}"
    if /bin/grep -qx "$id" "$HS/vm_list" 2>/dev/null; then echo "status: stopped"; exit 0; fi
    exit 2 ;;
  list)
    printf '      VMID NAME                 STATUS\n'
    if [[ -f "$HS/vm_list" ]]; then
      while IFS= read -r id; do printf '       %-10s %s stopped\n' "$id" "vm-$id"; done < "$HS/vm_list"
    fi ;;
esac
exit 0
EOF

chmod +x "$MK"/mock-*
ln -sf "$MK/mock-pct"       "$HOSTBIN/pct"
ln -sf "$MK/mock-pvesh"     "$HOSTBIN/pvesh"
ln -sf "$MK/mock-pveam"     "$HOSTBIN/pveam"
ln -sf "$MK/mock-pvesm"     "$HOSTBIN/pvesm"
ln -sf "$MK/mock-curl"      "$HOSTBIN/curl"
ln -sf "$MK/mock-sleep"     "$HOSTBIN/sleep"
ln -sf "$MK/mock-qm"        "$HOSTBIN/qm"

ln -sf "$MK/mock-curl"       "$INNERBIN/curl"
ln -sf "$MK/mock-sleep"      "$INNERBIN/sleep"
ln -sf "$MK/mock-docker"     "$INNERBIN/docker"
ln -sf "$MK/mock-systemctl"  "$INNERBIN/systemctl"
ln -sf "$MK/mock-aptget"     "$INNERBIN/apt-get"
ln -sf "$MK/mock-ip"         "$INNERBIN/ip"
ln -sf "$MK/mock-journalctl" "$INNERBIN/journalctl"
ln -sf "$MK/mock-timedatectl" "$INNERBIN/timedatectl"
ln -sf "$MK/mock-dpkg"       "$INNERBIN/dpkg"
ln -sf "$MK/mock-chpasswd"   "$INNERBIN/chpasswd"

run_case() {
  local out="$CUR_DIR/out.log" rc=0
  if [[ "${SKIP_CASE:-0}" == "1" ]]; then LAST_RC=0; return 0; fi
  env -i \
    HARNESS_STATE="$HS" MKROOT="$MKROOT" SCRIPT="$SCRIPT" \
    HOSTBIN="$HOSTBIN" INNERBIN="$INNERBIN" PATH="$HOSTBIN" \
    HOME="$MKROOT/root" TMPDIR="$MK/tmp" LOG_FILE="$CUR_DIR/installer.log" \
    TERM=dumb LANG=C.UTF-8 LC_ALL=C.UTF-8 \
    HARNESS_DEBUG="${HARNESS_DEBUG:-0}" HARNESS_CASE="${HARNESS_CASE:-0}" \
    "$@" < /dev/null > "$out" 2>&1 || rc=$?
  LAST_RC=$rc
}

# ══════════════════════════════ Cases ══════════════════════════════════════

t "Hilfe & Unbekanntes"
reset_state
run_case timeout 60 "$MK/mock-runner.sh" --help
assert_exit 0 "$LAST_RC"
assert_out "Transcribee-Installer"
assert_out "--admin-user"
run_case timeout 60 "$MK/mock-runner.sh" --bogus
assert_exit 1 "$LAST_RC"
assert_out "Unbekannte Option: --bogus"

t "Ungültige Argumente"
reset_state
run_case timeout 60 "$MK/mock-runner.sh" --port 99999
assert_exit 1 "$LAST_RC"; assert_out "Port muss zwischen 1024 und 65535"
run_case timeout 60 "$MK/mock-runner.sh" --port 80
assert_exit 1 "$LAST_RC"; assert_out "Port muss zwischen 1024 und 65535"
run_case timeout 60 "$MK/mock-runner.sh" --id 42
assert_exit 1 "$LAST_RC"; assert_out "CT-ID muss zwischen"
run_case timeout 60 "$MK/mock-runner.sh" --memory 512
assert_exit 1 "$LAST_RC"; assert_out "RAM muss zwischen"
run_case timeout 60 "$MK/mock-runner.sh" --disk 4
assert_exit 1 "$LAST_RC"; assert_out "Disk muss zwischen"
run_case timeout 60 "$MK/mock-runner.sh" --hostname "schlecht name"
assert_exit 1 "$LAST_RC"; assert_out "Ungültiger Hostname"
run_case timeout 60 "$MK/mock-runner.sh" --admin-user "a b"
assert_exit 1 "$LAST_RC"; assert_out "Ungültiger Admin-Benutzername"
run_case timeout 60 "$MK/mock-runner.sh" --admin-password "zu-kurz"
assert_exit 1 "$LAST_RC"; assert_out "mindestens 12 Zeichen"
run_case timeout 60 "$MK/mock-runner.sh" --password "kurz"
assert_exit 1 "$LAST_RC"; assert_out "mindestens 8 Zeichen"

t "Ohne Proxmox (pct fehlt)"
reset_state
mkdir -p "$MK/nopctbin"
for f in "$HOSTBIN"/*; do
  b="$(basename "$f")"
  case "$b" in pct|pvesh|pveam|pvesm) continue ;; esac
  ln -sf "$f" "$MK/nopctbin/$b"
done
run_case timeout 60 env HARNESS_PATH="$MK/nopctbin" "$MK/mock-runner.sh" --help >/dev/null 2>&1 || true
# --help braucht kein pct; Install muss ohne pct scheitern:
run_case timeout 60 env HARNESS_PATH="$MK/nopctbin" "$MK/mock-runner.sh" --dry-run
assert_exit 1 "$LAST_RC"
assert_out "pct nicht gefunden"
rm -rf "$MK/nopctbin"

t "Dry-Run"
reset_state
run_case timeout 60 "$MK/mock-runner.sh" --dry-run
assert_exit 0 "$LAST_RC"
assert_out "Installationsplan"
assert_out "CTID/Name : 150 / transcribee"
assert_out "Dry-Run"
assert_no_calls "pct create"
assert_no_calls "pvesm status"

t "Storage-Auswahl: Thin-Pool mit genug Reserve → local-lvm"
reset_state
cat > "$HS/pvesm_out" <<'EOF'
Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %
local             dir     active        71126168        47562440        19904976   66.87%
local-lvm     lvmthin     active       209715200       104857600       104857600   50.00%
EOF
run_case timeout 60 "$MK/mock-runner.sh" --id 160 --yes
assert_exit 0 "$LAST_RC"
assert_out "Storage automatisch gewählt: local-lvm"
assert_calls 1 "pct create 160"
assert_calls 1 "--rootfs local-lvm:12"
assert_calls 1 "--hostname transcribee"
assert_calls 1 "--unprivileged 1"
assert_calls 1 "--features nesting=1,keyctl=1"
assert_calls 1 "--onboot 1"

t "Storage-Auswahl: nichts passt → Abbruch vor pct create"
reset_state
cat > "$HS/pvesm_out" <<'EOF'
Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %
local             dir     active        71126168        67000000         4126168    6.00%
local-lvm     lvmthin     active       165195776       121518012        43677763   73.56%
EOF
run_case timeout 60 "$MK/mock-runner.sh" --id 161
assert_exit 1 "$LAST_RC"
assert_out "Kein Storage hat genug freien Platz"
assert_no_calls "pct create"

t "Expliziter Storage: ohne Reserve abgelehnt, mit --force-storage erlaubt"
reset_state
cat > "$HS/pvesm_custom" <<'EOF'
Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %
local             dir     active        71126168        70000000         1126168    98.42%
EOF
run_case timeout 60 "$MK/mock-runner.sh" --id 164 --storage local
assert_exit 1 "$LAST_RC"
assert_out "hat nur"
assert_no_calls "pct create"
run_case timeout 120 "$MK/mock-runner.sh" --id 164 --storage local --force-storage
assert_exit 0 "$LAST_RC"
assert_out "--force-storage gesetzt, auf eigenes Risiko"
assert_calls 1 "pct create 164"

t "Default-Storage auf ProxSmartHome-Daten: local (dir) gewählt"
reset_state
run_case timeout 60 "$MK/mock-runner.sh" --id 162 --yes
assert_exit 0 "$LAST_RC"
assert_out "Storage automatisch gewählt: local ("
assert_calls 1 "--rootfs local:12"

t "Template fehlt in local → pveam download"
reset_state
: > "$HS/templates_local"
run_case timeout 60 "$MK/mock-runner.sh" --id 163
assert_exit 0 "$LAST_RC"
assert_calls 1 "pveam download local debian-12-standard_12.12-1_amd64.tar.zst"
assert_calls 1 "pct create 163 local:vztmpl/debian-12-standard_12.12-1_amd64.tar.zst"
assert_no_calls "pveam download local debian-12-standard_12.12-1_arm64.tar.zst"
assert_out "Lade Template debian-12-standard_12.12-1_amd64.tar.zst"
assert_out "Template: local:vztmpl/debian-12-standard_12.12-1_amd64.tar.zst (amd64)"

t "VM-ID-Kollision und next_free_id"
reset_state
printf '186\n' > "$HS/vm_list"
echo "186" > "$HS/nextid"
run_case timeout 60 "$MK/mock-runner.sh" --id 186 --dry-run
assert_exit 1 "$LAST_RC"
assert_out "ID 186 ist bereits belegt (VM)"
run_case timeout 60 "$MK/mock-runner.sh" --dry-run
assert_exit 0 "$LAST_RC"
assert_out "CTID/Name : 187 / transcribee"
echo "$NEXT_ID" > "$HS/nextid"

t "Frischer Install (Happy Path)"
reset_state
run_case timeout 120 "$MK/mock-runner.sh" --id 170
assert_exit 0 "$LAST_RC"
assert_out "Transcribee wurde erfolgreich installiert"
assert_out "URL        : http://10.120.5.42:8793"
assert_out "CTID       : 170"
assert_out "Admin      : admin"
assert_no_out "Admin-PW   : "
assert_no_out "Root-PW    : "
assert_out "Passwörter : nicht in der umgeleiteten Ausgabe"
assert_calls 1 "pct create 170"
assert_no_calls "--password "
assert_calls 1 "pct set 170 --onboot 1"
assert_calls 1 "pct exec 170 -- chpasswd"
assert_file "$HS/chpasswd_ok"
assert_fcontains "$HS/ct_170.onboot" "1"
assert_calls 1 "--description Transcribee - https://github.com/HatchetMan111/TranscribeeServer"
assert_calls 1 "pct push 170"
assert_calls 1 "bash /tmp/transcribee-install/transcribee-inner.sh"
assert_file "$MKROOT/opt/transcribee/docker-compose.yml"
assert_file "$MKROOT/opt/transcribee/.env"
assert_file "$MKROOT/etc/systemd/system/transcribee.service"
assert_perm "$MKROOT/opt/transcribee/.env" 600
assert_perm "$MKROOT/opt/transcribee/admin-credentials.txt" 600
assert_fcontains "$MKROOT/opt/transcribee/.env" "HOST_PORT=8793"
assert_fcontains "$MKROOT/opt/transcribee/.env" "POSTGRES_PASSWORD="
assert_fcontains "$MKROOT/opt/transcribee/.env" "SECRET_KEY="
assert_fcontains "$MKROOT/opt/transcribee/docker-compose.yml" "WORKER_TOKEN_PATH: /var/transcribee/worker_token/token.txt"
assert_fcontains "$MKROOT/opt/transcribee/docker-compose.yml" "models:/var/transcribee/models"
assert_fcontains "$MKROOT/opt/transcribee/docker-compose.yml" "./index-patched.html:/app/backend/public/index.html:ro"
assert_fcontains "$MKROOT/opt/transcribee/docker-compose.yml" "./pwa/manifest.webmanifest:/app/backend/public/manifest.webmanifest:ro"
assert_fcontains "$MKROOT/opt/transcribee/docker-compose.yml" "./pwa/sw.js:/app/backend/public/sw.js:ro"
assert_fcontains "$MKROOT/opt/transcribee/docker-compose.yml" "./pwa/icons:/app/backend/public/icons:ro"
assert_file "$MKROOT/opt/transcribee/index-patched.html"
assert_fcontains "$MKROOT/opt/transcribee/index-patched.html" "lv-mobile-fix"
assert_fcontains "$MKROOT/opt/transcribee/index-patched.html" "viewport-fit=cover"
assert_fcontains "$MKROOT/opt/transcribee/index-patched.html" 'rel="manifest" href="/manifest.webmanifest"'
assert_fcontains "$MKROOT/opt/transcribee/index-patched.html" 'id="lv-offline"'
assert_fcontains "$MKROOT/opt/transcribee/index-patched.html" 'serviceWorker.register("/sw.js")'
assert_fcontains "$MKROOT/opt/transcribee/index-patched.html" "</head>"
assert_file "$MKROOT/opt/transcribee/pwa/manifest.webmanifest"
assert_file "$MKROOT/opt/transcribee/pwa/sw.js"
assert_file "$MKROOT/opt/transcribee/pwa/icons/icon-192.png"
assert_file "$MKROOT/opt/transcribee/pwa/icons/icon-512.png"
assert_file "$MKROOT/opt/transcribee/pwa/icons/icon-maskable-512.png"
assert_file "$MKROOT/opt/transcribee/pwa/icons/apple-touch-icon-180.png"
assert_fcontains "$MKROOT/opt/transcribee/pwa/manifest.webmanifest" '"display": "standalone"'
assert_fcontains "$MKROOT/opt/transcribee/pwa/sw.js" "transcribee-shell-"
assert_not_fcontains "$MKROOT/opt/transcribee/pwa/sw.js" "__CACHE_VERSION__"
assert_no_file "$MKROOT/opt/transcribee/index.upstream.html"
assert_fcontains "$MKROOT/etc/systemd/system/transcribee.service" "ExecStart=/usr/bin/docker compose up -d --remove-orphans"
assert_fcontains "$MKROOT/etc/systemd/system/transcribee.service" "Restart=on-failure"
assert_fcontains "$MKROOT/opt/transcribee/admin-credentials.txt" "username=admin"
assert_no_file "$MKROOT/tmp/transcribee-install/admin_pass"
assert_no_file "$MKROOT/tmp/transcribee-install/transcribee-inner.sh"
assert_out "Backend ist gesund (healthy)"
assert_out "Admin-Benutzer 'admin' angelegt"
assert_out "Login mit Admin-Benutzer 'admin' verifiziert"
assert_calls 1 "http://localhost:8793/api/v1/users/login/"
assert_calls 1 "http://localhost:8793/api/v1/users/me/"
assert_out "Worker ist verbunden"
assert_out "systemd-Service transcribee ist aktiv"
assert_out "HTTP-Check: GET /api/v1/config/ -> 200"
assert_out "Web-UI + PWA erreichbar (/, manifest.webmanifest, sw.js -> 200)"
assert_out "Web-UI/PWA-Inhalte geprüft (HTML, Manifest, Service Worker, Icons)"
assert_out "Container laufen: backend worker db redis"
assert_docker 1 "docker compose pull --quiet"
assert_docker 1 "compose exec -T backend sh -c"
assert_docker 1 "admin_password_via_stdin=1"
assert_docker 1 "psql -U transcribee -d transcribee"
assert_file "$MKROOT/root/transcribee-admin-credentials.txt"
assert_file "$MKROOT/root/transcribee-root-password"
assert_perm "$MKROOT/root/transcribee-admin-credentials.txt" 600
assert_perm "$MKROOT/root/transcribee-root-password" 600
ADMIN_PW="$(sed -n 's/^password=//p' "$MKROOT/root/transcribee-admin-credentials.txt" 2>/dev/null || true)"
ROOT_PW="$(cat "$MKROOT/root/transcribee-root-password" 2>/dev/null || true)"
if [[ -n "$ADMIN_PW" && -n "$ROOT_PW" ]]; then pass "Passwörter aus Secret-Dateien gelesen"; else fail "Secret-Dateien leer"; fi
assert_fcontains "$MKROOT/root/transcribee-admin-credentials.txt" "password=${ADMIN_PW}"
assert_fcontains "$MKROOT/root/transcribee-root-password" "${ROOT_PW}"
assert_no_out "$ADMIN_PW"
assert_no_out "$ROOT_PW"
assert_out "Ressourcen : 4 vCPU, 4096 MB RAM, 2048 MB Swap, 12 GB Disk (local)"
assert_out "Update     : bash -c"
assert_out "--id 170 --update"
assert_out "--id 170 --status"
assert_out "raw.githubusercontent.com/HatchetMan111/TranscribeeServer/main/install/transcribee.sh"
assert_no_out "Installer mit --id"
assert_log_no "$ADMIN_PW"
assert_log_no "$ROOT_PW"
assert_no_docker "$ADMIN_PW"
assert_no_calls "$ADMIN_PW"
assert_no_calls "$ROOT_PW"

t "Admin existiert bereits (idempotenter Lauf)"
reset_state
touch "$HS/admin_exists"
run_case timeout 120 "$MK/mock-runner.sh" --id 171
assert_exit 0 "$LAST_RC"
assert_out "existiert bereits – Passwort bleibt unverändert"
assert_out "Login-Prüfung übersprungen"
assert_out "das übergebene Passwort wurde nicht gesetzt"
assert_no_out "Admin-PW   : "
assert_no_file "$MKROOT/opt/transcribee/admin-credentials.txt"
assert_no_file "$MKROOT/root/transcribee-admin-credentials.txt"

t "Admin-Passwort per --admin-password"
reset_state
run_case timeout 120 "$MK/mock-runner.sh" --id 172 --admin-user "chef@example.de" --admin-password "Geheim123!xy"
assert_exit 0 "$LAST_RC"
assert_docker 1 "compose exec -T backend sh -c"
assert_docker 1 "admin_password_via_stdin=1"
assert_no_docker "Geheim123!xy"
assert_no_calls "Geheim123!xy"
assert_out "Admin      : chef@example.de"
assert_no_out "Geheim123!xy"
assert_fcontains "$MKROOT/root/transcribee-admin-credentials.txt" "password=Geheim123!xy"
assert_out "Login mit Admin-Benutzer 'chef@example.de' verifiziert"
assert_log_no "Geheim123!xy"

t "One-Liner-Modus: Assets werden von GitHub Raw geladen"
reset_state
mkdir -p "$MK/solo"
cp "$SCRIPT" "$MK/solo/transcribee.sh"
# SCRIPT zeigt im Runner auf das Solo-Skript → kein lokales Inner/Compose daneben
SCRIPT="$MK/solo/transcribee.sh" run_case timeout 120 "$MK/mock-runner.sh" --id 173
assert_exit 0 "$LAST_RC"
assert_calls 1 "raw.githubusercontent.com/HatchetMan111/TranscribeeServer/main/install/transcribee-inner.sh"
assert_calls 1 "raw.githubusercontent.com/HatchetMan111/TranscribeeServer/main/deploy/docker-compose.yml"
assert_calls 1 "raw.githubusercontent.com/HatchetMan111/TranscribeeServer/main/deploy/pwa/manifest.webmanifest"
assert_calls 1 "raw.githubusercontent.com/HatchetMan111/TranscribeeServer/main/deploy/pwa/sw.template.js"
assert_calls 1 "raw.githubusercontent.com/HatchetMan111/TranscribeeServer/main/deploy/pwa/icons/icon-512.png"
assert_out "Lade Installer-Dateien von GitHub"
assert_out "Installer-Dateien vorbereitet (9 Dateien)"
assert_fcontains "$MKROOT/opt/transcribee/pwa/sw.js" "transcribee-shell-"

t "Idempotenz: bestehender CT ohne --update → Update-Pfad"
reset_state
run_case timeout 120 "$MK/mock-runner.sh" --id 174
assert_exit 0 "$LAST_RC"
: > "$HS/docker_calls.log"
run_case timeout 60 "$MK/mock-runner.sh" --id 174 --dry-run
assert_exit 0 "$LAST_RC"
assert_out "Dry-Run – Container 174 existiert bereits"
assert_no_docker "docker compose"
ENV_HASH_BEFORE="$(sha256sum "$MKROOT/opt/transcribee/.env" | awk '{print $1}')"
CRED_HASH_BEFORE="$(sha256sum "$MKROOT/opt/transcribee/admin-credentials.txt" | awk '{print $1}')"
: > "$HS/docker_calls.log"; : > "$HS/calls.log"
run_case timeout 120 "$MK/mock-runner.sh" --id 174
assert_exit 0 "$LAST_RC"
assert_out "existiert bereits – starte Update"
assert_out "Transcribee wurde aktualisiert"
ENV_HASH_AFTER="$(sha256sum "$MKROOT/opt/transcribee/.env" | awk '{print $1}')"
CRED_HASH_AFTER="$(sha256sum "$MKROOT/opt/transcribee/admin-credentials.txt" | awk '{print $1}')"
if [[ "$ENV_HASH_BEFORE" == "$ENV_HASH_AFTER" ]]; then pass ".env unverändert (Hash gleich)"; else fail ".env verändert"; fi
if [[ "$CRED_HASH_BEFORE" == "$CRED_HASH_AFTER" ]]; then pass "Admin-Credentials unverändert"; else fail "Admin-Credentials verändert"; fi
assert_docker 1 "docker compose pull"
assert_docker 1 "--force-recreate backend worker"
assert_no_docker "transcribee-admin create_user"
assert_fcontains "$MKROOT/opt/transcribee/.env" "HOST_PORT=8793"

t "Update ohne --id findet CT per Hostname"
reset_state
run_case timeout 120 "$MK/mock-runner.sh" --id 175 --hostname transcribee
assert_exit 0 "$LAST_RC"
: > "$HS/docker_calls.log"
run_case timeout 120 "$MK/mock-runner.sh" --update
assert_exit 0 "$LAST_RC"
assert_out "Transcribee wurde aktualisiert"
assert_docker 1 "docker compose pull"

t "Update: Passwort bleibt erhalten, wird aber nicht erneut angezeigt"
reset_state
run_case timeout 120 "$MK/mock-runner.sh" --id 176 --admin-password "StartPass12!x"
assert_exit 0 "$LAST_RC"
: > "$HS/calls.log"; : > "$HS/docker_calls.log"
CRED_HASH_BEFORE="$(sha256sum "$MKROOT/root/transcribee-admin-credentials.txt" | awk '{print $1}')"
run_case timeout 120 "$MK/mock-runner.sh" --id 176 --update
assert_exit 0 "$LAST_RC"
assert_out "Transcribee wurde aktualisiert"
assert_out "Admin      : admin (Passwort unverändert"
assert_no_out "Admin-PW   : "
assert_no_out "StartPass12!x"
assert_log_no "StartPass12!x"
CRED_HASH_AFTER="$(sha256sum "$MKROOT/root/transcribee-admin-credentials.txt" | awk '{print $1}')"
if [[ "$CRED_HASH_BEFORE" == "$CRED_HASH_AFTER" ]]; then pass "Host-Credentials unverändert"; else fail "Host-Credentials verändert"; fi
assert_fcontains "$MKROOT/opt/transcribee/admin-credentials.txt" "password=StartPass12!x"
assert_fcontains "$MKROOT/opt/transcribee/pwa/sw.js" "transcribee-shell-"
assert_no_docker "transcribee-admin create_user"

t "Status"
reset_state
run_case timeout 120 "$MK/mock-runner.sh" --id 177
assert_exit 0 "$LAST_RC"
: > "$HS/docker_calls.log"
run_case timeout 120 "$MK/mock-runner.sh" --id 177 --status
assert_exit 0 "$LAST_RC"
assert_out "systemd-Service transcribee ist aktiv"
assert_out "Laufende Container:"
assert_out "HTTP GET /api/v1/config/: 200"
assert_no_docker "docker compose pull"

t "Reboot-Test"
reset_state
run_case timeout 120 "$MK/mock-runner.sh" --id 178
assert_exit 0 "$LAST_RC"
: > "$HS/calls.log"
run_case timeout 120 "$MK/mock-runner.sh" --id 178 --reboot-test
assert_exit 0 "$LAST_RC"
assert_out "Reboot-Test erfolgreich"
assert_calls 1 "pct reboot 178"
assert_out "Container laufen: backend worker db redis"

t "Reboot-Test: Dienst startet nicht → Fehler"
reset_state
run_case timeout 120 "$MK/mock-runner.sh" --id 179
assert_exit 0 "$LAST_RC"
touch "$HS/reboot_broken"
run_case timeout 120 "$MK/mock-runner.sh" --id 179 --reboot-test
assert_exit 1 "$LAST_RC"
assert_out "systemd-Service transcribee ist NICHT aktiv"
assert_out "Verifikation fehlgeschlagen"

t "Worker meldet sich nicht → Fehler"
reset_state
touch "$HS/worker_missing"
run_case timeout 120 "$MK/mock-runner.sh" --id 180
assert_nonzero 1 "$LAST_RC"
assert_out "Worker hat sich nicht beim Backend gemeldet"

t "Backend wird nicht healthy → Fehler"
reset_state
touch "$HS/backend_unhealthy"
run_case timeout 120 "$MK/mock-runner.sh" --id 181
assert_nonzero 1 "$LAST_RC"
assert_out "Backend wurde nicht healthy"

t "HTTP-Check schlägt fehl → Fehler"
reset_state
touch "$HS/http_fail"
run_case timeout 120 "$MK/mock-runner.sh" --id 182
assert_exit 1 "$LAST_RC"
assert_out "HTTP-Check fehlgeschlagen"

t "pct create schlägt fehl → Fehlerkette"
reset_state
touch "$HS/create_fail"
run_case timeout 120 "$MK/mock-runner.sh" --id 183
assert_exit 255 "$LAST_RC"
assert_out "FEHLER"
assert_out "Phase     : Container erstellen"
assert_out "Exit-Code : 255"

t "Uninstall: ohne --yes nicht-interaktiv abgelehnt, mit --yes gelöscht"
reset_state
run_case timeout 120 "$MK/mock-runner.sh" --id 184
assert_exit 0 "$LAST_RC"
run_case timeout 120 "$MK/mock-runner.sh" --id 184 --uninstall < /dev/null
assert_exit 1 "$LAST_RC"
assert_out "Nicht-interaktiv: zum Löschen --yes ergänzen"
assert_calls 0 "pct destroy 184"
run_case timeout 120 "$MK/mock-runner.sh" --id 184 --uninstall --yes
assert_exit 0 "$LAST_RC"
assert_out "gestoppt und gelöscht"
assert_calls 1 "pct destroy 184 --purge"
if /bin/grep -q "^184 " "$HS/ct_list"; then fail "CT 184 noch in ct_list"; else pass "CT 184 aus ct_list entfernt"; fi

t "Update auf nicht existierenden CT → Fehler"
reset_state
run_case timeout 60 "$MK/mock-runner.sh" --id 185 --update
assert_exit 1 "$LAST_RC"
assert_out "existiert nicht"

t "Einzeiler-Argumente: \$0-Fallback, führendes --, Copy-Paste-Anführungszeichen"
reset_state
run_case timeout 60 "$MK/mock-runner-c.sh" --id 187 --dry-run
assert_exit 0 "$LAST_RC"
assert_out "CTID/Name : 187 / transcribee"
run_case timeout 60 "$MK/mock-runner-c.sh" -- --id 188 --dry-run
assert_exit 0 "$LAST_RC"
assert_out "CTID/Name : 188 / transcribee"
run_case timeout 60 "$MK/mock-runner-c.sh" --id 189 '"' --dry-run
assert_exit 0 "$LAST_RC"
assert_out "CTID/Name : 189 / transcribee"
run_case timeout 60 "$MK/mock-runner-c.sh" --id 190 "'" --dry-run
assert_exit 0 "$LAST_RC"
assert_out "CTID/Name : 190 / transcribee"
run_case timeout 60 "$MK/mock-runner.sh" -- --id 191 --dry-run
assert_exit 0 "$LAST_RC"
assert_out "CTID/Name : 191 / transcribee"

t "apt-Lock-Retry + apt-get check/clean"
reset_state
touch "$HS/apt_fail_once"
run_case timeout 120 "$MK/mock-runner.sh" --id 192
assert_exit 0 "$LAST_RC"
assert_out "neuer Versuch in 10 s"
assert_out "Docker CE + Compose-Plugin installiert"
if /bin/grep -qF "apt-get clean" "$HS/apt_calls.log"; then pass "apt-get clean aufgerufen"; else fail "apt-get clean fehlt"; fi
if /bin/grep -qF "apt-get -o DPkg::Lock::Timeout=60 check" "$HS/apt_calls.log"; then pass "apt-get check aufgerufen"; else fail "apt-get check fehlt"; fi

t "onboot wird explizit gesetzt und verifiziert"
reset_state
touch "$HS/onboot_ignored"
run_case timeout 120 "$MK/mock-runner.sh" --id 193
assert_exit 1 "$LAST_RC"
assert_out "onboot=1 konnte für CT 193 nicht verifiziert werden"
assert_no_calls "pct push 193"

t "Login-Verifikation schlägt fehl → Fehler"
reset_state
touch "$HS/login_fail"
run_case timeout 120 "$MK/mock-runner.sh" --id 194
assert_nonzero 1 "$LAST_RC"
assert_out "Login-Verifikation fehlgeschlagen"
assert_no_file "$MKROOT/root/transcribee-admin-credentials.txt"

t "Summary zeigt echte Ressourcen aus pct config"
reset_state
run_case timeout 120 "$MK/mock-runner.sh" --id 195 --cores 2 --memory 2048 --swap 512 --disk 5
assert_exit 0 "$LAST_RC"
assert_out "Ressourcen : 2 vCPU, 2048 MB RAM, 512 MB Swap, 5 GB Disk (local)"
run_case timeout 60 "$MK/mock-runner.sh" --id 195 --status
assert_exit 0 "$LAST_RC"
assert_out "cores: 2"
assert_out "memory: 2048"

t "systemctl-Start schlägt einmal fehl → Retry"
reset_state
touch "$HS/systemctl_fail_once"
run_case timeout 120 "$MK/mock-runner.sh" --id 197
assert_exit 0 "$LAST_RC"
assert_out "Stack-Start fehlgeschlagen – neuer Versuch in 15 s (1/3)"
assert_out "Container gestartet"
assert_out "Transcribee wurde erfolgreich installiert"

t "Teilinstallation fortsetzen: fehlende Admin-Credentials werden nachgeholt"
reset_state
run_case timeout 120 "$MK/mock-runner.sh" --id 196
assert_exit 0 "$LAST_RC"
rm -f "$MKROOT/opt/transcribee/admin-credentials.txt" "$MKROOT/root/transcribee-admin-credentials.txt"
: > "$HS/docker_calls.log"
run_case timeout 120 "$MK/mock-runner.sh" --id 196 --update
assert_exit 0 "$LAST_RC"
assert_out "Teilinstallation fortgesetzt"
assert_out "Admin-Benutzer 'admin' angelegt"
assert_out "Login mit Admin-Benutzer 'admin' verifiziert"
assert_docker 1 "transcribee-admin"
assert_file "$MKROOT/opt/transcribee/admin-credentials.txt"
assert_file "$MKROOT/root/transcribee-admin-credentials.txt"
RESUME_PW="$(sed -n 's/^password=//p' "$MKROOT/root/transcribee-admin-credentials.txt" 2>/dev/null || true)"
if [[ -n "$RESUME_PW" ]]; then pass "Resume-Admin-Passwort gespeichert"; else fail "Resume-Admin-Passwort fehlt"; fi
assert_no_out "$RESUME_PW"
assert_log_no "$RESUME_PW"

t "Fremder CT wird weder aktualisiert noch gestartet"
reset_state
echo "running" > "$HS/ct_198.status"
echo "fremd" > "$HS/ct_198.hostname"
run_case timeout 60 "$MK/mock-runner.sh" --id 198 --update
assert_exit 1 "$LAST_RC"
assert_out "gehört nicht zu Transcribee"
assert_no_calls "pct push 198"
run_case timeout 60 "$MK/mock-runner.sh" --id 198
assert_exit 1 "$LAST_RC"
assert_out "durch einen anderen Container belegt"
assert_no_calls "pct push 198"

# ══════════════════════════════ Fazit ══════════════════════════════════════
echo
echo "════════════════════════════════════════════"
echo "  PASSED: $PASSED   FAILED: $FAILED"
echo "════════════════════════════════════════════"
[[ "$FAILED" -eq 0 ]]
