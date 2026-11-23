# Plan: Netz-Ausnahmen per Config (Ollama lokal / im LAN)

Stand: 2026-10-19 – umgesetzt (siehe „Umsetzung“ am Ende).
Entscheidungen vom 2026-10-19:
- Ollama auf dem Host lauscht weiter auf `*:11434`.
- Die Host-IP ist nicht fest (DHCP), deshalb Rechnernamen statt IPs.

## Ziel

Gezielte Ausnahmen von Ziel 2 („kein Zugriff auf Host/LAN“) in **einer** Datei pflegen,
z. B. für Ollama auf dem Host oder auf einem LAN-Server. Alles, was nicht eingetragen ist, bleibt gesperrt.

## Ausgangslage

- Ollama läuft auf dem Host (`ollama.service`) und lauscht auf `*:11434`, also auf allen Interfaces. Ohne ufw-Regel ist es damit auch im LAN erreichbar, ohne Authentifizierung. Das bleibt so.
- Der Container-Verkehr verlässt den Host über slirp4netns als User `sandbox`. Gefiltert wird in der Chain `SANDBOX-OUT` (`OUTPUT`, owner-Match).
- rootlesskit sperrt zusätzlich `10.0.2.2` (Host-Loopback, `DISABLE_HOST_LOOPBACK=true`).
- Die IPs im LAN, auch die des Hosts, kommen per DHCP und können sich ändern.

## Config-Datei

`sandbox-allow.conf` im Projekt. `setup-host.sh` kopiert sie nach `/etc/sandbox/allow.conf`
(root:root, 0644). Die Firewall liest nur die Kopie, nie die Datei im Projekt.

```text
# Ausnahmen von der Netzsperre (Ziel 2) – eine Regel pro Zeile:
#   <ziel>[@<CIDR>] <proto> <port>[-<port>]   [# Kommentar]
# ziel:  host         = der Host selbst (im Container: host.sandbox.internal = 10.0.2.2)
#        Rechnername  = wird alle 2 Minuten neu aufgelöst (empfohlen bei DHCP)
#        IPv4         = einzelner Rechner
#        IPv4/CIDR    = Netz, mindestens /24
# @CIDR: nur bei Rechnernamen – aufgelöste IP muss in diesem Netz liegen
# proto: tcp | udp
host                                  tcp 11434   # Ollama auf dem Host
#gpu-server.fritz.box@192.168.0.0/24  tcp 11434   # Ollama-Server im LAN
#dev1.fritz.box@192.168.0.0/24        tcp 22      # Entwicklungsserver dev1 (SSH, siehe ssh-access.md)
#192.168.0.50                         tcp 11434   # alternativ feste IP
```

Die Validierung läuft in `sandbox-firewall.sh`. Bei einem Fehler in der Syntax bricht das Skript ab, die alten Regeln bleiben bestehen, und `test.sh` meldet FAIL.
- Ziel muss `host`, ein Rechnername, eine IPv4-Adresse oder ein CIDR mit Präfix /24 oder länger sein. Nicht erlaubt sind `0.0.0.0/0`, `/8`, `/16` und Multicast.
- Port ist Pflicht und liegt zwischen 1 und 65535. Ein Bereich darf höchstens 100 Ports umfassen.
- Für `host` gesperrt sind die Ports 22 (SSH auf den Host würde die Sandbox aushebeln), 53 (der DNS-Stub ist gesondert geregelt) sowie die Docker-API-Ports 2375 und 2376.

## Rechnernamen

iptables kann nicht nach Namen filtern. Ein Name in einer Regel wird beim Einfügen **einmal**
aufgelöst, danach steht dort nur die IP. Bei DHCP veraltet das. Deshalb gibt es drei Bausteine.

### a) Regelmäßig neu auflösen

- Erlaubte Ziele kommen in eine eigene Chain `SANDBOX-ALLOW`. `SANDBOX-OUT` ruft sie vor den DROP-Regeln auf.
- `sandbox-firewall.sh --refresh` baut nur `SANDBOX-ALLOW` neu, der Rest bleibt unverändert.
- Der systemd-Timer `sandbox-firewall-refresh.timer` ruft das alle 2 Minuten auf und einmal beim Boot.
- Aufgelöst wird mit `getent ahostsv4 <name>` auf dem Host, also über `/etc/hosts` und systemd-resolved.
- **Neue IP:** Ändert sich die IP eines Servers, gilt die neue IP spätestens nach 2 Minuten. Die alte ist danach wieder gesperrt.
- **Name nicht auflösbar:** Die Regel entfällt (fail-closed). Es gibt eine Warnung im Journal, und `test.sh` meldet FAIL.
- **Neuaufbau:** Die Chain wird in einer neuen Kette aufgebaut und dann umgehängt (`-I`/`-D`). Es gibt keinen Moment ohne Regeln, und zu viel geöffnet wird nie.

### b) Aufgelöste IPs prüfen (Schutz gegen falsche DNS-Antworten)

Wer den DNS-Server im LAN kontrolliert (z. B. den Router), könnte einen Namen auf ein anderes Ziel
zeigen lassen. Für jeden Namen gilt deshalb:
- höchstens 4 Adressen
- keine Loopback-Adresse, keine eigene Adresse des Hosts (dafür ist `host` da), nicht `0.0.0.0`
- keine Adresse in einem Docker-Netz des Hosts (Bridges von `docker0` und `br-*`)
- mit `@CIDR`: Die IP muss in diesem Netz liegen. Bei LAN-Servern wird das empfohlen.

Eine Adresse, die eine Prüfung verletzt, wird verworfen und protokolliert. Gültige Adressen desselben Namens bleiben erhalten.

### c) Gleiche Auflösung im Container

Im Container ist DNS bisher öffentlich (9.9.9.9). Dort sind LAN-Namen wie `dev1.fritz.box`
nicht auflösbar, und eine abweichende Auflösung würde nicht zur Firewall passen. Lösung in `compose.yaml`:

```yaml
    dns: [10.0.2.3, 9.9.9.9]   # 10.0.2.3 = slirp4netns-DNS -> Resolver des Hosts; Fallback öffentlich
```

- Host und Container lösen damit identisch auf.
- Der Weg ist nicht neu: `10.0.2.3` → `127.0.0.53` ist schon heute für den Daemon freigegeben (DNS-Stub-Ausnahme) und aus dem Container erreichbar. Er wird jetzt nur offiziell genutzt.
- `CLAUDE.md` wird angepasst: „DNS: Resolver des Hosts über slirp4netns, Fallback 9.9.9.9“. Interne Namen sind damit auflösbar, erreichbar sind aber nur die Ziele aus der Allowlist.
- **mDNS-Namen:** Namen, die nur per mDNS existieren (`*.local`, avahi), beantwortet systemd-resolved ggf. nicht. Abhilfe ist ein DNS-Name im Router (z. B. `*.fritz.box`) oder ein Eintrag in `/etc/hosts` auf dem Host, den resolved auch an den Stub ausliefert.
  - Ein Eintrag in `/etc/hosts` ist allerdings wieder eine feste IP.

## Umsetzung

### 1. Firewall (`sandbox-firewall.sh`)

```bash
# SANDBOX-ALLOW (per --refresh neu aufgebaut)
iptables -A SANDBOX-ALLOW -o lo -p tcp --dport 11434 -j ACCEPT   # host tcp 11434 (alle lokalen Adressen)
iptables -A SANDBOX-ALLOW -d 192.168.0.57 -p tcp --dport 22 -j ACCEPT   # dev1.fritz.box -> 192.168.0.57
```

`SANDBOX-OUT` springt nach `SANDBOX-ALLOW`. Ein Treffer dort führt zu `ACCEPT` und damit zum Ende der Prüfung. Ohne Treffer geht es zurück und weiter zu den DROP-Regeln. Reihenfolge in `SANDBOX-OUT`:
1. ESTABLISHED
2. DNS-Stub
3. `-j SANDBOX-ALLOW`
4. `-o lo` DROP
5. private Netze DROP
6. RETURN

Die Regeln mit `ACCEPT` in `SANDBOX-ALLOW` stehen nur in dieser Chain. Erreichbar ist sie ausschließlich über den owner-Match auf User `sandbox`, andere Prozesse auf dem Host sind nicht betroffen.

Neue Optionen:
- `--check <datei>`: Validierung ohne Änderung, für Tests und vor dem Einspielen
- `--refresh`: nur Namen neu auflösen und `SANDBOX-ALLOW` neu aufbauen

### 2. Host-Erreichbarkeit (`setup-host.sh`)

- Enthält `allow.conf` mindestens eine `host`-Regel, setzt `setup-host.sh` in `override.conf` `DOCKERD_ROOTLESS_ROOTLESSKIT_DISABLE_HOST_LOOPBACK=false` und startet den Daemon neu. Ohne `host`-Regel bleibt der Wert auf `true`.
- Im Container ist der Host dann immer unter `10.0.2.2` erreichbar, unabhängig von DHCP. slirp4netns leitet das auf `127.0.0.1` des Hosts weiter. Die Firewall lässt davon nur die eingetragenen Ports durch.
- Außerdem installiert `setup-host.sh` den Refresh-Timer und spielt `allow.conf` erst nach erfolgreichem `--check` ein.

`compose.yaml`:

```yaml
    dns: [10.0.2.3, 9.9.9.9]
    extra_hosts:
      - "host.sandbox.internal:10.0.2.2"
    environment:
      OLLAMA_HOST: http://host.sandbox.internal:11434   # ollama-CLI, viele Libraries
```

Für einen Ollama-Server im LAN wird stattdessen `OLLAMA_HOST: http://gpu-server.fritz.box:11434` gesetzt.

### 3. Tools anbinden (Doku in `README.md`)

opencode (`/data/.home/.config/opencode/opencode.json`):

```json
{
  "provider": {
    "ollama": {
      "npm": "@ai-sdk/openai-compatible",
      "options": { "baseURL": "http://host.sandbox.internal:11434/v1" },
      "models": { "qwen3-coder:30b": {} }
    }
  }
}
```

Claude Code lässt sich nur auf Ollama umstellen, wenn die installierte Ollama-Version die
Anthropic-kompatible API bietet: `ANTHROPIC_BASE_URL=http://host.sandbox.internal:11434`. Das wird bei der Umsetzung geprüft.

### 4. Tests (`test.sh` + `--check`)

- **Gewolltes Verhalten:** Jedes Ziel aus `allow.conf` ist erreichbar. Für Ollama: `curl -fsS http://host.sandbox.internal:11434/api/version`.
- **Grenzfall Port:** Ein anderer Port auf demselben Ziel ist gesperrt, und der DROP-Zähler steigt. Beispiele: `10.0.2.2:22` und `10.0.2.2:5432`, ein LAN-Server auf Port 80.
- **Grenzfall Name:**
  - Ein Test-Name in `/etc/hosts` wird von IP A auf IP B umgestellt. Nach `--refresh` ist B erlaubt und A gesperrt.
  - Ein nicht auflösbarer Name ergibt keine Regel.
  - Ein Name, der auf `127.0.0.1` oder außerhalb von `@CIDR` zeigt, wird verworfen.
- **Gewollter Fehler:** `--check` mit `0.0.0.0/0 tcp 1-65535`, `host tcp 22` oder `10.0.0.0/8 tcp 80` endet mit Exit ≠ 0.
- **Ohne `host`-Regel:** `10.0.2.2` ist komplett gesperrt, wie bisher.
- **DNS:** Der Container löst einen LAN-Namen auf, und das Ergebnis stimmt mit `getent` auf dem Host überein.

### 5. Doku

- `CLAUDE.md`:
  - Ziel 2 lautet dann „Ausnahmen nur über `sandbox-allow.conf`“.
  - Neu in der Verbotsliste: Ausnahmen an der Datei vorbei, Regeln breiter als /24.
  - Neu bei den Eckdaten: DNS über den Host-Resolver.
- `README.md` bekommt einen Abschnitt „Ollama und LAN-Dienste nutzen“.

## Risiken

| Risiko | Bewertung | Gegenmaßnahme |
|---|---|---|
| Ollama-API hat keine Authentifizierung. Code in der Sandbox kann Modelle laden, löschen und per `pull` die Platte füllen. | mittel | Ollama aktuell halten (es gab mehrere CVEs, z. B. Path Traversal 2024). Optional, als Phase 2: ein Proxy, der nur `/api/chat`, `/api/generate`, `/api/tags` und `/v1/*` durchlässt |
| Mit `host`-Regel entfällt die rootlesskit-Sperre für den Host-Loopback, nur die Firewall schützt dann noch `127.0.0.1:*` (z. B. lokale Dev-Server). | mittel | Die Firewall ist fail-closed (`Requires=`). `test.sh` prüft andere Loopback-Ports aktiv. |
| Eine manipulierte DNS-Antwort zeigt auf ein anderes LAN-Ziel. Der Port bleibt derselbe. | gering–mittel | IP-Prüfung (b), `@CIDR`, für kritische Server feste DHCP-Reservierung |
| Der Container kann über den Host-Resolver interne DNS-Namen auflösen (Informationsabfluss). | gering | Heute schon über 10.0.2.3 möglich. Erreichbar ist nur die Allowlist. |
| Ein Fehler in `allow.conf` öffnet zu viel. | gering | `--check` vor dem Einspielen (/24, maximal 100 Ports, Sperrports für `host`), Review per `git diff` |

## Aufwand

ca. 3–4 h:
- Parser und Validierung in Bash
- Chain `SANDBOX-ALLOW` mit Refresh-Timer
- Anpassungen an `setup-host.sh` und `compose.yaml`
- Tests und Doku

## Umsetzung (2026-10-19)

Umgesetzt wie geplant, Abweichungen und Ergänzungen:

- **Atomarer Aufbau:** Beide Chains werden per `iptables-restore --noflush` in einer Transaktion gesetzt
  (`-F` + `-A`), auch im Vollmodus. Das alte Flush-dann-Aufbauen hatte einen kurzen Moment ohne Regeln.
- **Bridges vor den Ausnahmen gesperrt:** `-o docker0`, `-o br-+`, `-o virbr+` → DROP stehen vor
  `-j SANDBOX-ALLOW`. Ein später angelegtes Docker-Netz im Bereich einer Ausnahme bleibt so gesperrt.
- **`! -o lo` für alle Nicht-`host`-Regeln:** Ein Netz wie `192.168.0.0/24` enthält die Host-IP; ohne
  `! -o lo` wäre z. B. SSH auf den Host offen gewesen. Exakte Host-IPs lehnt `--check` ab („dafür: host“).
- **`@CIDR`** muss ebenfalls mindestens /24 sein und darf keine Bridge-Netze überschneiden.
- **Netze** müssen als Netzadresse ohne Host-Bits angegeben werden (`192.168.0.0/24`, nicht `.5/24`).
- **Kommentare** in den Regeln (`allow:<zeile> <ziel>`) – `test.sh` ordnet damit Treffer und Regeln zu.
- **Änderungen** an `SANDBOX-ALLOW` werden nur bei Abweichung protokolliert (`/run/sandbox-firewall.allow`).
- Refresh-Unit mit `Requisite=sandbox-firewall.service`: ohne Firewall kein Refresh.
- Claude Code mit Ollama: Host hat Ollama 0.17.7 (Anthropic-API ab 0.14) → in `README.md` dokumentiert.
- Nicht automatisiert: Test „IP-Wechsel eines Namens“ (würde `/etc/hosts` ändern). Stattdessen prüft
  `test.sh`, dass `--refresh` idempotent ist und Container und Host gleich auflösen.

Dateien: `sandbox-allow.conf`, `sandbox-firewall.sh`, `setup-host.sh` (Abschnitt 3 + Loopback-Schalter),
`compose.yaml` (dns, extra_hosts, `OLLAMA_HOST`), `test.sh` (3, 3a–3c), `README.md` Abschnitt 8.

### Änderung 2026-10-19: Rechnernamen in `/etc/hosts` des Containers

Anlass: `llm-lokal.local` (mDNS/avahi) löst nur der Host auf (`nsswitch: mdns4_minimal`), systemd-resolved
und damit `10.0.2.3` nicht. `sandbox-firewall.sh` (Vollmodus und `--refresh`) schreibt deshalb die
gültigen Adressen aller Rechnernamen in einen Block `# BEGIN sandbox-allow … # END sandbox-allow`
der Hosts-Datei des Containers (`HostsPath` aus `docker inspect`):

- Lesen/Schreiben **als User `sandbox`** (`runuser`): Der Pfad kommt vom rootless-Daemon, also von dem
  User, den die Sandbox kontrolliert – als root wäre das ein Schreib-Primitiv auf beliebige Dateien.
- In place (`tee`), da `/etc/hosts` per Bind-Mount im Container hängt (Inode muss bleiben); nur bei Änderung.
- Docker schreibt die Datei beim Containerstart neu → Block fehlt bis zum nächsten Refresh (≤ 2 min);
  `test.sh` ruft `--refresh` vorab auf.
- `test.sh` 3a vergleicht jetzt die Auflösung im Container mit den Adressen der Firewall-Regeln.
