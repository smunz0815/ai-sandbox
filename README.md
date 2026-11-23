# Docker-Sandbox

Isolierter Container für KI-Coding-Agenten (Claude Code, opencode …).

- **Internet:** ja – **Host, LAN, andere Container:** nein (Ausnahmen nur über `sandbox-allow.conf`)
- **Schreibbar:** nur `~/ai-sandboxed` (im Container `/data`)
- **Läuft im rootless Docker** des Users `sandbox`, der System-Docker bleibt unberührt

Ausführliche Anleitung: [`doc/README.md`](doc/README.md) · Technik und Sicherheitsregeln: [`CLAUDE.md`](CLAUDE.md)

## Einrichten (einmalig)

Voraussetzungen: Debian/Ubuntu mit systemd, Docker (offizielles Repo) und `iptables`. Rootless-Extras, `uidmap`, `slirp4netns`, `acl`, `jq` installiert `setup-host.sh` selbst.

**Vorher anpassen:** `cp .env.example .env`, dann in `.env` die Pfade setzen (`.env` ist lokal, nicht in Git):

| Was | Wo |
|---|---|
| Data-Verzeichnis (z. B. `/home/USER/ai-sandboxed`) – eigenes, leeres Verzeichnis, nie das Sandbox-Projekt | `.env` (`DATA_DIR`) |
| SSH-Quelle (z. B. `/home/USER/sandbox-ssh`, optional) | `.env` (`SSH_SRC`) |
| Netz-Ausnahmen (Ollama, LAN-Server) | `sandbox-allow.conf` – nicht benötigte Zeilen auskommentieren |
| Ollama-Adresse, Limits (`mem_limit`, `cpus`) | `compose.yaml` |

```bash
cd ~/sandbox
sudo ./setup-host.sh                                # einmalig: User, rootless-Daemon, Firewall, Netz, ACLs, Kernelmodule
./sandbox-start.sh --build                          # Image bauen und starten (ohne sudo)
sudo ./test.sh                                      # Isolation prüfen, muss Exit 0 liefern
./setup-host.sh --check                             # jederzeit: ist die Einrichtung aktuell? (ohne sudo)
```

## Benutzen

Kein sudo nötig. Der Container startet **nicht** automatisch beim Boot – nur über `sandbox-start.sh`.
Direkte `docker`-Befehle immer mit `--context sandbox`, sonst bricht `compose` ab (gewollt).

```bash
./sandbox-start.sh                                  # prüfen + starten + SSH-Keys abgleichen (--shell, --build, --no-ssh)
./start-sandbox-bash                                # Shell im Container (User app)
./sandbox-ssh-sync.sh                               # SSH-Keys aus ~/sandbox-ssh nach ~/.ssh im Container
docker --context sandbox compose stop               # anhalten
docker --context sandbox compose logs -f            # Logs
```

Im Container: `claude` bzw. `opencode` starten, Projekte unter `/data` anlegen.
`share-data` gibt neu angelegte Dateien sofort für den Host-User frei.

## Wann ist root nötig?

`setup-host.sh` läuft **einmalig**, nicht vor jedem Start. Nach dem Booten genügt `./sandbox-start.sh`.

| Anlass | Befehl | root |
|---|---|---|
| Start nach dem Booten, Alltag | `./sandbox-start.sh` | nein |
| SSH-Keys / `config` geändert | `./sandbox-ssh-sync.sh` (macht `sandbox-start.sh` auch) | nein |
| Image neu bauen | `./sandbox-start.sh --build` | nein |
| Ist die Einrichtung aktuell? | `./setup-host.sh --check` | nein |
| Netz-Ausnahme geändert (`sandbox-allow.conf`) | `sudo ./setup-host.sh --allow` | ja |
| Isolation prüfen (nach jeder Änderung) | `sudo ./test.sh` (`--boot`: Boot simulieren) | ja |
| Daemon läuft nicht | `sudo systemctl restart user@$(id -u sandbox).service` | ja |
| Ersteinrichtung, Änderung an Firewall/Units, `--check` meldet „VERALTET“ | `sudo ./setup-host.sh` | ja |

`sandbox-start.sh` prüft vor dem Start Context (nur rootless-Daemon von `sandbox`, nie System-Docker),
Firewall, Kernelmodul `br_netfilter`, Netz `sandbox` und den Stand von `sandbox-allow.conf` – und nennt
bei einem Problem den passenden Befehl.

**Hintergrund:** Früher musste `setup-host.sh` vor jedem Start laufen. Ursache war nicht das Skript
selbst, sondern der Daemon-Neustart darin: Der rootless-Daemon darf keine Kernelmodule laden. Fehlte
`br_netfilter` beim Booten, legte er das Netz `sandbox` (`enable_icc=false`) nicht an und der Container
scheiterte mit `network … does not exist`. Jetzt lädt `/etc/modules-load.d/sandbox-rootless.conf` die Module
beim Boot, der Daemon startet erst danach (und ohne `br_netfilter` gar nicht). Details:
[`doc/implemented_plans/setup-host-einmalig.md`](doc/implemented_plans/setup-host-einmalig.md)

## Daemon starten (falls er nicht läuft)

Startet beim Booten selbst (nach Firewall und Kernelmodulen, u. a. `br_netfilter`).
`./sandbox-start.sh` und `./setup-host.sh --check` nennen den nötigen Befehl. Meist reicht:

```bash
sudo systemctl restart user@$(id -u sandbox).service   # Firewall bleibt aktiv (fail-closed)
```

Schritt für Schritt:

```bash
SUID=$(id -u sandbox)
sudo systemctl start sandbox-firewall.service       # zuerst (fail-closed)
sudo systemctl start user@$SUID.service
sudo -u sandbox XDG_RUNTIME_DIR=/run/user/$SUID \
	DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/$SUID/bus \
	systemctl --user start docker.service
docker --context sandbox info                       # prüfen
```

## Ändern

| Was | Wo | Danach |
|---|---|---|
| Apt-Paket | `packages.txt` | `./sandbox-start.sh --build` |
| Perl-Modul, npm-Paket, Sonstiges | `install.sh` | `./sandbox-start.sh --build` |
| Netz-Ausnahme (Ollama, LAN-Server) | `sandbox-allow.conf` | `./sandbox-firewall.sh --check sandbox-allow.conf`, dann `sudo ./setup-host.sh --allow` |
| SSH-Keys / `config` | `~/sandbox-ssh/` | `./sandbox-ssh-sync.sh` (oder `./sandbox-start.sh`) |
| Schreibbarer Pfad im Container | `compose.yaml` → `tmpfs` | `./sandbox-start.sh` |

Nach jeder Änderung: `sudo ./test.sh`. Zur Laufzeit ist das Root-FS read-only, `apt install` im Container geht bewusst nicht.
