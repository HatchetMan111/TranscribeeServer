# TranscribeeServer

Einzeiler-Installer im Stil der [Proxmox VE Helper-Scripts](https://community-scripts.github.io/ProxmoxVE)
für **[transcribee](https://github.com/bugbakery/transcribee)** (AGPL-3.0) – selbst gehostete
Audio-/Video-Transkription mit kollaborativem Editor.

![Transcribee Web-UI – Dokumentansicht mit Transkript (1440×900)](docs/preview.png)

![Transcribee Web-UI – mobile Dokumentliste (390×844)](docs/preview-mobile.png)

Erstellt einen **unprivilegierten Debian-12-LXC** (`nesting=1,keyctl=1`, `onboot=1`) mit
Docker CE + Compose-Plugin und betreibt dort **transcribee web** als Docker-Compose-Stack:

| Container | Aufgabe |
|---|---|
| `backend` | FastAPI + eingebautes React-Frontend, Web-UI auf Port **8793** (im CT 8000) |
| `worker` | CPU-Worker: faster-whisper (Modelle tiny/base/small/large) + SpeechBrain-Sprechertrennung |
| `db` | PostgreSQL 18 (Daten, Benutzer, Worker-Token) |
| `redis` | Redis 8 (Task-Queue) |

## Features

- **Korrigierter Selfhosting-Stack:** Die Upstream-Deploy-Compose (`packaging/compose-deploy.yml`)
  hat Lücken, die der Installer behebt:
  1. `WORKER_TOKEN_PATH` ist gesetzt → das Backend legt das Worker-Token beim ersten Start
     selbst an (`/var/transcribee/worker_token/token.txt`); ohne das startet der mitgelieferte
     Worker nicht.
  2. Persistente Volumes für **Storage** (`/var/transcribee/storage`) und **Modelle**
     (`/var/transcribee/models`) → Uploads und Whisper-/SpeechBrain-Modelle überleben
     Container-Recreate.
  3. **Zufalls-Secrets**: `POSTGRES_PASSWORD` und `SECRET_KEY` werden beim ersten Lauf in
     `/opt/transcribee/.env` (0600) erzeugt und bleiben bei Updates erhalten.
  4. Healthchecks für Backend und Postgres (großzügige Retries für langsame Hosts),
     `restart: unless-stopped` für alle Dienste.
  5. **UI-Patch + PWA:** Die Upstream-`index.html` wird aus dem Backend-Image extrahiert
     und bind-mountet. Der Patch behebt zwei schmale-Display-Überläufe (Login-Dialog mit
     festen 384 px, verstecktes Datei-Input auf `/new`), ergänzt Fokus-/Touch-Regeln
     (Tab-Fokus statt Play/Pause-Falle, 40-px-Touchziele, 16-px-Selects), ein On-Page-
     Offline-Banner sowie Manifest-/Icons-/Service-Worker-Einbindung. Das Image selbst
     bleibt unverändert.
- **PWA & Offline-Verhalten:** Web-App-Manifest (`standalone`, deutsche Metadaten, Icons
  192/512/maskable/180), Service Worker mit hash-basiertem Shell-Cache, Online-Only-
  Verhalten mit klarer Offline-Meldung; es werden **nie** API-Antworten oder Mediendateien
  gecacht. Details unter „PWA, Offline & Mobile“.
- **Sichere Passwortbehandlung:** Admin- und Root-Passwort werden verdeckt abgefragt
  (leer = Zufallswert; Admin ≥ 12 Zeichen, Root-CT ≥ 8 Zeichen) oder per CLI/Env übergeben.
  Passwörter stehen weder in der Prozessliste noch in Installer-Logs; sie werden nur auf
  einem echten Terminal (fd 3) in der Zusammenfassung angezeigt, sonst auf die 0600-Dateien
  verwiesen. Root-Passwort geht per stdin an `chpasswd`, Admin-Passwort per stdin in den
  Backend-Container.
- **Automatischer Admin-Benutzer:** `admin` mit Zufallspasswort (oder `--admin-user` /
  `--admin-password`), Zugangsdaten in `/opt/transcribee/admin-credentials.txt` (0600) im CT
  und `/root/transcribee-admin-credentials.txt` auf dem Host (0600).
- **Selbstverifikation:** systemd-Service aktiv, HTTP `GET /api/v1/config/` = 200,
  Content-Types von `/`, Manifest, Service Worker und Icons, alle vier Container laufen,
  **Login-Test** gegen `/api/v1/users/login/` + `/api/v1/users/me/` (mit Logout),
  Worker-`last_seen` in Postgres.
- **Idempotent & wiederaufsetzbar:** erneuter Lauf auf bestehendem CT startet ein Update
  (Images ziehen, Compose/Unit/PWA aktualisieren, `.env`/Volumes/Daten/Admin bleiben).
  Fehlt nach einem abgebrochenen Install die Admin-Anlage, holt `--update` sie nach
  („Teilinstallation fortgesetzt“).
- **Fremd-CT-Schutz:** `--update`, `--status`, `--reboot-test`, `--uninstall` und der
  automatische Update-Pfad prüfen vorher Compose-Datei/Hostname und verweigern die Arbeit
  an Containern, die nicht zu Transcribee gehören.
- **Storage-Auto-Wahl mit Preflight:** Thin-Pools (`lvmthin`/`zfspool`/`btrfs`) nur mit
  Reserve (25 %, min. 5 GB), sonst `dir`/`lvm` mit mindestens 1 GB Luft; sonst Abbruch vor
  `pct create`. Ein explizites `--storage` wird genauso geprüft und nur mit
  `--force-storage` (eigenes Risiko) übergangen.
- **Saubere Proxmox-Integration:** Template-Arch passend zum Host (`amd64`/`arm64`),
  `onboot=1` explizit gesetzt und verifiziert, ASCII-Beschreibung, Apt-Lock-Retry mit
  `apt-get check`/`clean`, Download-Retries, Debian-12-LXC, kein GPU-Passthrough nötig.
- **Keine Secrets im Repo**, App läuft nicht als root, nur ein Port wird im LAN veröffentlicht.

## Einzeiler

Auf dem **Proxmox-Host** als root:

```bash
bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/TranscribeeServer/main/install/transcribee.sh)"
```

Mit Optionen (direkt hinter dem schließenden Anführungszeichen, `--` ist optional und wird
abgefangen):

```bash
bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/TranscribeeServer/main/install/transcribee.sh)" -- --id 150 --port 8793 --memory 4096
```

Alternativ lokal:

```bash
git clone https://github.com/HatchetMan111/TranscribeeServer.git
cd TranscribeeServer
bash install/transcribee.sh
```

## Voraussetzungen

- Proxmox VE 8.x/9.x, root auf dem Host
- Internetzugang des Hosts (Template, Installer-Dateien) und des CT (Docker-Apt-Repo, Images,
  später Modell-Downloads von HuggingFace)
- Empfohlen: **≥ 16 GB** freien Storage inkl. Reserve für die Installation (12 GB Default
  reichen für OS, Images und kleine Modelle; bei Uploads/`large`-Modell per `--disk 20`/`24`
  vergrößern)
- Kein GPU-Passthrough nötig – der Worker ist CPU-only (faster-whisper); GPU wird vom
  Upstream-Image nicht unterstützt.
- Vor Produktivumbau: **Backup/Snapshot** des Hosts bzw. der bestehenden Instanz anlegen.
  Update/Installation verändert Container-Konfiguration, Images und Systemd-Unit.

## Usage

```text
bash transcribee.sh [OPTIONEN]

  --id ID              Container-ID (Default: nächste freie ID via pvesh)
  --hostname NAME      Hostname (Default: transcribee)
  --port PORT          HTTP-Port der Web-UI (Default: 8793)
  --cores N            vCPU (Default: 4)
  --memory MB          RAM in MB (Default: 4096)
  --swap MB            Swap in MB (Default: 2048)
  --disk GB            Disk in GB (Default: 12, min. 5)
  --storage NAME       Storage (Default: auto – Thin-Pool mit Reserve, sonst dir)
  --force-storage      Expliziten --storage trotz fehlender Reserve/Marge erlauben
                       (nur mit Backup; kann den Host volllaufen lassen)
  --template-store N   Template-Storage (Default: local)
  --bridge NAME        Netzwerk-Bridge (Default: vmbr0)
  --ip CIDR            Statische IP, z. B. 10.120.1.150/24 (Default: DHCP)
  --gateway IP         Gateway (bei statischer IP)
  --password PW        Root-Passwort des CT (min. 8 Zeichen; Default: verdeckte
                       Abfrage, leer = zufällig erzeugen)
  --sshkey PATH        SSH-Public-Key für root
  --admin-user NAME    Admin-Benutzer der Web-UI (Default: admin)
  --admin-password PW  Admin-Passwort (min. 12 Zeichen; Default: verdeckte
                       Abfrage, leer = zufällig erzeugen)
  --update             Bestehende Installation aktualisieren
  --status             Status der bestehenden Installation anzeigen
  --reboot-test        CT neu starten und Service/HTTP/Worker prüfen
  --uninstall          CT stoppen und löschen (Rückfrage, oder --yes)
  --dry-run            Nur Plan ausgeben, nichts verändern
  --yes, -y            Rückfragen automatisch bestätigen
  --non-interactive    Keine Rückfragen (Defaults/Env-Variablen)
  --debug, -x          Bash-Trace (set -x)
  -h, --help           Hilfe
```

Umgebungsvariablen: `CT_ID`, `CT_HOSTNAME`, `UI_PORT`, `CT_CORES`, `CT_MEMORY`, `CT_SWAP`,
`CT_ROOTFS`, `CT_STORAGE`, `TEMPLATE_STORE`, `CT_BRIDGE`, `CT_IP`, `CT_GATEWAY`,
`CT_PASSWORD`, `CT_SSHKEY`, `ADMIN_USER`, `ADMIN_PASSWORD`.

Beispiele:

```bash
# Standard: 4 vCPU, 4 GB RAM, 12 GB Disk, DHCP, Port 8793
bash install/transcribee.sh

# Größer für das large-Modell (6–8 GB RAM)
bash install/transcribee.sh --id 150 --memory 8192 --cores 6 --disk 24

# Statische IP
bash install/transcribee.sh --id 150 --ip 10.120.1.150/24 --gateway 10.120.1.1

# Nicht-interaktiv mit vorgegebenen Geheimnissen (nicht in Shell-History/Logs!)
ADMIN_PASSWORD='…' CT_PASSWORD='…' bash install/transcribee.sh --non-interactive --yes

# Update / Status / Reboot-Test / Deinstall
bash install/transcribee.sh --id 150 --update
bash install/transcribee.sh --id 150 --status
bash install/transcribee.sh --id 150 --reboot-test
bash install/transcribee.sh --id 150 --uninstall
```

## Ressourcen

| Lastprofil | vCPU | RAM | Disk |
|---|---|---|---|
| leicht (Stack + tiny/base-Modell, Test/kleine Dateien) | 2 | 2048–3072 MB | 10 GB |
| **Default** (small-Modell, normale Dateien) | **4** | **4096 MB** | **12 GB** |
| large-Modell / viele Uploads | 4–6 | 6144–8192 MB | 20–24 GB+ |

Der Worker läuft **CPU-only** (PyTorch aus dem `pytorch-cpu`-Index): Transkription ist
CPU-lastig, `tiny`/`base` gehen flott von der Hand, `small` ist der übliche Kompromiss,
`large` braucht deutlich mehr Zeit und RAM. Modelle werden erst beim ersten Auftrag nach
`/var/transcribee/models` (Docker-Volume `transcribee_models`) geladen.

## PWA, Offline & Mobile

- **Installierbar:** Manifest `Transcribee – Audio & Video transkribieren` (`short_name`
  `Transcribee`, `display: standalone`, `start_url`/`scope` `/`, Theme `#171717`, Icons
  192/512/maskable-512/apple-touch-icon-180). Apple-/Mobile-Meta-Tags werden injiziert.
- **Service Worker:** `deploy/pwa/sw.template.js` wird mit einer aus gepatchter
  `index.html` + Template berechneten Cache-Version (`transcribee-shell-<hash>`) nach
  `/opt/transcribee/pwa/sw.js` gerendert. Precacht werden App-Shell und fingerprinted
  JS/CSS/Font-Assets; Navigationen laufen network-first mit Cache-Fallback auf `/` oder
  eine klare Offline-HTML. **Nicht** gecacht werden `/api/*` und `/media/*`. Alte Shell-
  Caches werden beim Aktivieren gelöscht.
- **Online-Only mit klarer Meldung:** Transkription, Login, Bearbeitung und Mediendownload
  brauchen den Server. Offline zeigt die App-Shell ein deutliches Banner („Du bist offline“)
  samt Hinweis statt einer weißen Seite; sobald die Verbindung zurück ist, verschwindet
  es automatisch. Ein Offline-Deep-Link (z. B. `/about`) liefert ebenfalls die Shell.
- **Secure Context:** Service Worker und Offline-Cache funktionieren nur über **HTTPS**
  (z. B. Reverse-Proxy) oder `http://localhost` (SSH-Tunnel). Über reines LAN-HTTP
  (`http://<CT-IP>:8793`) sind Manifest, Icons und „Zum Home-Bildschirm“ verfügbar, der
  Service Worker registriert sich aber nicht – Offline-Shell bleibt dann aus.
- **Mobile-UI-Patches:** `overflow-x: clip`, Dialogbreite auf Viewport begrenzt, Datei-Input
  eingefasst, `select` 16 px (kein iOS-Zoom), Touch-Ziele ≥ 40 px, sichtbarer
  `:focus-visible`-Ring; ein Capture-Listener fängt `Tab` ab, weil Upstream `Tab` global als
  Play/Pause-Shortcut entführt.
- **Update-Sicherheit:** PWA-Dateien werden in bestehende Pfade geschrieben (Inode bleibt
  für Bind-Mounts gültig); bei `--update` werden `backend` und `worker` neu erstellt
  (`--force-recreate`) und der Installer prüft die Content-Types von `/`, Manifest,
  `sw.js` und Icons.

## Architektur im Container

```text
/opt/transcribee/
├── docker-compose.yml          # korrigierter Stack (Quelle: deploy/docker-compose.yml)
├── .env                        # HOST_PORT, POSTGRES_PASSWORD, SECRET_KEY (0600)
├── index-patched.html          # aus dem Backend-Image extrahierte + gepatchte index.html
├── pwa/
│   ├── manifest.webmanifest
│   ├── sw.js                   # aus sw.template.js mit Cache-Hash erzeugt
│   └── icons/                  # icon-192, icon-512, icon-maskable-512, apple-touch-icon-180
└── admin-credentials.txt       # Admin-Benutzer/Passwort (0600, nur Install/Resume)
/etc/systemd/system/transcribee.service
/root/transcribee-admin-credentials.txt  # Host-Kopie (0600)
/root/transcribee-root-password           # Host-Kopie Root-PW (0600)
```

- **systemd-Unit `transcribee.service`** (oneshot, `RemainAfterExit=yes`): startet
  `docker compose up -d --remove-orphans`, stoppt mit `docker compose down`.
- **Docker-Volumes:** `transcribee_postgres_data` (DB), `transcribee_storage` (Uploads),
  `transcribee_worker_token` (geteiltes Token Backend↔Worker), `transcribee_models`
  (Whisper-/SpeechBrain-Modelle).
- **Bind-Mounts:** `index-patched.html`, `pwa/manifest.webmanifest`, `pwa/sw.js`,
  `pwa/icons/` nach `/app/backend/public/…`; das Upstream-Image bleibt unangetastet.
- **Ports:** nur `0.0.0.0:8793` (bzw. `--port`) → 8000 im Backend-Container. DB und Redis
  sind nicht nach außen veröffentlicht.
- **Installer-Dateien:** Der Host-Installer lädt `install/transcribee-inner.sh`,
  `deploy/docker-compose.yml`, `deploy/transcribee.service` und die fünf PWA-Dateien
  (lokal aus dem Klon oder per GitHub Raw mit Cache-Buster) und pusht sie in den CT; dort
  läuft der Inner-Installer.
- **Fremd-CT-Schutz:** Vor Update/Status/Reboot/Uninstall wird im CT geprüft, ob
  `/opt/transcribee/docker-compose.yml` die Transcribee-Compose ist und der Hostname passt;
  sonst Abbruch mit klarer Meldung, ohne Container anzufassen.
- **Resume nach Teilinstallation:** Fehlt `/opt/transcribee/admin-credentials.txt`, legt ein
  erneuter `--update`-Lauf den Admin an, verifiziert den Login, schreibt die Host-
  Zugangsdatei und beendet mit „Teilinstallation fortgesetzt“.

## Nach der Installation

1. Im Browser `http://<CT-IP>:8793/login` öffnen.
2. Mit dem in der Zusammenfassung angezeigten Admin-Benutzer und Passwort einloggen.
3. **Login-Daten sofort ändern:** Benutzermenü oben rechts → „Change Password“. Danach ist
   die gespeicherte Datei `/root/transcribee-admin-credentials.txt` veraltet und sollte
   gelöscht oder aktualisiert werden.
4. Neue Benutzer legt der Admin im CT an:
   ```bash
   pct exec <CTID> -- bash -lc 'cd /opt/transcribee && docker compose exec -T backend transcribee-admin create_user --user name@example.com'
   ```
   (ohne `--password` wird ein Zufallspasswort generiert und ausgegeben; kein Selbst-Signup).
5. Datei hochladen → Modell wählen (`tiny`/`base`/`small`/`large`) → Transkription startet,
   Sprecher werden automatisch erkannt; danach im Editor korrigieren und exportieren.

### Betrieb hinter HTTPS-Reverse-Proxy

Die Web-UI nutzt WebSockets für die kollaborative Synchronisation
(`/api/v1/documents/sync/`). Bei einem Reverse-Proxy davor müssen WebSocket-Upgrade-Header
durchgereicht werden (`Upgrade`, `Connection: upgrade`). Für reines LAN reicht HTTP; für
PWA/Offline auf Handys sowie für Zugriff außerhalb des LANs ist HTTPS Pflicht. Der
Upstream-Editor ist derzeit überwiegend englischsprachig; Manifest und Offline-Banner sind
deutsch.

## Produktiv nutzen – Schritt für Schritt

### 1. Sicherheit & Netzwerk

- Nur Port `8793` (bzw. `--port`) ist im LAN erreichbar; DB (`5432`) und Redis (`6379`)
  sind nur im internen Docker-Netz. Keinen Port direkt ins Internet weiterleiten.
- Für Fernzugriff Reverse-Proxy mit TLS davor; WebSocket-Upgrade durchreichen. Alternativ
  VPN/WireGuard nutzen.
- Root-Passwort des CT und Admin-Passwort sind getrennt; beide werden verdeckt abgefragt
  oder zufällig erzeugt. Passwörter nie in Tickets/Chats/Logs kopieren.
- Wer die Web-UI als Netzwerkdienst anbietet, beachte die **AGPL-3.0** (Quellcode-Angebot,
  siehe „Rechtliches“).

### 2. Backup

**Vollbackup (empfohlen):** Container-Backup auf dem Proxmox-Host:

```bash
# Konsistent (Container kurz gestoppt) – bei viel Datenverkehr vorher Wartungsfenster
vzdump <CTID> --storage <backup-storage> --mode stop --compress zstd

# Oder Snapshot-Modus, wenn der Storage Snapshots unterstützt
vzdump <CTID> --storage <backup-storage> --mode snapshot --compress zstd
```

**Daten-Backup aus dem laufenden CT (ohne Modell-Volume, spart Platz):**

```bash
pct exec <CTID> -- bash -lc '
  cd /opt/transcribee
  mkdir -p /root/backup && chmod 700 /root/backup
  tar -czf /root/backup/transcribee-config-$(date +%F).tar.gz \
    .env docker-compose.yml admin-credentials.txt index-patched.html pwa
  docker run --rm -v transcribee_postgres_data:/db -v transcribee_storage:/storage \
    -v /root/backup:/backup alpine \
    tar -czf /backup/transcribee-volumes-$(date +%F).tar.gz -C / db storage
'
```

Die Docker-Volumes heißen `transcribee_postgres_data`, `transcribee_storage`,
`transcribee_worker_token`, `transcribee_models` (Modelle lassen sich neu laden und müssen
nicht zwingend gesichert werden). Für ein konsistentes PostgreSQL-Dump alternativ
`docker compose exec -T db pg_dump -U transcribee transcribee > /root/backup/db.sql`.

**Restore:**

1. Frischen Transcribee-CT mit dem Installer anlegen (oder vorhandenen CT weiterverwenden).
2. CT stoppen: `pct stop <CTID>`.
3. Volumes aus dem Backup wiederherstellen (Backup-Tar in das CT schieben und mit einem
   Alpine-Container in `transcribee_postgres_data` bzw. `transcribee_storage` entpacken)
   bzw. das komplette `vzdump`-Backup einspielen.
4. Konfigurationsdateien zurückkopieren, Rechte prüfen (`chmod 600 .env
   admin-credentials.txt`), CT starten und `systemctl start transcribee.service` (bzw.
   `--update` vom Host) ausführen; danach `--status` und Login testen.

### 3. Updates

```bash
bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/TranscribeeServer/main/install/transcribee.sh)" -- --id <CTID> --update
```

- Zieht die aktuellen Upstream-Images (`ghcr.io/bugbakery/transcribee:latest`,
  `…-worker:latest`, `postgres:18`, `redis:8`), schreibt Compose/Unit/PWA neu, behält
  `.env`, Volumes, Daten und den Admin-Benutzer. Bei Bedarf `--password`/`--admin-password`
  nur für eine fehlende Teilinstallation angeben.
- Vor großen Upstream-Sprüngen zuerst Backup (siehe 2.). Nach dem Update prüft der
  Installer Service, Backend-Health, PWA-Content-Types, Login und Worker-Verbindung.
- Logs: `/var/log/transcribee-install-*.log` (ohne Passwörter); bei Fehlern bleibt der CT
  zur Diagnose stehen.

### 4. Betrieb & Monitoring

```bash
# Host-seitig
bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/TranscribeeServer/main/install/transcribee.sh)" -- --id <CTID> --status

# Im CT
pct exec <CTID> -- bash -lc 'cd /opt/transcribee && docker compose ps && docker compose logs --tail=100 backend worker'
pct exec <CTID> -- journalctl -u transcribee -n 100 --no-pager
```

Achte auf genügend RAM/CPU: Unter starker Host-Überlast können Worker-Requests in
WebSocket-Keepalive-Timeouts laufen und retryen; sie laufen danach meist weiter durch,
brauchen aber länger. Für große Dateien `small`/`large` und mehr vCPU/RAM einplanen.

### 5. Löschen/Deinstallieren

```bash
# Nur stoppen (CT bleibt erhalten)
pct stop <CTID>

# Endgültig: stoppt und löscht den Transcribee-CT samt Volumes (vorher Backup!)
bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/TranscribeeServer/main/install/transcribee.sh)" -- --id <CTID> --uninstall
# nicht-interaktiv:
... -- --id <CTID> --uninstall --yes --non-interactive
```

Der Installer prüft vorher, dass der Container wirklich zur Transcribee-Installation gehört,
und verweigert das Löschen fremder CTs. Das Löschen entfernt auch die Docker-Volumes
(Uploads, Transkripte, Modelle, DB) – ein Backup ist danach nicht mehr möglich.

## Update / Status / Reboot / Deinstall

```bash
# Update: neue Images ziehen, Compose/Unit/PWA aktualisieren, .env + Volumes bleiben
bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/TranscribeeServer/main/install/transcribee.sh)" -- --id <CTID> --update

# Status
... -- --id <CTID> --status

# Reboot-Test (CT rebooten, Service/HTTP/Worker erneut prüfen)
... -- --id <CTID> --reboot-test

# Deinstallieren (fragt nach; nicht-interaktiv mit --yes)
... -- --id <CTID> --uninstall
```

Ohne `--update` auf einem bestehenden CT erkennt der Installer die Instanz und startet den
Update-Pfad (Idempotenz). `--update` ohne `--id` findet den CT über den Hostnamen
`transcribee`. Nach einem abgebrochenen Install (z. B. Health-Timeout unter hoher Host-Last)
genügt ein erneuter `--update`-Lauf: Vorhandenes bleibt erhalten, fehlende Admin-Anlage und
Login-Verifikation werden nachgeholt.

## Tests

Lokal (ohne Proxmox):

```bash
bash -n install/transcribee.sh install/transcribee-inner.sh harness/run.sh
shellcheck -S warning install/transcribee.sh install/transcribee-inner.sh harness/run.sh
python3 -m py_compile harness/ui_check.py
bash harness/run.sh
```

- **Mock-Harness:** `bash harness/run.sh` → **285/285 grün** (gemockte Proxmox-/Docker-
  Umgebung). Abgedeckt: Hilfe/Argumente inkl. `$0`-Fallback/`--`/Copy-Paste-Anführungs-
  zeichen, Template-Archfilter, Storage-Auto-Wahl inkl. Reserve-Regel und `--force-storage`,
  Template-Download, frischer Install, Compose/PWA-Dateien, onboot-Verifikation,
  Passwortregeln/Secret-Dateien/keine Passwörter in Logs, Login-Verifikation, Worker-,
  Backend- und HTTP-Fehler, One-Liner-Asset-Download, Idempotenz/Update mit Hash-
  Vergleich und `--force-recreate backend worker`, Resume nach Teilinstallation, Fremd-CT-
  Schutz, Status, Reboot-Test gut/kaputt, `pct create`-Fehlerkette, apt-Lock-Retry,
  Uninstall, Update auf nicht existierenden CT, realistische Ressourcen-Summary.
- **UI-/PWA-/Offline-Check:** `python3 harness/ui_check.py` (Playwright/Chromium) mit
  `BASE_URL`, optional `LOCAL_BASE` (localhost-Tunnel für Secure Context), `SHOTS_DIR`,
  `PREVIEW_DIR`, `PREVIEW_PATH`, `ADMIN_USER`, `ADMIN_PASSWORD`, `DOCUMENT_ID`.

**Real auf Proxmox VE 9.1.1 getestet (2027-01-01, ProxSmartHome 10.120.1.11, Commit
`b323688`):**

- **CT 130 `transcribee` @ `http://10.120.1.152:8793`**, unprivileged, `onboot: 1`,
  Features `nesting=1,keyctl=1`, Storage `local` (12 GB; Auto-Wahl wegen Thin-Pool-Reserve),
  4 vCPU / 4096 MB RAM / 2048 MB Swap.
- **Fresh-Install-Ablauf:** Der erste Lauf des veröffentlichten One-Liners auf CT 130
  lief unter extremer Host-Last (Load ~57) in ein Health-Timeout (Exit 1, bekannte
  Überlast-Grenze; Healthchecks/Start-Retries wurden daraufhin großzügiger). Der per
  veröffentlichtem One-Liner gestartete **Resume-Lauf** (`--update --id 130
  --non-interactive`) beendete die Teilinstallation mit **Exit 0**, legte `admin` an,
  verifizierte den Login und meldete den Worker verbunden. Frühere Runde 2026-12-21:
  Frischer Install (CT 113, Commit `13adc7f`) lief mit Exit 0 durch.
- **Update-Test (finaler Commit `b323688` über den veröffentlichten One-Liner):**
  **Exit 0**, `.env`-SHA-256 `a14d2e86…` und `admin-credentials.txt`-SHA-256 `84440f6b…`
  unverändert, `backend`/`worker` neu erstellt, PWA-Content-Types geprüft
  (`/` HTML, Manifest `application/manifest+json`, `sw.js` JavaScript, Icons `image/png`),
  Service Worker Cache `transcribee-shell-b05da33221f7`.
- **Reboot-Test** (`--reboot-test` über denselben veröffentlichten One-Liner): **Exit 0**,
  IP `10.120.1.152` unverändert, systemd aktiv, HTTP 200, alle vier Container laufen,
  PWA-Ressourcen erreichbar, Demo-Dokument „Beispiel-Interview: Stadtbibliothek Nord“
  (fiktive Testdaten, per API angelegt) blieb erhalten.
- **Demo-Transkription:** Deutsche TTS-Testdatei (16 s) → `REENCODE` + `TRANSCRIBE`
  `COMPLETED`; unter Host-Überlast kam es zu Worker-Retries (WebSocket-Keepalive-Timeout),
  danach war das Transkript vollständig vorhanden.
- **Status:** `--status` **Exit 0**, Service aktiv, Container `backend db redis worker`,
  HTTP `200`, Admin-Benutzer vorhanden.
- **UI-/PWA-/Offline-Check:** **0 Probleme** / 102 OK-Prüfungen – Mobile 320/360/375/390/
  414/430 px, Tablet/Desktop 768/1024/1280/1440/1920 px, Routen `/login`, `/`, `/new`,
  `/about`, `/document/<id>`, Änderungs-Modal, sichtbarer Fokus, PWA-HTML/Manifest/Icons
  mit korrekten Content-Types, Service Worker aktiv + Shell-/Asset-Cache, keine API-/
  Mediendaten im Cache, Offline-Reload und Offline-Deep-Link mit Banner, Banner verschwindet
  online. Vorschaubilder `docs/preview.png` (1440×900) und `docs/preview-mobile.png`
  (390×844) stammen aus dieser Live-UI (fiktive Daten).
- **Secret-Hygiene:** Passwörter nicht in `/var/log/transcribee-install-*.log`; Root-PW
  und Admin-PW nur in 0600-Dateien; nicht-interaktive Ausgabe verweist nur auf Dateipfade.

## Aufbau & Erweiterung

```text
TranscribeeServer/
├── install/
│   ├── transcribee.sh          # Host-Installer: CLI, Storage-Wahl, pct create, Updates, Summary
│   └── transcribee-inner.sh    # Läuft im CT: apt/Docker, Compose, UI-Patch, PWA, Admin, Login-Check
├── deploy/
│   ├── docker-compose.yml      # korrigierter Stack inkl. PWA-Bind-Mounts und Healthchecks
│   ├── transcribee.service     # systemd-Unit im CT
│   └── pwa/
│       ├── manifest.webmanifest
│       ├── sw.template.js      # Service-Worker-Vorlage mit __CACHE_VERSION__
│       └── icons/              # vom Upstream-Logo abgeleitete PNG-Icons (AGPL-3.0)
├── harness/
│   ├── run.sh                  # Mock-Harness (285 Assertions)
│   └── ui_check.py             # Playwright: Layout, A11y, PWA, Service Worker, Offline, Previews
├── docs/preview*.png           # echte Live-Screenshots
├── THIRD_PARTY_NOTICES.md      # Herkunft/Lizenzen der Drittkomponenten
├── LICENSE                     # MIT (nur Installer/Skripte, nicht Upstream-App)
└── README.md
```

**UI-Patch erweitern:** In `install/transcribee-inner.sh` die CSS-Regeln in `UI_FIX_CSS`
bzw. Tags in `PWA_BODY_TAGS` anpassen. `prepare_ui_patch` extrahiert `index.html` aus dem
Backend-Image, injiziert die Blöcke per `awk` und prüft die Marker (`lv-mobile-fix`,
`viewport-fit=cover`, `manifest.webmanifest`, `lv-offline`, `serviceWorker`), damit ein
Upstream-Refactor nicht still bricht. Danach `harness/run.sh` (Marker/Compose-Tests) und
`harness/ui_check.py` gegen die Live-Instanz laufen lassen.

**PWA ändern:** Manifest/Template/Icons unter `deploy/pwa/` bearbeiten; die
Cache-Version wird automatisch aus `index-patched.html` + `sw.template.js` berechnet.
Neue PWA-Dateien müssen in `ASSET_FILES` (`install/transcribee.sh`), in den Bind-Mounts
(`deploy/docker-compose.yml`) und in `install_files()`/`prepare_ui_patch()`
(`install/transcribee-inner.sh`) ergänzt werden. Wichtig: Dateien in bestehende Pfade
schreiben (Bind-Mount-Inodes), bei Updates `backend`/`worker` neu erstellen und
`verify_web_assets` erweitern.

**Installer-Test erweitern:** Neues Szenario in `harness/run.sh` mit den vorhandenen Mocks
(`mock-pct`, `mock-docker`, `mock-curl`, `mock-systemctl`, …) und Assertions
(`assert_out`, `assert_no_out`, `assert_docker`, `assert_calls`, `assert_file`) ergänzen.
Nach jeder Änderung: `bash -n`, `shellcheck -S warning`, `bash harness/run.sh`, dann
committen/pushen und **den veröffentlichten Raw-One-Liner** auf Proxmox testen (Install/
Update/Status/Reboot/UI/PWA), bevor ein Release als fertig gilt.

## Bekannte Stolpersteine

- **CPU-only Worker:** GPU-Beschleunigung ist im Upstream-Worker nicht supported (PyTorch
  CPU-Index, keine CUDA-Gerätewahl im Code). Für große Dateien `large` meiden oder mehr vCPU
  geben; `small` ist der Standard-Kompromiss.
- **Erster Auftrag lädt Modelle:** Der Worker braucht beim ersten Job Internetzugang zu
  HuggingFace (Whisper-Modell + `speechbrain/spkrec-ecapa-voxceleb`); danach liegt alles im
  Volume `transcribee_models`. Ohne Internet bleibt der Job fehlgeschlagen/ausstehend.
- **Host-Überlast:** Auf einem stark ausgelasteten Proxmox-Host (viele parallele CTs/I/O)
  kann der Backend-Start länger als erwartet dauern und der Worker kann in WebSocket-
  Keepalive-Timeouts laufen. Der Installer hat Retries und großzügige Healthchecks; ggf.
  `--update` zur Resume-Nutzung erneut starten, Host-Last senken oder mehr vCPU/RAM geben.
  Der Worker wiederholt Transkriptions-Tasks automatisch.
- **Concurrent Editing:** Upstream hat bekannte Performance-Probleme beim gleichzeitigen
  Bearbeiten (Issue #380); das Backend läuft außerdem nur mit einem uvicorn-Worker.
- **Admin-Passwort bei Update/Löschen:** `--update` legt keinen neuen Admin an und ändert
  kein Passwort; es gilt weiter das beim Install gesetzte. Nach Passwortänderung im UI ist
  `/opt/transcribee/admin-credentials.txt` bzw. die Host-Kopie veraltet.
- **Kein Selbst-Signup:** Benutzer werden vom Admin per `transcribee-admin create_user`
  im Backend-Container angelegt.
- **Upstream-UI englisch:** Die Oberfläche stammt aus dem Upstream-Image; Manifest,
  Offline-Banner und Patch-Texte sind deutsch.
- **PWA/Offline nur mit HTTPS oder localhost:** LAN-HTTP erlaubt Manifest/Icons/Home-Screen
  (je nach Browser), aber keinen Service Worker/Offline-Cache. Für Handys im WLAN HTTPS-
  Reverse-Proxy im CT oder per Host einrichten.
- **Storage auf Proxmox:** Auf dem getesteten Host war `local-lvm` stark belegt; die
  Reserve-Regel wählt dann automatisch `local` (dir). `--force-storage` kann den Host
  volllaufen lassen – nur mit Backup nutzen.
- **LXC-Features:** Docker braucht `nesting=1,keyctl=1` (setzt der Installer). Unprivileged
  ist Default; keine Kernel-Module/GPU-Passthrough möglich (dafür wäre eine VM nötig).
- **Upstream-Tab-Shortcut:** Die Upstream-UI belegt `Tab` global als Play/Pause und
  verhindert sonst Fokus-Navigation; der Installer fängt `Tab` per Capture-Listener ab.
  Ändert Upstream das Verhalten, prüft `ui_check.py` den Fokus erneut.
- **AGPL-3.0 (Upstream):** Für interne/private Nutzung unkritisch; wer die Web-UI öffentlich
  als Dienst anbietet, muss den Quellcode (inkl. eigener Änderungen) bereitstellen.

## Rechtliches

- **Lizenz Installer:** Der Installer selbst (Skripte, Compose-Vorlage, PWA-Vorlage, Harness,
  Doku) steht unter **MIT**, siehe [LICENSE](LICENSE). Die Upstream-Anwendung
  `bugbakery/transcribee` wird unverändert als Container-Image bezogen und steht unter
  **AGPL-3.0**; die aus dem Upstream-Logo erzeugten Icons sind davon abgeleitet. Bei
  Netzwerkbereitstellung der Web-UI ist der entsprechende Quellcode (Upstream + eigene
  Änderungen) den Nutzern zugänglich zu machen; dieses Repository veröffentlicht Installer,
  Compose-Datei, PWA-Vorlage und UI-Patch vollständig.
- **Drittkomponenten:** Herkunft und Lizenzen von transcribee, Docker, PostgreSQL, Redis,
  Debian-Template und Abhängigkeiten sind in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)
  aufgeführt. `redis:8` steht unter RSALv2/SSPLv1/AGPLv3 (Docker Official Image); für
  interne Nutzung unkritisch, Weitergabe/Anpassung bitte Lizenz beachten.
- **Datenschutz:** Der Betrieb ist vollständig self-hosted; Installer und Web-UI enthalten
  kein Analytics, keine Tracker, keine externen CDNs/Schriften. Hochgeladene Audio-/Video-
  dateien, Transkripte, Benutzer- und Zugangsdaten liegen ausschließlich in den lokalen
  Docker-Volumes und in `/opt/transcribee` im CT. Eine externe Verbindung entsteht nur,
  wenn der Worker beim ersten Auftrag Modelle von HuggingFace lädt (bzw. wenn das
  Upstream-Image/OS Updates bezieht). Backups können personenbezogene Daten enthalten –
  Zugriff schützen und Aufbewahrungsfristen beachten; als Betreiber ist man für DSGVO-
  Pflichten (Auskunft, Löschung, Auftragsverarbeitung, Zugriffsprotokolle) selbst
  verantwortlich.
- **Haftung:** Die Skripte werden ohne Gewähr bereitgestellt (MIT). Vor Einsatz auf
  Produktivsystemen Backup/Snapshot anlegen und auf einem Test-CT verifizieren. Diese
  Hinweise sind keine Rechtsberatung.

## Lizenz

Siehe [LICENSE](LICENSE) (MIT für den Installer). Das installierte Upstream-Projekt
`bugbakery/transcribee` steht unter **AGPL-3.0**; die Container-Images werden unverändert von
`ghcr.io/bugbakery/*` gezogen. Details zu Drittkomponenten: [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
