# Sandbox nutzen

Isolierter Container für KI-Coding-Agenten (Claude Code, opencode …).

- **Internet:** ja. **Host, LAN, andere Container:** nein – außer Ausnahmen in `sandbox-allow.conf` (Abschnitt 8).
- **Schreibbar:** nur `~/ai-sandboxed` (im Container `/data`).
- **Läuft im rootless-Docker** des Users `sandbox`. Der normale Docker bleibt unberührt.

Technik und Sicherheitsregeln: `../CLAUDE.md`, `data-mount.md`, `implemented_plans/`.

---

## 1. Grundbefehle

Alle Befehle im Verzeichnis `~/sandbox`, **immer mit `--context sandbox`**
(ohne bricht `compose` ab – gewollt, damit nichts im System-Docker landet).

```bash
cd ~/sandbox

./sandbox-start.sh --build                         # bauen + starten (ohne sudo, einziger Start – kein Autostart)
docker --context sandbox compose exec sandbox bash # Shell im Container (User app)
docker --context sandbox compose stop              # anhalten
docker --context sandbox compose logs -f           # Logs
sudo ./test.sh                                     # Isolation prüfen – nach jeder Änderung
```

Tipp – Alias in `~/.bashrc`:

```bash
alias sbx='docker --context sandbox compose --project-directory ~/sandbox -f ~/sandbox/compose.yaml'
# danach: sbx up -d --build | sbx exec sandbox bash | sbx stop
```

---

## 2. Home-Verzeichnis, tmpfs und Limits (bereits eingestellt)

| Einstellung | Wert | Warum |
|---|---|---|
| `HOME` | `/data/.home` (Host: `ai-sandboxed/.home`) | Logins, `~/.claude`, `~/.config/opencode`, npm-/pip-Caches überleben Neustart und Rebuild |
| tmpfs `/tmp` | 2 GB, `noexec` | Builds, npm, Agenten-Temp. Belegt nur tatsächlich genutzten RAM, zählt aber gegen `mem_limit` |
| tmpfs `/home/app` | 64 MB | ungenutzt (Fallback) |
| `mem_limit` | 8 GB | Node/LSP + volles `/tmp` |
| `cpus` / `pids_limit` | 4 / 2048 | parallele Builds, viele Prozesse von Agenten/LSP |
| `DISABLE_AUTOUPDATER` | 1 | Claude Code kann sich nicht selbst updaten (Root-FS read-only) → Rebuild |

**`/tmp` ist `noexec`** (Docker-Standard für tmpfs): Dort lässt sich nichts ausführen. venvs, Builds
und Downloads deshalb im Projekt unter `/data` anlegen. Will ein Tool unbedingt aus dem Temp-Verzeichnis
ausführen: `TMPDIR=~/tmp <befehl>` (vorher `mkdir -p ~/tmp`).

Anpassen in `compose.yaml` (`environment:`, `tmpfs:`, Limits), danach `docker --context sandbox compose up -d`.

> ⚠ Zugangsdaten liegen dann in `ai-sandboxed/.home`. Jeder Code, der in der Sandbox läuft,
> kann sie lesen und ins Internet schicken. Für die Sandbox **eigene** API-Keys/Logins mit
> Ausgabelimit verwenden, nicht die Haupt-Keys.

---

## 3. Pakete hinzufügen und Container neu bauen

Installiert wird **nur beim Build**. Zur Laufzeit ist das Root-FS read-only, `apt install`,
`npm install -g` und `cpanm` im Container schlagen bewusst fehl. Projekt-lokale Pakete
(`npm install` im Projektordner, `cpanm -L local`, `carton`) funktionieren dagegen, weil sie nach `/data` schreiben.

### Wo eintragen?

| Art | Datei | Beispiel |
|---|---|---|
| Debian-Paket | `packages.txt` (eine Zeile pro Paket, `#` = Kommentar) | `jq` |
| Perl-Modul | bevorzugt als `lib*-perl` in `packages.txt`, sonst `CPAN_MODULES` in `install.sh` | `libmoose-perl` bzw. `Moose` |
| Node-Tool global | `NPM_GLOBAL` in `install.sh` | `typescript` |
| Sonstiges (Binary-Download …) | am Ende von `install.sh` | `curl … \| tar -xz -C /usr/local/bin` |

Paketnamen suchen: <https://packages.debian.org/trixie/> bzw. `apt-cache search <name>` auf dem Host
(Ubuntu-Namen sind meist gleich). Perl-Modul → Paket: `Foo::Bar` heißt in der Regel `libfoo-bar-perl`.

### Vorschlag für eine Entwicklungsumgebung

Bereits enthalten: `ca-certificates curl bash coreutils perl cpanminus make git`.
**Node.js** kommt nicht aus Debian (nur v20), sondern als offizieller Tarball (LTS, `NODE_MAJOR=24` in `install.sh`, SHA256-geprüft) nach `/usr/local`. Neue Major-Version: `NODE_MAJOR` ändern, neu bauen.
Bereits eingetragen und installiert (Stand 2026-10-18):

```text
# Werkzeuge
build-essential      # gcc, make – nötig für XS-Module (cpanm) und native npm-Pakete
jq
ripgrep              # rg – schnelle Suche, nutzen Claude Code/opencode
fd-find              # fdfind
less
nano
vim-tiny
tree
file
unzip
zip
wget
procps               # ps, top
openssh-client       # git/ssh: Internet-Ziele, LAN-Server nur per sandbox-allow.conf (Abschnitt 9)
sqlite3

# Perl
libmoose-perl
libmojolicious-perl
libjson-xs-perl
libdbi-perl
libdbd-sqlite3-perl
libdbd-pg-perl
libtest-most-perl
libperl-critic-perl
perltidy
```

```text
# Python
python3
python3-venv
python3-pip
```

Python-Pakete nur per venv im Projekt (systemweites `pip install` ist read-only bzw. durch Debian gesperrt):

```bash
cd /data/mein-projekt
python3 -m venv .venv && . .venv/bin/activate
pip install -r requirements.txt
```

### Neu bauen

```bash
cd ~/sandbox
docker --context sandbox compose up -d --build     # baut nur geänderte Schritte neu, startet neu
sudo ./test.sh                                     # Isolation erneut prüfen
```

- Änderung an `packages.txt` → ab dem apt-Schritt wird neu gebaut, `install.sh` danach ebenfalls.
- Änderung nur an `install.sh` → nur dieser Schritt und folgende.
- **Updates** (neue Paketversionen, neue Claude-Code-/opencode-Version) ohne Dateiänderung:

  ```bash
  docker --context sandbox compose build --pull --no-cache
  docker --context sandbox compose up -d
  ```

- Der Container wird dabei neu erstellt: Alles außerhalb von `/data` (tmpfs `/tmp`, `/home/app`) ist danach leer – `/data` bleibt.
- Alte Images aufräumen: `docker --context sandbox image prune -f`

Prüfen, ob ein Paket drin ist:

```bash
docker --context sandbox compose exec sandbox sh -c "command -v rg jq gcc; perl -MMoose -e 1 && echo Moose ok"
```

---

## 4. Claude Code

**Bereits installiert** (`claude`, via `NPM_GLOBAL` in `install.sh`). Zum Nachvollziehen bzw. für weitere Tools:

Software wird **nur beim Build** installiert (Root-FS ist zur Laufzeit read-only,
`npm install -g` im Container schlägt fehl).

1. In `install.sh` eintragen:

   ```bash
   NPM_GLOBAL=(
       @anthropic-ai/claude-code
   )
   ```

2. Neu bauen und starten:

   ```bash
   docker --context sandbox compose up -d --build
   sudo ./test.sh
   ```

3. Anmelden (einmalig, dank Schritt 2 dauerhaft):

   ```bash
   docker --context sandbox compose exec sandbox bash
   claude          # zeigt eine Login-URL -> im Browser auf dem Host öffnen, Code zurück einfügen
   ```

   Alternativ per API-Key: in `compose.yaml` unter `environment:` `ANTHROPIC_API_KEY: ${ANTHROPIC_API_KEY}`
   ergänzen und den Key nur in der Shell des Hosts exportieren (nicht in eine Datei unter `/data`).

**Update:** npm-Layer wird gecacht → `docker --context sandbox compose build --no-cache && docker --context sandbox compose up -d`.

---

## 5. opencode

**Bereits installiert** (`opencode`, via `NPM_GLOBAL` in `install.sh`).

`/usr/local/bin/opencode` ist ein Wrapper aus `install.sh`: opencode (Bun) entpackt seine native
Render-Bibliothek nach `$TMPDIR` und lädt sie von dort. `/tmp` ist `noexec` → Fehler „failed to map
segment from shared object“. Der Wrapper setzt `TMPDIR=~/.cache/opencode-tmp` (gilt auch für von
opencode gestartete Befehle); `/tmp` bleibt `noexec`.

1. In `install.sh` eintragen (beide Tools gehen gleichzeitig):

   ```bash
   NPM_GLOBAL=(
       @anthropic-ai/claude-code
       opencode-ai
   )
   ```

2. Neu bauen: `docker --context sandbox compose up -d --build`

3. Provider anmelden:

   ```bash
   docker --context sandbox compose exec sandbox bash
   opencode auth login     # Provider wählen (Anthropic, OpenAI, OpenRouter …)
   ```

> Ollama auf dem Host bzw. im LAN: siehe Abschnitt 8.

---

## 6. Neues Projekt anlegen und bearbeiten

### a) Neu im Container anlegen

```bash
docker --context sandbox compose exec sandbox bash
cd /data
mkdir mein-projekt && cd mein-projekt
git init
git config --global user.name  "Vorname Nachname"     # einmalig (landet in /data/.home)
git config --global user.email "name@example.com"
claude                  # oder: opencode
```

Auf dem Host liegt es unter `~/ai-sandboxed/mein-projekt` und ist dort normal
mit Editor/IDE bearbeitbar (Zugriff per ACL).

### b) Bestehendes Projekt hineinholen

```bash
# auf dem Host – kopieren, nicht verschieben; danach ACLs setzen (die effektiven Rechte folgen
# den Gruppenrechten der Quelle: aus 644/755 würde für den Container sonst nur Lesezugriff)
cp -ax ~/projekte/mein-tool ~/ai-sandboxed/
sudo ~/sandbox/setup-host.sh
# oder im Container direkt klonen (öffentliches Repo / HTTPS-Token):
#   cd /data && git clone https://github.com/user/repo.git
```

Vorher **Geheimnisse entfernen** (`.env`, Schlüssel, `credentials*`) – siehe `data-mount.md`.
Falls im Container „Permission denied“ beim Schreiben: `sudo ./setup-host.sh` erneut ausführen (setzt ACLs, idempotent).

Git meldet bei vom Host kopierten Dateien evtl. „dubious ownership“ (anderer Eigentümer):

```bash
git config --global --add safe.directory '*'      # im Container, einmalig
```

### c) Agent ohne Rückfragen arbeiten lassen

Innerhalb der Sandbox kann der Agent nichts am Host, im LAN oder an anderen Projekten
kaputt machen. Daher ist hier der Modus ohne Bestätigungen vertretbar:

```bash
claude --dangerously-skip-permissions
```

Weiterhin möglich bleiben: Löschen/Ändern in `/data` und Abfluss von Daten aus `/data` ins
Internet. Wichtiges also per Git sichern (Remote/Backup außerhalb der Sandbox).

---

## 7. Dev-Server / Ports

Soll ein Server im Container vom Host aus erreichbar sein (z. B. Port 3000), in
`compose.yaml` ergänzen – **nur mit `127.0.0.1:`-Präfix**:

```yaml
    ports:
      - "127.0.0.1:3000:3000"
```

Im Container den Server auf `0.0.0.0` lauschen lassen, auf dem Host `http://127.0.0.1:3000` öffnen.

---

## 8. Ollama und LAN-Dienste (Netz-Ausnahmen)

Host und LAN sind gesperrt. Ausnahmen stehen **nur** in `sandbox-allow.conf` (im Sandbox-Projekt),
eine Regel pro Zeile:

```text
host                                  tcp 11434   # Ollama auf dem Host (aktiv)
#gpu-server.fritz.box@192.168.0.0/24  tcp 11434   # Ollama-Server im LAN
#dev1.fritz.box@192.168.0.0/24        tcp 22      # Entwicklungsserver per SSH (Abschnitt 9)
#192.168.0.50                         tcp 8080    # feste IP
```

| Ziel | Bedeutung |
|---|---|
| `host` | der Host selbst, im Container `host.sandbox.internal`. Port 22, 53, 2375, 2376 sind gesperrt |
| Rechnername | wird auf dem Host alle 2 Minuten neu aufgelöst (DHCP). Nicht auflösbar → keine Freigabe |
| `name@192.168.0.0/24` | wie oben, die Adresse muss aber in diesem Netz liegen (Schutz gegen umgelenkte DNS-Antworten) – empfohlen |
| IPv4, IPv4/CIDR | feste Adresse bzw. Netz (höchstens /24) |

Nie freigebbar: Loopback, Link-Local, Multicast, Docker-/Bridge-Netze. Portbereiche höchstens 100 Ports.

Ändern:

```bash
cd ~/sandbox
chmod u+w sandbox-allow.conf && nano sandbox-allow.conf && chmod a-w sandbox-allow.conf
./sandbox-firewall.sh --check sandbox-allow.conf   # prüfen, zeigt die künftigen Regeln
sudo ./setup-host.sh                               # einspielen (startet den Daemon/Container neu)
sudo ./test.sh
```

Die aufgelösten Adressen schreibt der Refresh (alle 2 Minuten) zusätzlich in `/etc/hosts` des Containers.
Der Container nutzt damit genau die Adressen der Firewall – auch für Namen, die nur der Host auflöst
(mDNS/avahi, z. B. `llm-lokal.local`). Nach einem Neustart des Containers fehlt der Eintrag bis zum
nächsten Refresh; sofort: `sudo systemctl start sandbox-firewall-refresh`.

### Ollama nutzen

`OLLAMA_HOST=http://host.sandbox.internal:11434` ist im Container gesetzt (`compose.yaml`).

```bash
curl -s http://host.sandbox.internal:11434/api/tags     # Modelle auf dem Host
```

**opencode** – `/data/.home/.config/opencode/opencode.json`:

```json
{
  "$schema": "https://opencode.ai/config.json",
  "provider": {
    "ollama": {
      "npm": "@ai-sdk/openai-compatible",
      "name": "Ollama (Host)",
      "options": { "baseURL": "http://host.sandbox.internal:11434/v1" },
      "models": { "qwen3-coder:30b": {} }
    }
  }
}
```

**Claude Code** – Ollama (ab 0.14, Host: 0.17.7) bietet eine Anthropic-kompatible API:

```bash
ANTHROPIC_BASE_URL=http://host.sandbox.internal:11434 ANTHROPIC_AUTH_TOKEN=ollama \
    claude --model qwen3-coder:30b
```

Ollama im LAN statt auf dem Host: Rechner in `sandbox-allow.conf` freigeben und
`OLLAMA_HOST` / `baseURL` auf `http://gpu-server.fritz.box:11434` setzen.

> ⚠ Die Ollama-API hat keine Authentifizierung. Code in der Sandbox kann Modelle laden, löschen
> und per `pull` die Platte füllen. Ollama aktuell halten.

---

## 9. Entwicklungsserver per SSH

Die Sandbox bekommt **eigene** Keys (je Server bzw. Zweck einen), nie die Keys aus `~/.ssh` des Hosts.
Keys und `config` liegen auf dem Host in `~/sandbox-ssh/` (außerhalb von Sandbox-Projekt
und Data-Verzeichnis). `sandbox-ssh-sync.sh` (ohne sudo, auch bei jedem `./sandbox-start.sh`) **kopiert** sie nach `~/.ssh` im Container (`ai-sandboxed/.home/.ssh`)
– kein Mount. Dort: Eigentümer Container-UID, `0700`, Keys `0600`, ohne ACLs (sonst verweigert OpenSSH sie).

```text
~/sandbox-ssh/      # 0700, gehört dem Host-User – Quelle
├── config                          # Vorlage: sandbox/ssh/config.example
├── known_hosts                     # optional; wenn vorhanden, ersetzt es die Datei im Container
├── id_llm_ed25519
└── id_llm_ed25519.pub
```

- In `sandbox-ssh/` gelöschte Dateien entfernt `sandbox-ssh-sync.sh` auch im Container (Liste `~/.ssh/.from-sandbox-ssh`).
- Nur normale Dateien mit Namen aus `[A-Za-z0-9._-]` werden kopiert, keine Symlinks/Unterordner.
- Im Container angelegte Dateien (z. B. `known_hosts` per `ssh-keyscan`) bleiben, solange es sie in `sandbox-ssh/` nicht gibt.

### 1. Key auf dem Host erzeugen

```bash
mkdir -p -m 700 ~/sandbox-ssh && cd ~/sandbox-ssh
ssh-keygen -t ed25519 -f id_llm_ed25519 -N '' -C "sandbox-llm-lokal"   # ohne Passphrase, siehe Hinweis
cp ~/sandbox/ssh/config.example config && chmod 600 config && nano config
# known_hosts: siehe Schritt 2 (Host-Key pinnen)
```

> **Ohne Passphrase** kann jeder Code in der Sandbox (Agent, npm-Skript, Prompt-Injection) den Key
> lesen und ins Internet schicken. Vertretbar nur mit den Einschränkungen aus Schritt 2 – vor allem
> `from=` (gestohlener Key außerhalb des LANs nutzlos), eigener User ohne sudo und `no-port-forwarding`.

### 2. Auf dem Server (als Admin)

Eigener User (nicht in `sudo`/`docker`), Key **root-eigen** unter `/etc/ssh/authorized_keys/` – nicht in
`~/.ssh/authorized_keys` des Users: Dort könnte Code aus der Sandbox nach dem Login die Einschränkungen
einfach herauslöschen. Vorlage: `ssh/authorized_keys.example`.

```bash
# auf dem Server
sudo useradd -m -s /bin/bash sandbox-dev

sudo install -d -m 755 /etc/ssh/authorized_keys
echo 'from="192.168.0.0/24",restrict,pty ssh-ed25519 AAAA…(Inhalt der .pub)… sandbox-llm-lokal' \
    | sudo tee /etc/ssh/authorized_keys/sandbox-dev >/dev/null
sudo chmod 644 /etc/ssh/authorized_keys/sandbox-dev

printf '%s\n' 'Match User sandbox-dev' \
    '    AuthorizedKeysFile /etc/ssh/authorized_keys/%u' \
    '    AllowTcpForwarding no' \
    '    AllowAgentForwarding no' \
    '    AllowStreamLocalForwarding no' \
    '    X11Forwarding no' \
    '    PermitTunnel no' \
    | sudo tee /etc/ssh/sshd_config.d/50-sandbox-dev.conf >/dev/null
sudo sshd -t && sudo systemctl reload ssh
```

| Option | Wirkung |
|---|---|
| `from="192.168.0.0/24"` | Key nur aus dem LAN nutzbar (Host-IP per DHCP → Netz statt IP); gestohlener Key außerhalb nutzlos |
| `restrict` | sperrt Port-/Agent-/X11-Forwarding, PTY, `~/.ssh/rc` – kein Sprungbrett ins übrige LAN |
| `pty` | interaktive Shell wieder erlauben; für reine Git-/Deploy-Keys weglassen und `command="…"` setzen |
| `Match User` im sshd | dieselben Sperren serverseitig, unabhängig von der Key-Zeile |

In `sandbox-ssh/config` dann `User sandbox-dev`. Server im Internet: `from=` nur mit festem/DynDNS-Namen
(`UseDNS yes` nötig), sonst ohne `from=` und dann besser **mit** Passphrase (`ssh-agent`, siehe unten).

**Host-Key pinnen bei `*.local`-Namen:** `ssh-keyscan` löst mDNS-Namen auf dem Host nicht auf
(„Temporary failure in name resolution“) – per IP scannen und den Namen einsetzen:

```bash
cd ~/sandbox-ssh
ssh-keyscan -t ed25519 192.168.0.214 | sed 's/^192\.168\.0\.214 /llm-lokal.local /' > known_hosts
ssh-keygen -lf known_hosts      # vergleichen mit  ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub  auf dem Server
```

### 3. Netz freigeben und einspielen

LAN-Server in `sandbox-allow.conf` (Abschnitt 8), z. B. `llm-lokal.local@192.168.0.0/24 tcp 22`. Server im
Internet sind ohne Freigabe erreichbar, SSH auf den Host selbst ist nicht möglich.

```bash
cd ~/sandbox && sudo ./setup-host.sh --allow && sudo ./test.sh
```

Nach jeder Änderung in `sandbox-ssh/`: `./sandbox-ssh-sync.sh` (kein sudo).

### 4. Nutzen

```bash
docker --context sandbox compose exec sandbox bash
ssh <alias>                      # Host-Alias aus sandbox-ssh/config (Zeile "Host <alias>")
```

Mit Passphrase stattdessen: `eval "$(ssh-agent -t 4h)"; ssh-add ~/.ssh/id_…` – Code in der Sandbox
kann den Key dann nur benutzen, solange der Agent läuft, aber nicht stehlen.

---

## 10. Projekte zurück auf den Host

Code aus `ai-sandboxed/` **vor** dem Ausführen außerhalb der Sandbox prüfen – der Agent
könnte z. B. `.git/hooks/`, `package.json`-Skripte, `Makefile` oder `compose.yaml` verändert haben:

```bash
cd ~/ai-sandboxed/mein-projekt
git status && git diff
ls .git/hooks | grep -v '\.sample$'     # sollte leer sein
```

Vom Container angelegte Dateien gehören auf dem Host einer fremden UID (`232071`); bearbeiten
geht per ACL, `chown`/`chmod` nur mit `sudo`.

---

## 11. Fehlerbehebung

| Problem | Lösung |
|---|---|
| `network sandbox declared as external, but could not be found` | `--context sandbox` vergessen |
| `failed to create endpoint sandbox on network sandbox: network … does not exist` | Daemon lief beim Start ohne `br_netfilter` → `sudo systemctl restart user@$(id -u sandbox).service`; dauerhaft: `./setup-host.sh --check`, ggf. `sudo ./setup-host.sh` |
| Container nach dem Booten nicht da | gewollt (kein Autostart) → `./sandbox-start.sh` |
| `FAIL Container veraltet` / `Could not resolve host: host.sandbox.internal` | `compose.yaml` geändert, Container nicht neu erstellt → `docker --context sandbox compose up -d` |
| `ssh: Could not resolve hostname <alias>` | Alias steht nicht als `Host <alias>` in `sandbox-ssh/config` (oder `./sandbox-ssh-sync.sh` nicht gelaufen) |
| `Read-only file system` | Pfad als tmpfs in `compose.yaml` ergänzen (siehe `../CLAUDE.md`) |
| `No space left` in `/tmp` | `size=` von `/tmp` in `compose.yaml` erhöhen (und ggf. `mem_limit`) |
| `Permission denied` beim Ausführen in `/tmp` | `/tmp` ist `noexec` → im Projekt unter `/data` arbeiten oder `TMPDIR=~/tmp` |
| `npm install -g …` / `apt install` im Container schlägt fehl | gewollt – in `install.sh` / `packages.txt` eintragen, neu bauen |
| Kein Internet nach ufw-Reload | `sudo /usr/local/sbin/sandbox-firewall.sh`, dann `sudo ./test.sh` |
| Daemon startet nicht | `sudo systemctl status sandbox-firewall` (ohne Firewall startet er bewusst nicht), dann `sudo -u sandbox XDG_RUNTIME_DIR=/run/user/1001 journalctl --user -u docker` |
| `Permission denied` in `/data/<projekt>` | `sudo ./setup-host.sh` (ACLs neu setzen) |
| Ollama / LAN-Server nicht erreichbar | `sudo ./test.sh` (Abschnitt 3a), `./sandbox-firewall.sh --check sandbox-allow.conf`, `journalctl -u sandbox-firewall-refresh` (Name nicht auflösbar oder Adresse verworfen?) |
| `UNPROTECTED PRIVATE KEY FILE` / `Bad owner or permissions` | `./sandbox-ssh-sync.sh`; meldet es ACLs: einmalig `sudo ./setup-host.sh` (setzt `.home/.ssh` auf 0700 ohne ACLs) |
| `Host key verification failed` | Host fehlt in `known_hosts` → pinnen (Abschnitt 9.1), nicht `StrictHostKeyChecking no` |
| `Could not resolve hostname` (LAN-Name) | Name in `sandbox-allow.conf`? `sudo systemctl start sandbox-firewall-refresh` (setzt `/etc/hosts` im Container) |
