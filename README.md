# 📚 BookWormServer

Ein LXC für die eigenen **Audible**-Hörbücher: Bibliothek mit dem deutschen Konto
anmelden, alles herunterladen und DRM-frei als **M4B/MP3** ablegen – plus ein
**Dateibrowser**, mit dem du die fertigen Bücher direkt aus dem Browser auf den
Rechner ziehen kannst.

| Dienst | Port | Zweck |
|---|---|---|
| [bookworm-arr](https://github.com/mottipython/bookworm-arr) | `8484` | Audible-Login, Shelf, „Bust 'em all out!“, Watcher, M4B/MP3 |
| [dufs](https://github.com/sigoden/dufs) | `8081` | Dateibrowser: Ordner ansehen, Dateien/Ordner als ZIP herunterladen, WebDAV |

Docker läuft **im LXC** (unprivileged, `nesting=1,keyctl=1`) mit den offiziellen
Images – kein Build im Container. Das ist derselbe Stack wie beim Upstream,
nur fertig eingerichtet.

> **Rechtlicher Hinweis:** Nur für selbst gekaufte Hörbücher aus dem eigenen
> Konto. Das Entfernen von DRM ist in Deutschland eine Grauzone (§ 95a UrhG).
> Keine Weitergabe der Dateien.

---

## One-Liner

Auf dem Proxmox-Host als root:

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/BookWormServer/main/install/bookworm.sh)"
```

Mit Optionen (hinter dem schließenden Anführungszeichen):

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/BookWormServer/main/install/bookworm.sh)" --media-path /mnt/hoerbuecher --id 140
```

Das Script legt einen Debian-LXC an, installiert Docker CE + Compose, schreibt
`/opt/bookworm/docker-compose.yml` und `.env`, lädt die Images, startet den
Stack, prüft beide Web-Us und richtet `bookworm.service` für den Autostart ein.

## Ressourcen

| Lastprofil | vCPU | RAM | Root-Disk |
|---|---|---|---|
| Standard (dieser Stack) | 2 | 2048 MB | 8 GB |
| Viele Bücher gleichzeitig konvertieren | 2–4 | 2048–4096 MB | 8 GB + Medien-Mount |

Die Hörbücher gehören **nicht** in die Root-Disk. Siehe nächster Abschnitt.

## Speicher: Hörbücher auf einen großen Datenträger

`local-lvm` auf dem Host ist schnell voll (bei mir zuletzt ~85 %). Ein
Hörbuch belegt 200–600 MB; 100 Titel sind 30–60 GB. Deshalb:

```bash
... --media-path /mnt/hoerbuecher
```

Der Installer bindet den Host-Ordner als `mp0` nach `/mnt/audiobooks`
(`backup=0`, damit Backups nicht explodieren). Die `.aax`-Zwischendownloads
landen in `/mnt/audiobooks/.bookworm-downloads` – derselbe große Datenträger.
Der Ordner wird im Dateibrowser ausgeblendet.

Ohne `--media-path` landet alles im Container. Bei 8 GB Root-Disk reicht das
nur für eine Handvoll Bücher.

Nachträglich einen Mount hinzufügen (Container stoppen, `mp0` setzen, starten):

```bash
pct stop <CTID>
pct set <CTID> -mp0 /mnt/hoerbuecher,mp=/mnt/audiobooks,backup=0
pct start <CTID>
```

Danach in `/opt/bookworm/.env` `MEDIA_DIR` und `DOWNLOAD_DIR` anpassen und
`docker compose up -d` ausführen.

## Nach der Installation

1. `http://<CT-IP>:8484` öffnen und **zuerst ein Passwort** (mind. 10 Zeichen)
   setzen. Es gibt keinen Default – bis dahin ist die Seite offen.
2. **Library card**: Store `de` wählen, **Sign me in**, im neuen Tab bei
   Amazon anmelden (2FA im Amazon-Tab erledigen).
3. Du landest auf einer **Fehlerseite** – das ist normal. Die komplette Adresse
   kopieren, zurück ins Bookworm-Fenster einfügen, **Done, let me in**.
4. **Shelf** → **Show me my books!** → Bücher markieren → **Bust 'em all out!**
   (holt und konvertiert alles) oder **Grab the new stuff** (nur Neues).
5. Der **Watcher** prüft alle paar Stunden selbst auf neue Bücher.
6. **Dateibrowser**: `http://<CT-IP>:8081`, Login `admin` + das generierte
   Passwort aus der Installer-Zusammenfassung. Das Passwort steht auch in
   `/opt/bookworm/.env` (`FILES_PASS`). Ordner lassen sich als ZIP laden,
   WebDAV funktioniert unter derselben Adresse.

### Passwort vergessen?

```bash
pct exec <CTID> -- docker exec bookworm bookworm-arr --reset-password
pct exec <CTID> -- docker restart bookworm
```

Das neue Passwort wird einmal ausgegeben; danach im UI unter **Gear up** ändern.

## Audiobookshelf (optional)

Bookworm hat selbst eine Bibliotheks-UI und einen Player. Wer zusätzlich eine
klassische Hörbuch-Mediathek mit Apps will, installiert Audiobookshelf über das
offizielle Community-Script in einem **eigenen** LXC:

```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/community-scripts/ProxmoxVE/main/ct/audiobookshelf.sh)"
```

Danach denselben Host-Ordner in den ABS-LXC binden:

```bash
pct set <ABS-CTID> -mp0 /mnt/hoerbuecher,mp=/audiobooks,backup=0
```

In Audiobookshelf `/audiobooks` als Bibliothek hinzufügen. Bookworm kann ABS
sogar nach jedem Lauf anstoßen (Gear up → Audiobookshelf-URL + API-Token).

## Optionen

```
--id ID             Container-ID (Default: nächste freie)
--cores N           vCPU (Default: 2)
--memory MB         RAM (Default: 2048)
--disk GB           Root-Disk (Default: 8)
--storage NAME      Proxmox-Storage (Default: Thin-Pool automatisch)
--bridge BR         Netzwerk-Bridge (Default: vmbr0)
--ip CIDR           Statische IP, z. B. 192.168.1.50/24 (Default: DHCP)
--gateway GW        Gateway für die statische IP
--password PW       Root-Passwort des CT (Default: generiert)
--port PORT         Bookworm-UI (Default: 8484)
--files-port PORT   Dateibrowser (Default: 8081)
--files-user NAME   Dateibrowser-Login (Default: admin)
--files-password PW Dateibrowser-Passwort (Default: generiert)
--media-path PFAD   Host-Ordner für Hörbücher (empfohlen)
--tz ZONE           Zeitzone (Default: Europe/Berlin)
--yes / -y          Rückfragen überspringen
--force             Vorhandenen bookworm-CT ersetzen (Datenverlust im CT)
--update            Images aktualisieren, Container neu erstellen
--status            Status, IP und Container anzeigen
--uninstall         CT stoppen und löschen (Host-Medienordner bleibt)
--non-interactive   Keine Rückfragen (Werte per Umgebungsvariablen)
--debug             bash -x-Trace
```

## Update / Status / Deinstall

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/BookWormServer/main/install/bookworm.sh)" --update
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/BookWormServer/main/install/bookworm.sh)" --status
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/BookWormServer/main/install/bookworm.sh)" --uninstall
```

`--update` zieht neue Images (`latest`) und erstellt die Container neu; Bücher,
Logins und Einstellungen bleiben. Änderungen an der Compose-Datei kommen nur
mit einer Neuinstallation/`--force` an.

`--uninstall` löscht den CT. Ein per `--media-path` gebundener Host-Ordner
bleibt unangetastet.

## Warum dufs und nicht „File Browser“?

Das bekannte `filebrowser/filebrowser` wurde am **01.09.2026 archiviert**. Dufs
ist aktiv gepflegt, ein einzelnes statisches Binary, kann Login, ZIP-Downloads
und WebDAV – genau das, was zum Herunterladen der Bücher nötig ist.

## Bekannte Stolpersteine

| Problem | Ursache / Lösung |
|---|---|
| Docker startet im CT nicht | `features: nesting=1,keyctl=1` fehlt (setzt der Installer). |
| `local-lvm` voll | Hörbücher per `--media-path` auslagern, nicht in die Root-Disk. |
| Amazon-Login hängt | 2FA im Amazon-Tab abschließen; danach die Fehlerseiten-URL komplett kopieren. |
| `502`/weiße Seite auf :8484 | `pct exec <CTID> -- docker compose -f /opt/bookworm/docker-compose.yml logs --tail 80 bookworm` |
| NFS-Medienordner nicht beschreibbar | NFS-Root-Squash: Ordner muss für die UID aus `--media-path` (meist 1000) schreibbar sein. |
| Dateibrowser zeigt nichts | `MEDIA_DIR` in `.env` prüfen; der Ordner wird `:ro` gemountet. |
| Passwort für Dateibrowser weg | `pct exec <CTID> -- grep FILES_PASS /opt/bookworm/.env` |
| Image-Pull schlägt fehl | `pct exec <CTID> -- docker compose -f /opt/bookworm/docker-compose.yml pull` wiederholen (ghcr/docker.io-Hänger). |

## Sicherheit

- Beide Web-Us sind nur fürs LAN gedacht. Für Zugriff von außen einen
  Reverse-Proxy mit HTTPS davorsetzen und `BOOKWORM_SECURE_COOKIES=1` setzen.
- `.env` enthält das Dateibrowser-Passwort und die Audible-Session: `600`,
  root. Nicht in Backups/Repos kopieren.
- Dateibrowser ist **read-only** gemountet (`:ro`) – gelöscht wird bewusst nur
  über Bookworm bzw. das Dateisystem.
- Nach der Installation das Bookworm-Passwort setzen, bevor jemand anders die
  Seite findet.

## Tests

```bash
harness/run.sh     # 79 Checks, kein Proxmox/Docker nötig
shellcheck -S warning install/bookworm.sh
```

Der Harness mockt `pct`, `pvesm`, `pveam`, `docker`, `systemctl` und prüft unter
anderem: CT-Argumente (`nesting`, `keyctl`, `onboot`, unprivileged), Bind-Mount,
Env-Übergabe, Compose-Datei (byte-identisch zu `deploy/`), `.env`-Rechte,
systemd-Unit, Port-/Pfad-/Passwort-Validierung, Status/Update/Uninstall.

**Echter Lauf:** Proxmox VE 9.1.1, Debian-12-Template, Dezember 2026:
frischer CT (4 GB) installiert, beide Web-Us mit HTTP 200, dufs ohne Login 401 /
mit Login 200 / WebDAV 207, Reboot-Test (Service + beide Container wieder da,
`onboot=1`), `--update`, Bind-Mount per `pct set -mp0` und `--uninstall`
erfolgreich durchlaufen.

## Lizenz

Installer: MIT. bookworm-arr: AGPL-3.0-or-later. dufs: MIT.
