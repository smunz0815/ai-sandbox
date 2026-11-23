# CLAUDE.md – Docker-Sandbox

Isolierter Docker-Container: Internet ja, Host nein, Schreibzugriff nur auf ein Data-Verzeichnis.

## Ziele (Sicherheits-Invarianten – niemals aufweichen)

1. **Root im Container = unprivilegierter User auf dem Host** (rootless Docker unter eigenem User `sandbox`; der System-Docker bleibt unverändert)
2. **Internet erlaubt, kein Zugriff auf Host-Dienste, LAN oder andere Container** (iptables, `OUTPUT` + owner-Match auf User `sandbox`)
   Ausnahmen **nur** über `sandbox-allow.conf` (einzelne Ports, Netze höchstens /24, validiert)
3. **Nur `DATA_DIR` (aus `.env`, z. B. `~/ai-sandboxed`) → `/data` ist les-/schreibbar**, Root-FS read-only
   Eigenes Verzeichnis nur für Sandbox-Projekte (dokumentierte Ausnahme von der /home-Regel). Darf **nie** das Sandbox-Projekt selbst, andere Projekte oder Geheimnisse (`.env`, Schlüssel) enthalten → `doc/data-mount.md`

Verboten in jeder Änderung:
- `privileged: true`, `network_mode: host`, `pid: host`, `ipc: host`
- Mount von `/var/run/docker.sock` oder Host-Systempfaden (`/`, `/etc`, `/home`, `/root` …)
- `cap_add`, `devices`, `security_opt: seccomp=unconfined` / `apparmor=unconfined`
- Betrieb im System-Docker (immer `docker --context sandbox …`), User `sandbox` in Gruppe `docker`/`sudo`
- Weitere Host-Mounts; Data-Verzeichnis auf ein Verzeichnis legen, das `sandbox/` oder andere Projekte enthält
- Port-Mappings ohne `127.0.0.1:`-Präfix
- Netz-Ausnahmen an `sandbox-allow.conf` vorbei; Validierung in `sandbox-firewall.sh` lockern (/24, 100 Ports, Sperrports 22/53/2375/2376 für `host`)
- Host-Keys von `~/.ssh` (Host-User) oder Agent-Sockets des Hosts in die Sandbox; `sandbox-ssh/` mounten statt kopieren
- Entfernen von `read_only`, `cap_drop: [ALL]`, `no-new-privileges`, `user:`

Wird eine dieser Optionen gebraucht: **erst nachfragen**, Risiko benennen.

## Dateien

| Datei | Zweck | Läuft wo |
|---|---|---|
| `setup-host.sh` | Einmalig: User `sandbox`, Kernelmodule (`ip_tables`, `bridge`, `br_netfilter`), rootless-Daemon, Firewall-Unit (fail-closed), Netz `sandbox`, ACLs, Docker-Context. `--allow`: nur Netz-Ausnahmen. `--check`: Zustand prüfen (ohne root) | Host, root |
| `sandbox-start.sh` | Einziger Start (kein Autostart, `restart: "no"`): prüft Daemon/Context/Firewall/`br_netfilter`/Netz, `compose up -d`, SSH-Abgleich | Host, User |
| `sandbox-ssh-sync.sh` | SSH-Keys aus `SSH_SRC` per `docker exec -i -u 1000` (stdin, tar) nach `~/.ssh` im Container, ohne root | Host, User |
| `sandbox-firewall.sh` | iptables-Regeln (idempotent, atomar), via systemd `sandbox-firewall.service`; `--refresh` (Timer, 2 min), `--check <datei>` | Host, root |
| `sandbox-allow.conf` | Netz-Ausnahmen (Ollama, LAN-Server); wird nach `/etc/sandbox/allow.conf` kopiert | Host |
| `ssh/*.example` | Vorlagen für `~/.ssh/config` (nach `~/sandbox-ssh/`) und `authorized_keys` (Server) | – |
| `Dockerfile` | Image: Debian trixie-slim, Pakete, User `app` (UID 1000) | Build |
| `packages.txt` | Apt-Pakete, eine Zeile pro Paket, `#` = Kommentar | Build |
| `install.sh` | CPAN-Module, npm-Pakete, eigene Installationsschritte | Build, im Image |
| `.env` / `.env.example` | Pfade `DATA_DIR`, `SSH_SRC` – einzige Stelle, gelesen von `compose.yaml` (automatisch) und den Skripten (`conf_path`, validiert). `.env` lokal (nicht in Git), eingecheckt nur die Vorlage mit Platzhalter `USER` | Host |
| `compose.yaml` | Laufzeit-Härtung, Mount, Netz, Limits | Host |
| `test.sh` | Prüft alle drei Ziele, Boot-Festigkeit, Start-/SSH-Skripte; `--boot` simuliert einen Boot | Host, root |

## Technische Eckdaten

- Daemon: rootless Docker des Users `sandbox`, Socket `/run/user/<uid sandbox>/docker.sock`, Docker-Context `sandbox`, Netz-Treiber `slirp4netns`, Host-Loopback gesperrt
- Netz: `sandbox` im rootless-Daemon (eigener Netz-Namespace), Subnetz `172.30.0.0/24`, `enable_icc=false`, extern. Fehlt bewusst im System-Docker → `compose up` ohne `--context sandbox` schlägt fehl
- Firewall: Chain `SANDBOX-OUT` in `OUTPUT` (`-m owner --uid-owner sandbox`), Aufbau atomar per `iptables-restore`:
  - ESTABLISHED → RETURN; lokaler DNS-Stub (`127.0.0.53:53`) → RETURN (slirp4netns-DNS)
  - `-o docker0`/`br-+`/`virbr+` → DROP (vor den Ausnahmen)
  - `-j SANDBOX-ALLOW`: Ausnahmen aus `/etc/sandbox/allow.conf` → ACCEPT. `host` = `-o lo` + Port; alle anderen mit `! -o lo` (öffnen nie den Host). Rechnernamen alle 2 min neu aufgelöst (`sandbox-firewall-refresh.timer`), Adressen geprüft (max. 4, kein Loopback/Host/Docker-Netz, optional `@CIDR`), nicht auflösbar → keine Regel
  - `-o lo` (alle Host-Adressen) → DROP; private Netze (RFC1918, 169.254/16, 100.64/10, 127/8, Multicast, 240/4) → DROP; Rest RETURN
  - IPv6 für User `sandbox` komplett DROP
  - fail-closed: `user@<uid>.service` hat `Requires=sandbox-firewall.service`
- DNS im Container: `10.0.2.3` (slirp4netns → Resolver des Hosts, gleiche Auflösung wie die Firewall), Fallback 9.9.9.9; Daemon (Builds): 9.9.9.9, 1.1.1.1
- Host-Loopback: rootlesskit sperrt `10.0.2.2`, außer `sandbox-allow.conf` enthält eine `host`-Regel (`DISABLE_HOST_LOOPBACK=false`, setzt `setup-host.sh`) – dann sperrt nur die Firewall. Im Container: `host.sandbox.internal`
- UID-Mapping: Container-UID 0 → Host-User `sandbox`, Container-UID `n>0` → Host-UID `subuid-Basis(sandbox) + n - 1`
- Data-Verzeichnis `DATA_DIR` (einzige Stelle: `.env`, lokal/nicht in Git, Vorlage `.env.example`, gelesen von `compose.yaml` und den Skripten; nur unter `/home/<user>/<verz.>`), Eigentümer `USER`; Host-UID `Basis + 999` bekommt `rwX` per ACL (ohne Symlinks), `$SUDO_USER` per Default-ACL Zugriff auf neue Dateien; `sandbox-data-acl.timer` (alle 3 min, läuft als Container-UID) zieht die ACL-Maske bei privat angelegten Dateien (600/700) nach; sofort im Container: `share-data`
- `.home/.ssh` (Container: `~/.ssh`): ohne ACLs, `0700`, Eigentümer Container-UID. Inhalt wird aus `~/sandbox-ssh/` **kopiert** (kein Mount): einmalig von `setup-host.sh` (als Container-UID per `setpriv`, legt `.ssh` ohne ACLs an), danach ohne root von `sandbox-ssh-sync.sh` (im Container als `app`). Nur sandbox-eigene Keys, auf dem Server eingeschränkt (`from=`, eigener User, `no-port-forwarding`). `SSH_SRC` steht in `.env`; darf nicht in Data-Verzeichnis oder Sandbox-Projekt liegen
- `/etc/hosts` im Container: Refresh schreibt die Adressen der Rechnernamen aus `sandbox-allow.conf` in einen Block (`# BEGIN sandbox-allow`), als User `sandbox` (Pfad stammt vom rootless-Daemon) – auch mDNS-Namen, die nur der Host auflöst
- `APP_UID` muss in `Dockerfile`, `compose.yaml`, `setup-host.sh`, `sandbox-ssh-sync.sh` und `test.sh` übereinstimmen; ebenso `SBX_USER` in `setup-host.sh`, `sandbox-start.sh`, `sandbox-ssh-sync.sh` und `test.sh`; `MODULES` in `setup-host.sh` und `test.sh`

## Befehle

```bash
sudo ./setup-host.sh                         # einmalig / nach Änderung an Firewall-Infrastruktur
sudo ./setup-host.sh --allow                 # nach Änderung an sandbox-allow.conf
./setup-host.sh --check                      # Einrichtung aktuell? (ohne root)
docker --context sandbox compose build       # nach Änderung an packages.txt / install.sh / Dockerfile
./sandbox-start.sh                           # Start (ohne root, einziger Start)
sudo ./test.sh                               # nach JEDER Änderung ausführen, muss Exit 0 liefern
sudo ./test.sh --boot                        # zusätzlich Boot-Simulation (Container danach neu gestartet)
./sandbox-ssh-sync.sh                        # nach Änderung in ~/sandbox-ssh
sudo /usr/local/sbin/sandbox-firewall.sh     # nach ufw/firewalld-Reload (systemctl restart stoppt die Sandbox)
./sandbox-firewall.sh --check sandbox-allow.conf   # Ausnahmen prüfen (danach setup-host.sh --allow)
docker --context sandbox compose exec sandbox bash   # Shell im Container
```

## Software hinzufügen

- Apt-Paket → `packages.txt`
- Perl-Modul → `CPAN_MODULES` in `install.sh` (bevorzugt `lib*-perl` aus apt, falls vorhanden)
- Node-Paket global → `NPM_GLOBAL` in `install.sh` (enthalten: Claude Code, opencode)
- Node.js selbst: offizieller Tarball, Version über `NODE_MAJOR` in `install.sh` (Debian-Paket zu alt)
- Sonstiges → am Ende von `install.sh`
- Installation **nur zur Build-Zeit**. Zur Laufzeit ist das Root-FS read-only, `apt install` im Container schlägt bewusst fehl.

## Read-only Root-FS und tmpfs

`read_only: true` macht das Container-Dateisystem (`/usr`, `/etc`, `/var` …) schreibgeschützt. Betrifft nur den Container, nicht den Host.

| Pfad | Schreibbar | Speicherort |
|---|---|---|
| `/data` | ja | Host `~/ai-sandboxed`, persistent |
| `/data/.home` | ja | `HOME` des Users `app` (Logins, Configs, Caches), persistent |
| `/tmp` | ja, `noexec` | tmpfs 2 GB (RAM, zählt gegen `mem_limit` 8 GB), weg nach Neustart |
| `/home/app` | ja | tmpfs 64 MB, ungenutzt (Fallback) |
| alles andere | nein | – |

**Fehler „Read-only file system“:** Braucht eine Anwendung Schreibzugriff auf einen weiteren Pfad (z. B. `/var/run`, `/var/cache/<app>`, `/var/lib/<app>`), diesen in `compose.yaml` als tmpfs ergänzen – **nicht** `read_only` entfernen:

```yaml
tmpfs:
  - /tmp:size=256m,mode=1777
  - /home/app:size=64m,mode=1777
  - /var/cache/app:size=64m,uid=1000,gid=1000   # Beispiel
```

Regeln:
- Immer `size=` setzen (RAM-Begrenzung).
- Für Pfade nur des Users `app`: `uid=1000,gid=1000` statt `mode=1777`.
- Optional härten: `noexec,nosuid,nodev` (nicht bei Pfaden, aus denen ausgeführt wird).
- Daten, die einen Neustart überleben müssen, gehören nach `/data`, nicht in tmpfs.
- Herausfinden, wohin eine App schreibt: Container kurz mit `read_only: false` starten, dann `docker --context sandbox diff sandbox`.

## Konventionen

- Sprachen für die Sandbox-Skripte: Bash, Perl, JavaScript. Kein Python ohne Rückfrage.
- Python im Image (`python3`, `venv`, `pip`) ist freigegeben (2026-10-18) – für Projekte in `/data`
- Bash: `set -euo pipefail`, Skripte idempotent, Fehler über `die()` mit klarer Meldung
- Kommentare und Ausgaben auf Deutsch
- Antworten kurz und präzise
- Nach Änderungen: `bash -n *.sh` und `sudo ./test.sh`

## Bekannte Grenzen

- Kernel wird mit dem Host geteilt; Kernel-Exploits bleiben ein Restrisiko. Für unvertrauenswürdigen Code `runtime: runsc` (gVisor) ergänzen.
- Der rootless-Daemon kann keine Kernelmodule laden. Fehlt `br_netfilter` beim Start (Netz mit `enable_icc=false`), legt er das Netz nicht an – `setup-host.sh` lädt es per `modules-load.d`, `user@<uid>` startet nach `systemd-modules-load`, `docker.service` bricht ohne Modul ab (`ExecStartPre`).
- Rootless: keine AppArmor-Profile für Container (Seccomp aktiv); slirp4netns langsamer als Bridge.
- Der lokale DNS-Stub (`127.0.0.53`) ist für User `sandbox` erreichbar → interne DNS-Namen auflösbar, aber nur Ziele aus `sandbox-allow.conf` erreichbar.
- Ollama-API hat keine Authentifizierung: Code in der Sandbox kann Modelle laden/löschen (`pull` füllt die Platte).
- Rechnernamen: Wer den DNS im LAN kontrolliert, kann einen Namen umlenken (gleicher Port, nur im `@CIDR`).
- ufw/firewalld können Regeln beim Reload entfernen → `test.sh` erneut ausführen.
- Alle Host-IPs (auch öffentliche) sind über `-o lo`-DROP gesperrt; andere Rechner mit öffentlicher IP im selben Netz sind **nicht** gesperrt.

