# TranscribeeServer

Einzeiler-Installer im Stil der [Proxmox VE Helper-Scripts](https://community-scripts.github.io/ProxmoxVE)
für **[transcribee](https://github.com/bugbakery/transcribee)** (AGPL-3.0) – selbst gehostete
Audio-/Video-Transkription mit kollaborativem Editor.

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
  4. Healthchecks für Backend und Postgres, `restart: unless-stopped` für alle Dienste.
  5. **Mobile-CSS-Patch:** Die Upstream-UI hat auf schmalen Displays zwei Überläufe (Login-Dialog
     mit festen 384 px, verstecktes Datei-Input auf `/new`). Der Installer extrahiert die
     `index.html` aus dem Backend-Image, injiziert einen kleinen CSS-Fix (Dialog auf Viewport
     begrenzen, Datei-Input einfassen, `overflow-x: clip`) und bind-mountet die gepatchte Datei
     nach `/app/backend/public/index.html` – das Image selbst bleibt unverändert.
- **Automatischer Admin-Benutzer:** `admin` mit Zufallspasswort (oder `--admin-user` /
  `--admin-password`), Zugangsdaten in `/opt/transcribee/admin-credentials.txt` (0600) im CT
  und `/root/transcribee-admin-credentials.txt` auf dem Host.
- **Selbstverifikation:** systemd-Service aktiv, HTTP `GET /api/v1/config/` = 200, alle vier
  Container laufen, Worker hat sich beim Backend gemeldet (`worker.last_seen` in Postgres).
- **Idempotent:** erneuter Lauf auf bestehendem CT startet ein Update (Images ziehen, Compose
  neu schreiben, `.env`/Volumes/Daten bleiben); `--update`, `--status`, `--reboot-test`,
  `--uninstall`, `--dry-run`, `--debug`.
- **Storage-Auto-Wahl:** Thin-Pools (`lvmthin`/`zfs`/`btrfs`) nur mit Reserve (25 %, min. 5 GB),
  sonst `dir`/`lvm` mit mindestens 1 GB Luft; sonst Abbruch vor `pct create`.
- **Keine Secrets im Repo**, App läuft nicht als root, nur ein Port wird im LAN veröffentlicht.

## Einzeiler

Auf dem **Proxmox-Host** als root:

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/TranscribeeServer/main/install/transcribee.sh)"
```

Mit Optionen (direkt hinter dem schließenden Anführungszeichen):

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/TranscribeeServer/main/install/transcribee.sh)" -- --id 150 --port 8793 --memory 4096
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
- Empfohlen: **≥ 16 GB** freien Storage für die Installation (12 GB Default reichen für OS,
  Images und kleine Modelle; bei Uploads/`large`-Modell per `--disk 20`/`24` vergrößern)
- Kein GPU-Passthrough nötig – der Worker ist CPU-only (faster-whisper); GPU wird vom
  Upstream-Image nicht unterstützt.

## Usage

```text
bash transcribee.sh [OPTIONEN]

  --id ID              Container-ID (Default: nächste freie ID via pvesh)
  --hostname NAME      Hostname (Default: transcribee)
  --port PORT          HTTP-Port der Web-UI (Default: 8793)
  --cores N            vCPU (Default: 4)
  --memory MB          RAM in MB (Default: 4096)
  --swap MB            Swap in MB (Default: 2048)
  --disk GB            Disk in GB (Default: 12)
  --storage NAME       Storage (Default: auto – Thin-Pool mit Reserve, sonst dir)
  --template-store N   Template-Storage (Default: local)
  --bridge NAME        Netzwerk-Bridge (Default: vmbr0)
  --ip CIDR            Statische IP, z. B. 10.120.1.150/24 (Default: DHCP)
  --gateway IP         Gateway (bei statischer IP)
  --password PW        Root-Passwort des CT (Default: zufällig)
  --sshkey PATH        SSH-Public-Key für root
  --admin-user NAME    Admin-Benutzer der Web-UI (Default: admin)
  --admin-password PW  Admin-Passwort (Default: zufällig)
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

Beispiele:

```bash
# Standard: 4 vCPU, 4 GB RAM, 12 GB Disk, DHCP, Port 8793
bash install/transcribee.sh

# Größer für das large-Modell (6–8 GB RAM)
bash install/transcribee.sh --id 150 --memory 8192 --cores 6 --disk 24

# Statische IP
bash install/transcribee.sh --id 150 --ip 10.120.1.150/24 --gateway 10.120.1.1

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

## Architektur im Container

```
/opt/transcribee/docker-compose.yml    # korrigierter Stack (Quelle: deploy/docker-compose.yml)
/opt/transcribee/.env                  # HOST_PORT, POSTGRES_PASSWORD, SECRET_KEY (0600)
/opt/transcribee/admin-credentials.txt # Admin-Benutzer/Passwort (0600, nur Install)
/etc/systemd/system/transcribee.service
```

- **systemd-Unit `transcribee.service`** (oneshot, `RemainAfterExit=yes`): startet
  `docker compose up -d --remove-orphans`, stoppt mit `docker compose down`.
- **Docker-Volumes:** `transcribee_postgres_data`, `transcribee_storage` (Uploads),
  `transcribee_worker_token` (geteiltes Token Backend↔Worker), `transcribee_models`
  (Whisper-/SpeechBrain-Modelle).
- **Ports:** nur `0.0.0.0:8793` (bzw. `--port`) → 8000 im Backend-Container. DB und Redis sind
  nicht nach außen veröffentlicht.
- **Installer-Dateien:** Der Host-Installer lädt `install/transcribee-inner.sh`,
  `deploy/docker-compose.yml` und `deploy/transcribee.service` (lokal aus dem Klon oder per
  GitHub Raw mit Cache-Buster) und pusht sie in den CT; dort läuft der Inner-Installer.

## Nach der Installation

1. Im Browser `http://<CT-IP>:8793/login` öffnen.
2. Mit dem in der Zusammenfassung angezeigten Admin-Benutzer und Passwort einloggen.
3. **Login-Daten sofort ändern** (die Passwörter stehen im Klartext in der Installationsausgabe
   und in `/root/transcribee-admin-credentials.txt` auf dem Host).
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
durchgereicht werden (`Upgrade`, `Connection: upgrade`). Für reines LAN reicht HTTP.

## Update / Status / Reboot / Deinstall

```bash
# Update: neue Images ziehen, Compose/Unit aktualisieren, .env + Volumes bleiben
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/TranscribeeServer/main/install/transcribee.sh)" -- --id <CTID> --update

# Status
... -- --id <CTID> --status

# Reboot-Test (CT rebooten, Service/HTTP/Worker erneut prüfen)
... -- --id <CTID> --reboot-test

# Deinstallieren (fragt nach; nicht-interaktiv mit --yes)
... -- --id <CTID> --uninstall
```

Ohne `--update` auf einem bestehenden CT startet der Installer automatisch den Update-Pfad
(Idempotenz). `--update` ohne `--id` findet den CT über den Hostnamen `transcribee`.

## Tests

- `bash -n install/transcribee.sh install/transcribee-inner.sh`
- `shellcheck -S warning install/transcribee.sh install/transcribee-inner.sh`
- **Mock-Harness:** `bash harness/run.sh` → **145/145 grün** (gemockte Proxmox-/Docker-Umgebung:
  Hilfe/Argumente, Storage-Auswahl inkl. Reserve-Regel, Template-Download, frischer Install,
  Admin-Anlage/-Existenz, One-Liner-Asset-Download, Idempotenz/Update mit Hash-Vergleich,
  Update per Hostname, Status, Reboot-Test gut/kaputt, Worker-/Backend-/HTTP-Fehler,
  `pct create`-Fehlerkette, Uninstall, Update auf nicht existierenden CT).
- **Mobile-UI-Check:** `harness/ui_check.py` (Playwright/Chromium, 320–430 px, Login + Home + /new) → 0 Probleme nach CSS-Patch.

**Real auf Proxmox VE 9.1.1 getestet (2026-12-21, ProxSmartHome 10.120.1.11, Installer-Commit `13adc7f`):**
- Frischer Install über den veröffentlichten One-Liner
  (`raw.githubusercontent.com/HatchetMan111/TranscribeeServer/main/install/transcribee.sh`) → **Exit 0**
- CT **113** `transcribee` @ **10.120.1.173:8793**, unprivileged, `onboot: 1`,
  Features `nesting=1,keyctl=1`, Storage `local` (12 GB; Auto-Wahl wegen Thin-Pool-Reserve),
  4 vCPU / 4096 MB RAM
- `systemctl is-active transcribee` = **active**; `GET /api/v1/config/` = **200**;
  Container `backend worker db redis` laufen; Worker-`last_seen` aktuell
- **Transkriptions-Test:** 1-s-WAV, Modell `tiny`, Sprache `de` → `REENCODE`, `TRANSCRIBE`,
  `IDENTIFY_SPEAKERS` alle `COMPLETED` (Worker lud das Modell ins Volume)
- **Reboot-Test** (`--reboot-test` über denselben One-Liner): nach Timeout-Fix (`13adc7f`,
  systemd-Wartezeit bis 180 s auf belastetem Host) **Exit 0**, Service wieder `active`,
  HTTP `200`, Container laufen, IP unverändert
- **Update-Test** (`--update` über denselben One-Liner): **Exit 0**, `.env` und
  `admin-credentials.txt` SHA-256 unverändert, Images neu gezogen, Service + HTTP grün
- **UI-Mobile-Check:** 0 Probleme bei 320 / 360 / 375 / 390 / 414 / 430 px (Login, Home, `/new`)
- Logs auf dem Host: `/root/transcribee-live-install.log`, `-reboot2.log`, `-update.log`

## Bekannte Stolpersteine

- **CPU-only Worker:** GPU-Beschleunigung ist im Upstream-Worker nicht supported (PyTorch
  CPU-Index, keine CUDA-Gerätewahl im Code). Für große Dateien `large` meiden oder mehr vCPU
  geben; `small` ist der Standard-Kompromiss.
- **Erster Auftrag lädt Modelle:** Der Worker braucht beim ersten Job Internetzugang zu
  HuggingFace (Whisper-Modell + `speechbrain/spkrec-ecapa-voxceleb`); danach liegt alles im
  Volume `transcribee_models`.
- **Concurrent Editing:** Upstream hat bekannte Performance-Probleme beim gleichzeitigen
  Bearbeiten (Issue #380); das Backend läuft außerdem nur mit einem uvicorn-Worker.
- **Admin-Passwort bei Update:** `--update` legt keinen neuen Admin an und ändert kein
  Passwort; es gilt weiter das beim Install gesetzte.
- **Storage auf ProxSmartHome:** `local-lvm` ist stark belegt; die Reserve-Regel wählt dann
  automatisch `local` (dir) – das ist beabsichtigt. Bei wenig Platz `--disk` anpassen oder
  vorher aufräumen.
- **AGPL-3.0 (Upstream):** Für interne/private Nutzung unkritisch; wer die Web-UI öffentlich
  als Dienst anbietet, muss den Quellcode (inkl. eigener Änderungen) bereitstellen.
- **LXC-Features:** Docker braucht `nesting=1,keyctl=1` (setzt der Installer). Unprivileged
  ist Default; keine Kernel-Module/GPU-Passthrough möglich (dafür wäre eine VM nötig).

## Lizenz

Der Installer selbst steht unter MIT (siehe [LICENSE](LICENSE)). Das installierte Upstream-Projekt
`bugbakery/transcribee` steht unter **AGPL-3.0**; die Container-Images werden unverändert von
`ghcr.io/bugbakery/*` gezogen.
