# Plan: SSH-Zugriff aus der Sandbox auf Entwicklungsserver

Stand: 2026-10-19 – umgesetzt (siehe „Umsetzung“ am Ende). Hängt ab von `allowlist-ollama.md` (Netz-Ausnahmen, Rechnernamen, DNS im Container).

## Ziel

Aus der Sandbox per SSH (und `git` über SSH) auf ausdrücklich freigegebene Entwicklungsserver.
Die Keys des Hosts (`~/.ssh` von `USER`) gelangen **nie** in die Sandbox.

## Grundsatz

Alles, was die Sandbox benutzen kann, kann auch ein Agent oder Schadcode in der Sandbox benutzen
und ins Internet schicken. Die Sicherheit kommt deshalb aus vier Dingen:

1. **eigene Keys** nur für die Sandbox, je Server oder Zweck getrennt
2. **Einschränkungen auf dem Server**: eigener User, `from=`, kein sudo
3. **Netz-Freigabe** pro Server und Port in `sandbox-allow.conf`
4. **gepinnte Host-Keys**, kein blindes Akzeptieren unbekannter Server

## Netz

| Server | Freigabe nötig? |
|---|---|
| im LAN (z. B. `dev1.fritz.box`) | ja: `dev1.fritz.box@192.168.0.0/24 tcp 22  # dev1` in `sandbox-allow.conf` (Name wird alle 2 Minuten neu aufgelöst) |
| im Internet (GitHub, Hetzner …) | nein, ist bereits erreichbar |
| der Host selbst | **nein, nicht vorgesehen**. SSH auf den Host würde die Sandbox komplett aushebeln |

Die Validierung in `sandbox-firewall.sh` lehnt `host tcp 22` ab.

## Ablage

`~/.ssh` im Container ist `/data/.home/.ssh`, auf dem Host `ai-sandboxed/.home/.ssh`.

```text
/data/.home/.ssh/
├── config              # 0600, Hosts der Sandbox
├── known_hosts         # 0600, vorab befüllt (gepinnt)
├── id_dev1_ed25519     # 0600, mit Passphrase
└── id_dev1_ed25519.pub
```

Die Vorlage liegt im Projekt unter `ssh/config.example`. Die echte `config` gehört **nicht** ins Projekt, weil sie Hostnamen und Benutzer enthält.

### Rechte (Stolperfalle)

OpenSSH verweigert Keys, die für die Gruppe lesbar erscheinen („UNPROTECTED PRIVATE KEY FILE“).
Die ACL-Maske aus `setup-host.sh` zeigt sich aber als Gruppenrechte. Daher:

- `setup-host.sh` nimmt `.home/.ssh` von den ACLs aus (`find … -path "$DATA_DIR/.home/.ssh" -prune`).
- Das Verzeichnis wird mit `0700` angelegt, Eigentümer ist die Container-UID, ohne Default-ACL (`setfacl -b`).
- Keys werden **im Container** erzeugt. Sie gehören damit `app` und haben `0600`.
- Folge: `USER` kann `.home/.ssh` auf dem Host nur mit `sudo` lesen. Das ist gewollt.

## Ablauf: neuen Server freigeben

### 1. Key im Container erzeugen

```bash
docker --context sandbox compose exec sandbox bash
ssh-keygen -t ed25519 -f ~/.ssh/id_dev1_ed25519 -C "sandbox@$(hostname)-dev1"   # mit Passphrase
cat ~/.ssh/id_dev1_ed25519.pub
```

### 2. Auf dem Server (einmalig, als Admin)

```bash
sudo useradd -m -s /bin/bash sandbox-dev        # eigener User, nicht in sudo/docker
sudo -u sandbox-dev mkdir -p ~sandbox-dev/.ssh
# authorized_keys – eine Zeile:
from="192.168.0.0/24",no-agent-forwarding,no-X11-forwarding,no-port-forwarding ssh-ed25519 AAAA… sandbox-dev1
```

- `from=` begrenzt, von wo der Key benutzt werden darf. Da die Host-IP per DHCP wechselt (keine feste Zuweisung, Entscheidung 2026-10-19):
  - **LAN-Server:** das LAN-Netz eintragen (`from="192.168.0.0/24"`). Ein abgeflossener Key nützt dann außerhalb des LANs nichts, innerhalb aber schon.
  - **Server im Internet:** Die öffentliche IP des Anschlusses ist meist ebenfalls dynamisch. Möglich ist ein DynDNS-Name (`from="meinanschluss.dyndns.example"`), der aber `UseDNS yes` in der `sshd_config` des Servers erfordert und dort Lookups kostet. Sonst ohne `from=` und dafür strikter mit `restrict` und `command=`.
  - Hostnamen in `from=` funktionieren generell nur mit `UseDNS yes` und sind fälschbar, wenn der Angreifer den Reverse-DNS kontrolliert. Netzbereiche sind robuster.
- `no-port-forwarding` verhindert, dass der Server als Sprungbrett ins übrige LAN dient. Das würde die Firewall umgehen.
- Für reine Deploy- oder Git-Keys zusätzlich `command="…"` bzw. `restrict` setzen.

### 3. Netz freigeben (nur bei LAN-Servern)

```text
# sandbox-allow.conf
dev1.fritz.box@192.168.0.0/24  tcp 22   # dev1
```

Danach `sudo ./setup-host.sh` und `sudo ./test.sh`.

### 4. Host-Key pinnen und Config eintragen

Den Fingerprint auf dem Server ablesen (`ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub`) und dann:

```bash
# im Container
ssh-keyscan -t ed25519 dev1.fritz.box >> ~/.ssh/known_hosts   # Name wird über den Host-Resolver aufgelöst
ssh-keygen -lf ~/.ssh/known_hosts      # Fingerprint mit dem Server vergleichen!
```

`~/.ssh/config`:

```text
Host *
    StrictHostKeyChecking yes        # keine unbekannten Hosts
    ForwardAgent no
    ForwardX11 no
    IdentitiesOnly yes               # nur den angegebenen Key anbieten
    AddKeysToAgent yes
    ServerAliveInterval 30

Host dev1
    HostName dev1.fritz.box          # Name statt IP (DHCP)
    CheckHostIP no                   # IP darf wechseln, Host-Key bleibt gepinnt
    User sandbox-dev
    IdentityFile ~/.ssh/id_dev1_ed25519
```

### 5. Nutzung mit Passphrase und Agent im Container

```bash
eval "$(ssh-agent -t 4h)"     # Agent nur in dieser Shell; Socket in /tmp (tmpfs)
ssh-add ~/.ssh/id_dev1_ed25519 # Passphrase einmal eingeben
ssh dev1
claude                        # der Agent kann dev1 nutzen, solange ssh-agent läuft
```

Die Key-Datei auf der Platte ist verschlüsselt. Fließt sie ab, ist sie ohne Passphrase nutzlos.
Solange der Agent läuft, kann Code in der Sandbox den Key aber **benutzen**, nur nicht auslesen.

## Verworfene Alternativen

| Alternative | Warum nicht |
|---|---|
| `~/.ssh` des Hosts mounten | Alle Keys und Ziele von `USER` wären offen. Verstößt gegen Ziel 3. |
| Agent-Forwarding vom Host (Socket mounten) | Zusätzlicher Host-Mount. Alle Keys im Host-Agent wären nutzbar. Rechte über die UID-Grenze sind aufwendig. |
| Eigener ssh-agent auf dem Host mit `ssh-add -c` (Bestätigung pro Nutzung) | Sicherste Variante, braucht aber einen Socket-Mount und eine GUI-Askpass. Phase 2, falls nötig. |
| Key ohne Passphrase | Ein abgeflossener Key wäre sofort nutzbar. Höchstens für Deploy-Keys mit `command=` vertretbar. |

## Umsetzung (Aufgaben)

1. `setup-host.sh`: `.home/.ssh` von den ACLs ausnehmen, anlegen mit `0700` und Eigentümer CUID.
2. `ssh/config.example` und `ssh/authorized_keys.example` im Projekt.
3. `sandbox-firewall.sh`: `host tcp 22` ablehnen (Teil der Validierung aus `allowlist-ollama.md`).
4. `README.md`: Abschnitt „Entwicklungsserver per SSH“ mit dem Ablauf oben.
5. Optional `packages.txt`: `openssh-client` ist schon drin, sonst nichts nötig.

## Tests (`test.sh`)

- **Gewolltes Verhalten:** Für jeden LAN-Eintrag mit Port 22 in `allow.conf` öffnet sich die TCP-Verbindung (`</dev/tcp/ip/22`).
- **Grenzfall:** Ein anderer Port auf demselben Server ist gesperrt, und der DROP-Zähler steigt.
- **Gewollter Fehler:**
  - `host tcp 22` in einer Test-`allow.conf` lässt `sandbox-firewall.sh --check` mit Exit ≠ 0 abbrechen.
  - `ssh -o BatchMode=yes` zu einem Host, der nicht in `known_hosts` steht, schlägt fehl (`StrictHostKeyChecking`).
- **Rechte:** `stat -c %a /data/.home/.ssh` ergibt `700`, `getfacl` zeigt keine Einträge für `USER`.

## Aufwand

ca. 1–2 h, zusätzlich zur Allowlist.

## Umsetzung (2026-10-19)

- `setup-host.sh` legt `.home` und `.home/.ssh` an. `.ssh`: `setfacl -R -P -b`, `chown -R -h` auf die
  Container-UID, `0700`, Dateien `go-rwx`. Die ACL-`find`s nehmen `.ssh` per `-prune` aus.
  Ein Symlink an Stelle von `.ssh` führt zum Abbruch.
- Vorlagen: `ssh/config.example`, `ssh/authorized_keys.example`.
- `host tcp 22` lehnt `sandbox-firewall.sh --check` ab (auch in Bereichen wie `20-30`).
- `test.sh` 4a: `.ssh` = `700`/Container-UID, keine ACLs, im Container schreibbar.
  Erlaubte LAN-Ports (auch 22) prüft 3a generisch für jeden Eintrag der `allow.conf`.
- Nicht automatisiert: `StrictHostKeyChecking`-Test (braucht einen echten SSH-Server).
- Anleitung: `README.md` Abschnitt 9.

### Änderung 2026-10-19: Keys vom Host kopieren statt im Container erzeugen

Auf Wunsch: Keys (auch ohne Passphrase) und `config` werden auf dem Host in
`~/sandbox-ssh/` erzeugt bzw. gepflegt. Statt eines Mounts (weiterer Host-Mount, und
OpenSSH lehnt Dateien ab, die im Container `nobody` gehören) kopiert `setup-host.sh` (6a) sie nach `.home/.ssh`:

- Schreiben ausschließlich als Container-UID (`setpriv`), root liest nur die Quelle → ein im Container
  untergeschobener Symlink kann root nicht auf fremde Dateien umlenken.
- Rechte: privat `0600`, `.pub` `0644`; nur normale Dateien mit Namen `[A-Za-z0-9._-]`.
- Manifest `~/.ssh/.from-sandbox-ssh`: in der Quelle gelöschte Dateien werden im Container entfernt.
- `sandbox-ssh/` darf weder in Data-Verzeichnis noch Sandbox-Projekt liegen (und umgekehrt), Warnung, wenn nicht `0700`.
- Risiko ohne Passphrase: Key ist aus der Sandbox kopierbar → nur mit `from=`/eigenem User/`no-port-forwarding` vertretbar.
- `test.sh` 4a: Dateien identisch zur Quelle, Rechte/Eigentümer, Quelle `0700`.
