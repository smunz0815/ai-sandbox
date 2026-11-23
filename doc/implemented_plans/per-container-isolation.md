# Plan: Isolation nur für den Sandbox-Container (statt global)

Stand: 2026-10-16 – **Option A umgesetzt** (Skripte geändert; Host-Setup und `test.sh` stehen noch aus). Abweichungen vom Plan: siehe Abschnitt „Umsetzung“ am Ende.

## Problem

`userns-remap` in `/etc/docker/daemon.json` gilt für den **gesamten Docker-Daemon**:

- alle Container laufen remapped, auch die anderer Projekte
- Docker nutzt dann `/var/lib/docker/<uid>.<gid>/` → bestehende Images, Container, Volumes sind unsichtbar
- Docker 27 hat **kein** Opt-in pro Container (nur Opt-out per `userns_mode: host`)

Ergebnis: Mit dem jetzigen `setup-host.sh` würden alle anderen Projekte neu gebaut und ihre Volumes neu befüllt werden müssen.

## Optionen

| Option | Nur Sandbox betroffen | Ziel 1 (UID) | Ziel 2 (Netz) | Aufwand |
|---|---|---|---|---|
| **A. Rootless Docker unter eigenem User `sandbox`** | ja | ja, stärker als userns-remap | ja, per `iptables -m owner` | mittel |
| B. Zweiter rootful `dockerd` mit eigenem `data-root` + userns-remap | ja | ja | ja, aber iptables-Konflikte zwischen den Daemons | hoch |
| C. Kein userns, nur gVisor (`runtime: runsc`) pro Container | ja | teilweise (eigener Kernel, aber UID 1000 = `USER`) | ja, bestehende Firewall | gering |
| D. Podman rootless (`--userns=auto` pro Container) | ja | ja | ja | mittel, anderes Tool |

**Empfehlung: A.** Wird von Docker offiziell unterstützt, ist auf dem Host schon vorbereitet (`dockerd-rootless-setuptool.sh`, `slirp4netns`, cgroup-Delegation `cpu memory pids` vorhanden) und nutzt weiter `docker compose`. Der normale Docker-Daemon bleibt unverändert.

C lässt sich zusätzlich mit A kombinieren (gegen Kernel-Exploits).

## Plan zu Option A

### 1. Voraussetzungen (Host, root)

```bash
apt install uidmap dbus-user-session      # newuidmap fehlt aktuell
useradd -m -s /usr/sbin/nologin sandbox   # eigener System-User, NICHT der Host-User
loginctl enable-linger sandbox            # User-Dienste laufen ohne Login
```

`useradd` legt automatisch `sandbox:<Basis>:65536` in `/etc/subuid` und `/etc/subgid` an.

### 2. Rootless-Daemon für `sandbox`

```bash
sudo -iu sandbox dockerd-rootless-setuptool.sh install
# Socket: /run/user/<uid-sandbox>/docker.sock
```

- eigener `data-root` unter `~sandbox/.local/share/docker` → kein Einfluss auf den System-Daemon
- `~sandbox/.config/docker/daemon.json`: `"dns": ["9.9.9.9","1.1.1.1"]`
- Netz-Treiber `slirp4netns` (oder `pasta`) mit `--disable-host-loopback` (Standard) → `127.0.0.1` des Hosts aus dem Container nicht erreichbar

UID-Mapping:

| Container | Host |
|---|---|
| root (0) | `sandbox` (eigener User ohne Rechte, nicht in `docker`/`sudo`) |
| `app` (1000) | `<subuid-Basis von sandbox> + 999` |

### 3. Firewall (ersetzt `SANDBOX-IN` / `SANDBOX-FWD`)

Bei rootless kommt der gesamte Container-Verkehr aus einem Host-Prozess (slirp4netns) des Users `sandbox`. Darauf filtern, statt auf die Bridge:

```bash
iptables -N SANDBOX-OUT 2>/dev/null || iptables -F SANDBOX-OUT
iptables -A SANDBOX-OUT -o lo -j DROP                       # Host-Dienste über loopback
for net in $PRIVATE_NETS; do iptables -A SANDBOX-OUT -d "$net" -j DROP; done
iptables -A SANDBOX-OUT -d <öffentliche Host-IP> -j DROP   # falls vorhanden
iptables -A SANDBOX-OUT -j RETURN
iptables -C OUTPUT -m owner --uid-owner sandbox -j SANDBOX-OUT 2>/dev/null \
    || iptables -I OUTPUT 1 -m owner --uid-owner sandbox -j SANDBOX-OUT
ip6tables -I OUTPUT 1 -m owner --uid-owner sandbox -j DROP
```

Vorteil: Das gilt für **alles**, was User `sandbox` tut, auch für den Daemon selbst. `docker pull` funktioniert weiter, weil Registries öffentlich sind (Ausnahme: Mirror `dok.ci` muss öffentlich erreichbar sein).

Nachteil: `docker build` braucht ebenfalls Internet → ist erlaubt, LAN-Zugriff beim Build ebenfalls gesperrt (gewollt).

### 4. Data-Mount

- ACL wie in `setup-host.sh`, aber für `<subuid-Basis sandbox> + 999` statt `dockremap-Basis + 1000`
- `/home/USER` hat `--x` für other → Traversal für User `sandbox` möglich, kein Listing
- `/home/USER/projekte` zusätzlich `u:sandbox:rwX` (Container-root)

### 5. Repo-Änderungen

| Datei | Änderung |
|---|---|
| `setup-host.sh` | userns-remap-Block entfernen; User `sandbox` anlegen, linger, rootless-Install, ACLs |
| `sandbox-firewall.sh` | `SANDBOX-IN`/`SANDBOX-FWD` → `SANDBOX-OUT` mit `--uid-owner sandbox` |
| `compose.yaml` | `networks: sandbox` (external) entfällt → Default-Netz des rootless-Daemons; Rest gleich |
| `test.sh` | `DOCKER_HOST=unix:///run/user/<uid>/docker.sock`; Prüfung 1: `uid_map` ≠ 0 **und** ≠ 1000; Host-Test zusätzlich `127.0.0.1` |
| `CLAUDE.md` | Ziel 1 → „rootless Docker unter User `sandbox`“, Befehle mit `DOCKER_HOST` |

Aufruf danach:

```bash
export DOCKER_HOST=unix:///run/user/$(id -u sandbox)/docker.sock
sudo -u sandbox -E docker compose up -d --build
```

### 6. Tests (zusätzlich zu `test.sh`)

- Verhalten: Container läuft, `/data` schreibbar, Internet erreichbar
- Grenzfall: andere Projekte laufen nach Setup unverändert im System-Daemon (`docker ps` als `USER`)
- gewollter Fehler: `docker exec sandbox curl -m3 http://<LAN-Gateway>` → Timeout; `sudo -u sandbox docker run --privileged …` schlägt fehl bzw. bringt keine Host-Rechte

## Bekannte Grenzen von Option A

- `pids_limit`, `mem_limit`, `cpus` nur mit cgroup-v2-Delegation (vorhanden: cpu, memory, pids)
- slirp4netns ist langsamer als eine Bridge (für Sandbox-Zwecke egal)
- Wer Zugriff auf den `sandbox`-Socket hat, kann Container mit beliebigen Mounts starten, aber nur mit den Rechten des Users `sandbox`
- Risiken des Data-Mounts (`doc/data-mount.md`) bleiben unverändert bestehen

## Umsetzung (Abweichungen vom Plan)

- **DNS-Ausnahme:** slirp4netns leitet DNS des Daemons (Image-Pulls) an den Host-Resolver aus `/etc/resolv.conf` weiter (`127.0.0.53`). Daher erlaubt `SANDBOX-OUT` genau diesen Stub auf Port 53, alles andere über `lo` wird verworfen.
- **Fail-closed:** Drop-in `/etc/systemd/system/user@<uid>.service.d/sandbox-firewall.conf` mit `Requires=`/`After=sandbox-firewall.service`. `systemctl restart sandbox-firewall` startet deshalb die Session und den Container neu; für ufw-Reloads stattdessen `sudo /usr/local/sbin/sandbox-firewall.sh` direkt aufrufen.
- **Schutz vor falschem Daemon:** Netz `sandbox` existiert nur im rootless-Daemon. `compose.yaml` nutzt es als `external` → `docker compose up` ohne `--context sandbox` bricht ab.
- **Docker-Context `sandbox`** für `$SUDO_USER`; Socket-Zugriff per ACL (`ExecStartPost` in `override.conf`). `USER` ist ohnehin in Gruppe `docker` (= root), daher keine Rechteausweitung.
- **Data-Verzeichnis** zuerst `~/projekte` mit read-only-Überdeckung von `sandbox/`, seit 2026-10-18 eigenes Verzeichnis `~/ai-sandboxed` (siehe `../data-mount.md`). `setup-host.sh` bricht ab, wenn `sandbox/` darin liegt.
- **ACLs ohne Symlinks** (`find ! -type l`), da `setfacl` sonst Ziele außerhalb von `DATA_DIR` ändern könnte.
- **`test.sh`:** slirp4netns antwortet auch bei Firewall-DROP mit „refused“ → Prüfung über DROP-Zähler von `SANDBOX-OUT` statt Timeout. Neu: Daemon rootless, kein Container/Netz `sandbox` im System-Docker, Firewall-Unit aktiv, Host-UID des Prozesses, genau ein Host-Mount, `NoNewPrivs`.
- Altes Subnetz `172.30.0.0/24` hätte auf dem Host mit einem Netz eines anderen Projekts (172.30.0.0/16) kollidiert; im rootless-Netz-Namespace irrelevant.
- **Netz-Namespace des rootless-Daemons** hat eine eigene `docker0` (`172.17.0.1/16`). Diese Adresse verdeckt die `docker0` des Hosts; Pakete dorthin verlassen den Namespace nie (Ergebnis „refused“ ohne Firewall-DROP). `test.sh` prüft deshalb per `nsenter … ip route get` nur Ziele, die über `tap0` (slirp4netns) zum Host gehen, und nimmt statt `docker0` eine nicht verdeckte Bridge-IP des Hosts.
