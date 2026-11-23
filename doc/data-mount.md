# Data-Mount: `~/ai-sandboxed` → `/data`

Stand: 2026-10-19 (rootless Docker, siehe `implemented_plans/per-container-isolation.md`)

## Verlauf

| Datum | Host-Pfad | Grund |
|---|---|---|
| ursprünglich | `/srv/sandbox/data` | leeres, eigenes Verzeichnis |
| 2026-10-16 | `~/projekte` (rw, `sandbox/` read-only überdeckt) | Arbeiten an bestehenden Projekten |
| 2026-10-18 | `~/ai-sandboxed` | eigenes Verzeichnis für neue Sandbox-Projekte; Risiken des `projekte/`-Mounts entfallen |

Der Mount auf `~/projekte` hatte gravierende Risiken: lesbare Geheimnisse
(`.env`-Dateien anderer Projekte) bei offenem Internet, manipulierbare Compose-Dateien und
Git-Hooks anderer Projekte (Ausführung später als `USER` bzw. im System-Docker = root) sowie
ACLs auf ca. 94.000 Dateien. Mit dem eigenen Verzeichnis entfällt das.

## Regeln für `ai-sandboxed/`

- Nur Projekte, die **in der Sandbox** bearbeitet/ausgeführt werden.
- **Keine Geheimnisse** (`.env` mit echten Zugangsdaten, SSH-/API-Schlüssel): Der Container hat Internet und kann alles unter `/data` nach außen senden.
  Ausnahme: **sandbox-eigene** SSH-Keys in `.home/.ssh`, kopiert aus `~/sandbox-ssh/` (auf dem Server eingeschränkt: `from=`, eigener User, `no-port-forwarding`; siehe `README.md` Abschnitt 9) – nie die Keys des Hosts.
- **Nicht** das Sandbox-Projekt selbst (`setup-host.sh` bricht ab, wenn `sandbox/` im Data-Verzeichnis liegt) und keine Projekte, die außerhalb der Sandbox mit Rechten laufen.
- Code aus `ai-sandboxed/` außerhalb der Sandbox (auf dem Host, im System-Docker) nur nach Prüfung ausführen – der Container kann ihn verändert haben (z. B. `.git/hooks/`, `compose.yaml`, `Makefile`, `package.json`-Skripte).

## Auswirkungen auf die Sicherheit

- Ziel 1: Container-root = Host-User `sandbox`, Container-User `app` = Host-UID `subuid(sandbox) + 999`, **nicht** `USER`.
- Ziel 2: Kein Zugriff auf Host-Dienste, LAN, andere Container.
- Ziel 3: Einziger Host-Mount ist `ai-sandboxed` (prüft `test.sh`). Kein Zugriff auf andere Projekte unter `ai/`.
- Verbleibende Ausnahme: Der Pfad liegt unter `/home`. Das ist vertretbar, weil das Verzeichnis ausschließlich für die Sandbox bestimmt ist.

## Rechte / Eigentümer

- `setup-host.sh` legt das Verzeichnis an, falls es fehlt (Eigentümer `$SUDO_USER`), und setzt:
  - `u:<CUID>:rwX`, `g:<CGID>:rwX` auf alle Einträge außer Symlinks (ein Symlink würde `setfacl` auf sein Ziel umleiten, ggf. außerhalb des Verzeichnisses)
  - Default-ACLs auf Verzeichnisse für Container-UID und `$SUDO_USER`
  - **ausgenommen** `.home/.ssh`: ohne ACLs, `0700`, Eigentümer Container-UID (OpenSSH verweigert Keys mit Gruppenrechten bzw. ACL-Maske). `USER` liest es nur per `sudo`.
- `<CUID>` = zweites Feld der Zeile `sandbox` in `/etc/subuid` + 999 (ausgegeben von `setup-host.sh`)
- Vom Container angelegte Dateien gehören Host-UID `<CUID>`; `USER` kann sie über die Default-ACL bearbeiten, aber nicht `chown`/`chmod` (nur root).
  Die Default-ACL allein reicht nicht: Die ACL-Maske folgt dem Modus beim Anlegen (600/700 → kein Zugriff, 644 → nur lesen). `sandbox-data-acl.timer` setzt deshalb alle 3 Minuten die Maske für Dateien der Container-UID neu. Er läuft als Container-UID (nicht root), überspringt Symlinks und `.home/.ssh`. Sofort: im Container `share-data [pfad]` (Dateien `g=rw`, Verzeichnisse und ausführbare Dateien `g=rwx`, ohne `~/.ssh`) oder auf dem Host `sudo systemctl start sandbox-data-acl.service`.
- Dateien, die **auf dem Host** nach `ai-sandboxed/` kopiert werden, erben die Default-ACL nur bei Neuanlage (`cp`, Editor). Mit `mv` hineinverschobene Dateien behalten ihre Rechte → bei Bedarf `sudo ./setup-host.sh` erneut ausführen (idempotent).

## Altlasten des `ai/`-Mounts

`setup-host.sh` wurde mit `DATA_DIR=…/projekte` nicht ausgeführt → unter `~/projekte` wurden keine ACLs gesetzt, es ist nichts aufzuräumen.

## Rückgängig machen

```bash
CUID=$(( $(awk -F: '$1=="sandbox"{print $2}' /etc/subuid) + 999 ))
CGID=$(( $(awk -F: '$1=="sandbox"{print $2}' /etc/subgid) + 999 ))
sudo find ~/ai-sandboxed ! -type l -exec setfacl -x "u:$CUID,g:$CGID" {} + 2>/dev/null
sudo find ~/ai-sandboxed -type d -exec setfacl -k {} +
sudo find ~/ai-sandboxed -uid "$CUID" -exec chown -h USER:USER {} +
```
