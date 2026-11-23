# Plan: `setup-host.sh` nur einmalig, Start der Sandbox ohne root

Stand: 2026-11-10 · Status: umgesetzt (test.sh Exit 0, 2026-11-10). Entscheidungen: keine sudoers-Regel; kein Autostart (`restart: "no"`), Start nur über `sandbox-start.sh`.

## Befund (Analyse 2026-11-10)

`setup-host.sh` ist nicht wegen seiner eigentlichen Aufgaben vor jedem Start nötig, sondern
weil es nebenbei den rootless-Daemon **neu startet** (`systemctl --user restart docker.service`).
Das repariert einen Fehler, der bei **jedem Boot** auftritt:

```
dockerd: Running modprobe bridge br_netfilter failed ... Operation not permitted
dockerd: could not create bridge network for id 9379c643… bridge name br-9379c643641d while booting
         up from persistent state: cannot restrict inter-container communication:
         ensure that the br_netfilter kernel module is loaded
dockerd: failed to start container … failed to create endpoint sandbox on network sandbox:
         network 9379c643… does not exist
```

Ablauf beim Boot:

1. Linger startet `user@1001.service` (nach `sandbox-firewall.service`) → rootless `dockerd`.
2. Das Netz `sandbox` hat `enable_icc=false` → braucht das Kernelmodul `br_netfilter`.
3. Der rootless-Daemon darf keine Module laden. `br_netfilter` lädt erst später der System-Docker
   (Race) – zu spät.
4. Das Netz wird im Daemon nicht angelegt, der Container (`restart: unless-stopped`) scheitert
   (Exit 255). Docker versucht es danach **nicht** erneut.
5. `sudo ./setup-host.sh` startet den Daemon neu – jetzt ist `br_netfilter` geladen, Netz und
   `compose up` funktionieren.

Belege: `docker --context sandbox inspect sandbox` (`State.Error`), `journalctl -b _UID=1001`,
Boots 07.11. und 08.11. identisch. `/etc/modules-load.d/sandbox-rootless.conf` enthält nur `ip_tables`.

## Ziel

- `setup-host.sh` (root) **nur einmalig** bzw. nach Änderung an Firewall-Infrastruktur.
- Alltag (Starten, Status, SSH-Keys aktualisieren) **als User `USER`** ohne sudo.
- Sicherheits-Invarianten aus `CLAUDE.md` bleiben unverändert.

## Phase 1 – Ursache beheben (einmal `sudo ./setup-host.sh`, dann nie wieder für den Start)

1. **Module dauerhaft laden** (`setup-host.sh`, Abschnitt 1):
   `ip_tables`, `bridge`, `br_netfilter` nach `/etc/modules-load.d/sandbox-rootless.conf`,
   sofort per `modprobe` laden. Prüfen, dass `net.bridge.bridge-nf-call-iptables=1` (Default nach
   Laden von `br_netfilter`); keine Sysctl-Änderung nötig.
   Risiko: `bridge-nf-call-iptables=1` gilt dann auch für andere Bridges (libvirt, System-Docker)
   ab Boot – ist heute durch den System-Docker ohnehin schon so (aktuell aktiv). Kein neues Risiko.
2. **Reihenfolge erzwingen**: Drop-in `user@$SUID.service.d/sandbox-firewall.conf` um
   `After=systemd-modules-load.service` und `Wants=systemd-modules-load.service` ergänzen.
3. **Fail-fast statt stillem Fehler**: User-Drop-in `docker.service.d/override.conf` bekommt
   `ExecStartPre=/bin/sh -c 'grep -qw br_netfilter /proc/modules || { echo "br_netfilter fehlt"; exit 1; }'`
   → klare Meldung im Journal statt kaputtem Netz.
4. **Doku**: README „Daemon starten (falls er nicht läuft)“ um Hinweis auf `br_netfilter` ergänzen,
   Bekannte Grenzen in `CLAUDE.md`.

Nach Phase 1 reicht nach jedem Boot: `docker --context sandbox compose up -d` (oder der Container
startet von selbst über `restart: unless-stopped`).

## Phase 2 – Alltag ohne root

### 2a. `sandbox-start.sh` (neu, User `USER`)

Ersetzt den Griff zu `setup-host.sh`. Nur lesende Prüfungen, dann Start:

- Daemon erreichbar (`docker --context sandbox info`, rootless in `SecurityOptions`), sonst
  Meldung mit genauem Befehl (siehe 2d).
- Netz `sandbox` vorhanden **und** nutzbar (Probe: `docker --context sandbox run --rm --network sandbox`
  mit vorhandenem Image `sandbox:latest`, `true`). Bei Fehler: Hinweis „br_netfilter / Daemon-Neustart“.
- `sandbox-allow.conf` im Projekt ≠ `/etc/sandbox/allow.conf` (644, lesbar) → Hinweis, dass
  `sudo ./setup-host.sh --allow` nötig ist (siehe 2c). Kein Abbruch.
- `docker --context sandbox compose up -d`, danach `start-sandbox-bash` optional (`--shell`).
- Bash-Konventionen: `set -euo pipefail`, `die()`, deutsche Ausgaben.

### 2b. SSH-Keys ohne root kopieren (`sandbox-ssh-sync.sh`, neu)

Heute (6a) schreibt root per `setpriv` als Container-UID. Gleiches Ergebnis ohne root:
`USER` hat ohnehin Zugriff auf den rootless-Socket, also im Container als UID 1000 schreiben:

```bash
tar -C "$SSH_SRC" -cf - --no-recursion -- <geprüfte Dateien> \
  | docker --context sandbox exec -i -u 1000 sandbox sh -c '…entpacken nach ~/.ssh, chmod 600/644, Manifest…'
```

- Gleiche Regeln wie 6a: nur normale Dateien, Name `[A-Za-z0-9._-]`, Manifest
  `.from-sandbox-ssh` zum Entfernen gelöschter Dateien, `.ssh` 0700, ohne ACLs.
- Kein neuer Mount, Keys gehen nur über stdin → Invariante „kopieren statt mounten“ bleibt.
- Läuft der Container nicht: `compose run --rm -T` statt `exec`.
- `setup-host.sh` Abschnitt 6a bleibt nur für die Ersteinrichtung (oder ruft am Ende den Sync auf,
  falls der Container läuft); `SSH_SRC`-Prüfungen in gemeinsame Konstante.

### 2c. `setup-host.sh` in Teilschritte aufteilen

Optionen statt immer alles:

| Aufruf | Macht | root |
|---|---|---|
| `sudo ./setup-host.sh` | Komplett (Ersteinrichtung, wie heute) | ja |
| `sudo ./setup-host.sh --allow` | nur `sandbox-allow.conf` prüfen/installieren, Firewall neu, ggf. `DISABLE_HOST_LOOPBACK` umstellen + Daemon-Neustart | ja |
| `./setup-host.sh --check` | zeigt, was veraltet ist (allow.conf, Units, Module, Daemon, Netz), ändert nichts | nein |

Begründung root für `--allow`: Netz-Ausnahmen öffnen die Firewall – das soll bewusst bleiben
(Invariante 2). **Keine** automatische Übernahme per systemd-Path-Unit (jeder Prozess als `USER`
könnte sonst ohne Rückfrage Ausnahmen setzen).

### 2d. Daemon-Neustart ohne `setup-host.sh`

Nur noch Notfall. Statt Komplett-Setup ein dokumentierter Einzeiler:
`sudo systemctl restart user@$(id -u sandbox).service` (Firewall bleibt per `Requires=` aktiv).
Optional: `sandbox-start.sh --restart-daemon` gibt genau diesen Befehl aus (führt ihn nicht aus).
Bewusst **keine** sudoers-Regel ohne Passwort (nachfragen, falls gewünscht).

## Tests (`test.sh` + neue Skripte)

Gewünschtes Verhalten:
- `br_netfilter` geladen und in `/etc/modules-load.d/sandbox-rootless.conf`.
- Drop-in von `user@$SUID` enthält `After=systemd-modules-load.service`.
- Nach `sudo systemctl restart user@$SUID.service` startet der Container ohne `setup-host.sh`
  (Simulation des Boots), Netz `sandbox` nutzbar.
- `sandbox-ssh-sync.sh` als `USER`: Dateien in `~/.ssh` gehören Container-UID, 0600/0644, `.ssh` 0700, ohne ACL.

Grenzfälle:
- SSH-Sync: Datei mit ungültigem Namen / Symlink in `SSH_SRC` wird übersprungen; aus `SSH_SRC`
  gelöschte Datei verschwindet aus `~/.ssh`.
- `sandbox-start.sh` bei abweichender `sandbox-allow.conf`: Hinweis, Start trotzdem.

Gewollte Fehler:
- `sandbox-start.sh` ohne erreichbaren Daemon → Exit ≠ 0, klare Meldung.
- `sandbox-start.sh` / `compose up` ohne `--context sandbox` → schlägt fehl (unverändert).
- `setup-host.sh --allow` mit ungültiger `sandbox-allow.conf` → nichts geändert, Exit ≠ 0.
- rootless `docker.service` ohne `br_netfilter` → `ExecStartPre` bricht mit Meldung ab.

## Reihenfolge / Aufwand

1. Phase 1 (klein, löst das eigentliche Problem) → `sudo ./setup-host.sh`, Reboot, `compose up -d` ohne sudo prüfen.
2. 2b SSH-Sync (mittel).
3. 2a `sandbox-start.sh`, 2c Optionen `--allow` / `--check` (mittel).
4. Doku: README, `CLAUDE.md` (Dateien-Tabelle, Befehle), `doc/README.md`. Nach Umsetzung Plan nach
   `doc/implemented_plans/` verschieben.

## Offene Fragen

- Passwortlose sudoers-Regel für Daemon-Neustart / `--allow` gewünscht? (Empfehlung: nein)
- Soll der Container nach dem Boot automatisch laufen (heute so gedacht) oder nur manuell per `sandbox-start.sh`?
