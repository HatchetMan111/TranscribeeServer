# Drittkomponenten & Herkunft

Dieses Repository (`HatchetMan111/TranscribeeServer`) enthält Installer-, Compose- und
Hilfsdateien für den Betrieb von **transcribee**. Der Installer steht unter MIT
(siehe [LICENSE](LICENSE)).

## Upstream-Anwendung

| Komponente | Version/Quelle | Lizenz | Hinweis |
|---|---|---|---|
| transcribee (Web-App, Backend, Worker) | `bugbakery/transcribee`, Images `ghcr.io/bugbakery/transcribee:latest` und `ghcr.io/bugbakery/transcribee-worker:latest` | **AGPL-3.0** | Wird unverändert als Container-Image gezogen. Der Installer ändert das Image nicht, sondern bind-mountet eine angepasste `index.html` (CSS-Fix, PWA-Tags, Offline-Banner) und eine Service-Worker-Datei darüber. |
| transcribee-Logo (`frontend/assets/logo.svg`) | aus dem Upstream-Repository | **AGPL-3.0** | Grundlage für die PNG-Icons unter `deploy/pwa/icons/` (192/512/maskable/180); keine offizielle Marke, nur das Upstream-Logo für die eigene Installation. |
| Laufzeit-Abhängigkeiten im Backend/Worker | fastapi, uvicorn, sqlmodel, faster-whisper, CTranslate2, PyTorch (CPU), SpeechBrain, spectralcluster u. a. | überwiegend MIT/BSD/Apache-2.0 | Lizenzliste wird vom Upstream unter `/LICENSES.md` in der Web-UI verlinkt; enthalten in den Upstream-Images. |

**AGPL-3.0-Hinweis:** Wer die Web-UI über ein Netzwerk bereitstellt, muss den
entsprechenden Quellcode (Upstream **und** eigene Änderungen) den Nutzern zugänglich
machen. Dieses Repository stellt Installer, Compose-Datei und UI-Patch vollständig
öffentlich bereit; die Upstream-Images stammen unverändert von
<https://github.com/bugbakery/transcribee>.

## Infrastruktur-Komponenten (Docker)

| Komponente | Quelle | Lizenz |
|---|---|---|
| Docker Engine / Docker CLI / containerd / Buildx / Compose-Plugin | offizielles Docker-Apt-Repo (`download.docker.com`) | Apache-2.0 bzw. Open-Source-Bestandteile von Docker/containerd |
| PostgreSQL 18 | `postgres:18` (Docker Official Image) | PostgreSQL License |
| Redis 8 | `redis:8` (Docker Official Image) | Tri-Lizenz: RSALv2 / SSPLv1 / AGPLv3 |
| Debian 12 LXC-Template | Proxmox-Template-Store (`debian-12-standard`) | Debian Free Software Guidelines / diverse freie Lizenzen |

## Installer-Abhängigkeiten auf dem Proxmox-Host

Verwendet ausschließlich Werkzeuge, die Proxmox VE mitbringt (`pct`, `pvesh`, `pvesm`,
`pveam`, `qm`, `openssl`, `curl`, `awk`, `sed`, `jq` im Container über apt). Es werden
keine fremden Binaries gebündelt oder aus unsicheren Quellen geladen.

## Keine Telemetrie / keine externen Dienste

Der Installer und die Web-UI enthalten kein Analytics, keine Tracker und keine externen
CDNs/Schriften. Der Worker lädt Modelle beim ersten Auftrag von HuggingFace
(`faster-whisper`-Modell und `speechbrain/spkrec-ecapa-voxceleb`), sofern nicht bereits
im Docker-Volume `transcribee_models` vorhanden. Danach läuft die Transkription lokal.
