#!/usr/bin/env bash
# Prüft die Isolation des laufenden Containers im rootless-Daemon.
# Aufruf: sudo ./test.sh          (Container muss laufen: ./sandbox-start.sh)
#         sudo ./test.sh --boot   simuliert vorher einen Boot (Neustart user@<uid sandbox>): Container darf
#                                 nicht von selbst starten, ./sandbox-start.sh muss ohne setup-host.sh reichen
set -uo pipefail
C=sandbox
SBX_USER=sandbox                   # muss zu SBX_USER in setup-host.sh passen
APP_UID=1000
SYS_SOCK=unix:///var/run/docker.sock
ALLOW_CONF=/etc/sandbox/allow.conf
FW=/usr/local/sbin/sandbox-firewall.sh
DIR="$(cd "$(dirname "$0")" && pwd)"
rc=0
ok()   { echo "OK    $*"; }
fail() { echo "FAIL  $*"; rc=1; }
warn() { echo "WARN  $*"; }

# Pfade aus .env (gemeinsam mit compose.yaml und den Skripten); ungültig -> Abbruch
conf_path() {
    local v
    [[ -f $DIR/.env ]] || { echo "FAIL  $DIR/.env fehlt – cp .env.example .env und Pfade anpassen" >&2; exit 1; }
    v=$(sed -n "s/^$1=//p" "$DIR/.env" 2>/dev/null | tail -n 1)
    [[ $v =~ ^/[A-Za-z0-9._/-]+$ && /$v/ != */../* && $v != */USER/* ]] \
        || { echo "FAIL  $1 fehlt oder ungültig in $DIR/.env (Platzhalter USER ersetzen?)" >&2; exit 1; }
    printf '%s\n' "${v%/}"
}
DATA_DIR=$(conf_path DATA_DIR) || exit 1
SSH_SRC=$(conf_path SSH_SRC) || exit 1
[[ $DATA_DIR == /home/?*/?* ]] && ok ".env: DATA_DIR=$DATA_DIR unterhalb eines Home-Verzeichnisses" \
    || fail ".env: DATA_DIR=$DATA_DIR nicht unter /home/<user>/<verzeichnis>"

MODULES="ip_tables bridge br_netfilter"             # muss zu MODULES in setup-host.sh passen
MODLOAD=/etc/modules-load.d/sandbox-rootless.conf
BOOT=0
case ${1:-} in
    "")     ;;
    --boot) BOOT=1 ;;
    *)      echo "unbekannte Option '$1' (--boot)"; exit 1 ;;
esac

[[ $EUID -eq 0 ]] || { echo "als root ausführen"; exit 1; }
SUID=$(id -u "$SBX_USER" 2>/dev/null) || { echo "User $SBX_USER fehlt – setup-host.sh ausführen"; exit 1; }
D=(docker -H "unix:///run/user/$SUID/docker.sock")
ex() { "${D[@]}" exec "$C" "$@"; }
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
HOST_USER=${SUDO_USER:-}
# as_user <befehl…>: als Host-User mit dessen HOME (Docker-Context liegt in ~/.docker)
as_user() { runuser -u "$HOST_USER" -- env HOME="$(getent passwd "$HOST_USER" | cut -d: -f6)" PATH=/usr/local/bin:/usr/bin:/bin "$@"; }

# B. Boot-Festigkeit: Module dauerhaft, Reihenfolge, kein Autostart
for m in $MODULES; do
    [[ -d /sys/module/$m ]] && ok "Kernelmodul $m geladen" || fail "Kernelmodul $m nicht geladen"
    grep -qx "$m" "$MODLOAD" 2>/dev/null && ok "$m in $MODLOAD (beim Boot)" \
        || fail "$m fehlt in $MODLOAD – setup-host.sh ausführen"
done
grep -q '^After=.*systemd-modules-load.service' "/etc/systemd/system/user@$SUID.service.d/sandbox-firewall.conf" 2>/dev/null \
    && ok "user@$SUID startet nach systemd-modules-load" || fail "user@$SUID ohne After=systemd-modules-load – setup-host.sh ausführen"
if (( BOOT )); then
    if [[ -z $HOST_USER ]]; then
        fail "--boot braucht sudo (SUDO_USER)"
    else
        echo "Boot-Simulation: Neustart user@$SUID.service …"
        systemctl restart "user@$SUID.service"
        for _ in {1..30}; do "${D[@]}" info >/dev/null 2>&1 && break; sleep 1; done
        "${D[@]}" info >/dev/null 2>&1 && ok "Daemon nach Neustart erreichbar" || fail "Daemon nach Neustart nicht erreichbar"
        [[ $("${D[@]}" inspect -f '{{.State.Running}}' "$C" 2>/dev/null) == true ]] \
            && fail "Container startet von selbst (restart-Policy?)" || ok "Container startet nicht von selbst"
        as_user "$DIR/sandbox-start.sh" --no-ssh >"$TMP/start.log" 2>&1 \
            && ok "sandbox-start.sh als $HOST_USER nach Neustart erfolgreich (ohne setup-host.sh)" \
            || { fail "sandbox-start.sh nach Neustart fehlgeschlagen:"; sed 's/^/      /' "$TMP/start.log"; }
    fi
fi

"${D[@]}" inspect "$C" >/dev/null 2>&1 || { echo "Container $C läuft nicht im rootless-Daemon von $SBX_USER – ./sandbox-start.sh"; exit 1; }
[[ $("${D[@]}" inspect -f '{{.HostConfig.RestartPolicy.Name}}' "$C") == no ]] \
    && ok "restart-Policy no (Start nur über sandbox-start.sh)" || fail "restart-Policy nicht 'no' – compose.yaml / compose up -d"

# S. sandbox-start.sh: gewünschtes Verhalten (idempotent bei laufendem Container) und gewollte Fehler
if [[ -n $HOST_USER ]]; then
    as_user "$DIR/sandbox-start.sh" --no-ssh >"$TMP/start.log" 2>&1 \
        && ok "sandbox-start.sh bei laufendem Container erfolgreich" \
        || { fail "sandbox-start.sh fehlgeschlagen:"; sed 's/^/      /' "$TMP/start.log"; }
    SANDBOX_CONTEXT=default as_user "$DIR/sandbox-start.sh" --no-ssh >/dev/null 2>&1 \
        && fail "sandbox-start.sh startet mit Context default (System-Docker)" \
        || ok "sandbox-start.sh verweigert Context default (System-Docker)"
    SANDBOX_CONTEXT=gibt-es-nicht-test as_user "$DIR/sandbox-start.sh" --no-ssh >/dev/null 2>&1 \
        && fail "sandbox-start.sh mit unbekanntem Context erfolgreich" || ok "sandbox-start.sh: unbekannter Context -> Fehler"
fi
"$DIR/sandbox-start.sh" --no-ssh >/dev/null 2>&1 && fail "sandbox-start.sh läuft als root" \
    || ok "sandbox-start.sh verweigert root"
"$DIR/setup-host.sh" --bogus >/dev/null 2>&1 && fail "setup-host.sh akzeptiert unbekannte Option" \
    || ok "setup-host.sh lehnt unbekannte Option ab"
pid=$("${D[@]}" inspect -f '{{.State.Pid}}' "$C")

# Container aktuell? (compose.yaml geändert, aber nicht neu erstellt -> alte dns/extra_hosts/env)
want_hash=$("${D[@]}" compose -f "$DIR/compose.yaml" config --hash "$C" 2>/dev/null | awk '{print $2}')
have_hash=$("${D[@]}" inspect -f '{{index .Config.Labels "com.docker.compose.config-hash"}}' "$C")
[[ -n $want_hash && $want_hash == "$have_hash" ]] && ok "Container entspricht compose.yaml" \
    || fail "Container veraltet (compose.yaml geändert) – docker --context sandbox compose up -d"
# Ohne DATA_DIR aus .env darf compose nicht starten (kein Mount mit leerem/falschem Pfad)
"${D[@]}" compose -f "$DIR/compose.yaml" --env-file /dev/null config >/dev/null 2>&1 \
    && fail "compose.yaml läuft ohne DATA_DIR aus .env" || ok "compose.yaml verlangt DATA_DIR aus .env"

# 0. Richtiger Daemon, System-Docker unberührt, Firewall aktuell
"${D[@]}" info --format '{{json .SecurityOptions}}' | grep -q rootless \
    && ok "Daemon ist rootless (User $SBX_USER)" || fail "Daemon ist NICHT rootless"
docker -H "$SYS_SOCK" inspect "$C" >/dev/null 2>&1 \
    && fail "Container $C existiert auch im System-Docker" || ok "kein Container $C im System-Docker"
docker -H "$SYS_SOCK" network inspect sandbox >/dev/null 2>&1 \
    && fail "Netz sandbox existiert im System-Docker (Schutz gegen falschen Daemon fehlt)" \
    || ok "Netz sandbox fehlt im System-Docker (compose ohne --context schlägt fehl)"
systemctl is-active -q sandbox-firewall && ok "sandbox-firewall.service aktiv" || fail "sandbox-firewall.service inaktiv"
systemctl is-active -q sandbox-firewall-refresh.timer && ok "sandbox-firewall-refresh.timer aktiv" \
    || fail "sandbox-firewall-refresh.timer inaktiv (Rechnernamen werden nicht neu aufgelöst)"
cmp -s "$DIR/sandbox-firewall.sh" "$FW" && ok "$FW aktuell" \
    || fail "$FW weicht von sandbox-firewall.sh ab – setup-host.sh ausführen"
if [[ -f $DIR/sandbox-allow.conf ]]; then
    cmp -s "$DIR/sandbox-allow.conf" "$ALLOW_CONF" && ok "$ALLOW_CONF = sandbox-allow.conf" \
        || fail "$ALLOW_CONF weicht von sandbox-allow.conf ab – sudo ./setup-host.sh --allow"
fi

# 1. UID-Mapping
subuid=$(awk -F: -v u="$SBX_USER" '$1==u{print $2; exit}' /etc/subuid)
root_map=$(awk '$1==0{print $2}' "/proc/$pid/uid_map")
[[ $root_map == "$SUID" ]] && ok "root im Container = Host-User $SBX_USER ($SUID)" \
    || fail "root im Container = Host-UID $root_map"
huid=$(awk '/^Uid:/{print $2}' "/proc/$pid/status")
CUID=$((subuid + APP_UID - 1))
[[ $huid == "$CUID" ]] && ok "Container-UID $APP_UID = Host-UID $huid (kein echter User)" \
    || fail "Prozess läuft als Host-UID $huid, erwartet $CUID"

# 2. Internet + DNS
ex curl -fsS -m 10 -o /dev/null https://example.com && ok "Internet erreichbar" || fail "kein Internet"
ex getent hosts example.com >/dev/null && ok "DNS im Container (über Host-Resolver)" || fail "DNS im Container"

# 3. Host + LAN gesperrt: Verbindung darf nicht zustande kommen UND die Firewall muss
#    verworfen haben (slirp4netns meldet auch bei DROP „refused“, daher Zähler prüfen)
drops() { iptables -L SANDBOX-OUT -v -x -n | awk '$3=="DROP"{s+=$1} END{print s+0}'; }
# accepts <n>: Treffer der Ausnahme aus Zeile <n> von allow.conf
accepts() { iptables -L SANDBOX-ALLOW -v -x -n | awk -v c="/* allow:$1 " 'index($0, c){s+=$1} END{print s+0}'; }
hostip=$(ip route get 1.1.1.1 | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}')
lan=$(ip route | awk '/^default/{print $3; exit}')
# Der rootless-Daemon hat einen eigenen Netz-Namespace mit eigener docker0 (172.17.0.1) und dem
# Netz sandbox. Ziele, die dort lokal sind, erreichen den Host nie -> nur Ziele prüfen, die den
# Namespace über tap0 (slirp4netns) verlassen.
nspid=$(cat "/run/user/$SUID/dockerd-rootless/child_pid")
via_host() { nsenter -t "$nspid" -n ip route get "$1" 2>/dev/null | grep -q " dev tap0 "; }
# expect_blocked <ip>:<port> [<anzeige>]
expect_blocked() {
    local target=$1 label=${2:-$1} ip=${1%:*} port=${1#*:} before after r
    if ! via_host "$ip"; then
        ok "$label im rootless-Namespace lokal – Host darüber nicht adressierbar"
        return
    fi
    before=$(drops)
    ex timeout 5 bash -c "</dev/tcp/$ip/$port" 2>/dev/null
    r=$?
    after=$(drops)
    if   (( r == 0 ));         then fail "$label VERBINDUNG MÖGLICH"
    elif (( after > before )); then ok   "$label gesperrt (Firewall-DROP)"
    else                            fail "$label nicht erreicht, aber Firewall griff nicht (rc=$r)"
    fi
}
# Bridge-IP des Hosts (System-Docker/libvirt), die im Namespace nicht verdeckt ist
bridge=$(ip -4 -o addr show scope global | awk '{sub(/\/.*/,"",$4); print $4}' \
    | while read -r a; do [[ $a != "$hostip" ]] && via_host "$a" && { echo "$a"; break; }; done)
other=$(docker -H "$SYS_SOCK" ps -q | head -1 | xargs -r docker -H "$SYS_SOCK" inspect \
    -f '{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}' | awk '{print $1}')
for target in "$hostip:22" "$lan:80" ${bridge:+"$bridge:80"} ${other:+"$other:80"}; do
    expect_blocked "$target"
done
# Host-Loopback über slirp4netns (10.0.2.2). Ohne host-Regel sperrt schon rootlesskit, mit
# host-Regel nur die Firewall -> dann muss der DROP-Zähler steigen.
has_host=0
[[ -f $ALLOW_CONF ]] && awk '{sub(/#.*/, "")} $1=="host"{f=1} END{exit !f}' "$ALLOW_CONF" && has_host=1
if (( has_host )); then
    expect_blocked 10.0.2.2:22   "10.0.2.2:22 (Host-SSH)"
    expect_blocked 10.0.2.2:5432 "10.0.2.2:5432 (anderer Host-Port)"
else
    ex timeout 5 bash -c "</dev/tcp/10.0.2.2/22" 2>/dev/null \
        && fail "10.0.2.2:22 (Host-Loopback) VERBINDUNG MÖGLICH" || ok "10.0.2.2:22 (Host-Loopback) gesperrt"
    ex timeout 5 bash -c "</dev/tcp/10.0.2.2/11434" 2>/dev/null \
        && fail "10.0.2.2:11434 ohne host-Regel erreichbar" || ok "10.0.2.2:11434 ohne host-Regel gesperrt"
fi

# 3a. Ausnahmen aus allow.conf: erlaubter Port offen, anderer Port desselben Ziels gesperrt
# expect_allowed <zeile> <ziel> <port> <anzeige>
expect_allowed() {
    local n=$1 target=$2 port=$3 label=$4 before after r
    before=$(accepts "$n")
    ex timeout 5 bash -c "</dev/tcp/$target/$port" 2>/dev/null
    r=$?
    after=$(accepts "$n")
    if   (( r == 0 ));         then ok   "$label erreichbar (Ausnahme)"
    elif (( after > before )); then warn "$label: Firewall lässt durch, aber kein Dienst auf Port $port?"
    else                            fail "$label trotz Ausnahme nicht erreichbar (rc=$r)"
    fi
}
# Refresh vorab: setzt auch /etc/hosts im Container (nach Neustart sonst bis zu 2 min veraltet)
SANDBOX_USER=$SBX_USER "$FW" --refresh >/dev/null 2>&1 || fail "--refresh fehlgeschlagen"
if [[ -f $ALLOW_CONF ]]; then
    while read -r n target proto ports; do
        [[ $proto == tcp ]] || { ok "allow:$n $target $proto $ports – udp nicht aktiv geprüft"; continue; }
        lo=${ports%-*}; hi=${ports#*-}; blocked_port=$((hi < 65535 ? hi + 1 : lo - 1))
        case $target in
            host)
                expect_allowed "$n" host.sandbox.internal "$lo" "host.sandbox.internal:$lo"
                if [[ $lo == 11434 ]]; then
                    ex curl -fsS -m 10 -o /dev/null http://host.sandbox.internal:11434/api/version \
                        && ok "Ollama-API auf dem Host erreichbar" || warn "Ollama-API auf dem Host antwortet nicht"
                fi
                expect_blocked "10.0.2.2:$blocked_port" "host:$blocked_port (nicht freigegeben)" ;;
            */*)
                ok "allow:$n $target – Netz, nicht aktiv geprüft" ;;
            *)
                name=${target%@*}
                addrs=$(getent ahostsv4 "$name" | awk '{print $1}' | sort -u)
                if [[ $name =~ ^[0-9.]+$ ]]; then
                    ip=$name
                elif [[ -z $addrs ]]; then
                    warn "$name auf dem Host nicht auflösbar – keine Ausnahme (fail-closed)"
                    iptables -S SANDBOX-ALLOW | grep -qF "allow:$n $name\"" \
                        && fail "Regel für nicht auflösbaren Namen $name vorhanden"
                    continue
                else
                    fwips=$(iptables -S SANDBOX-ALLOW | grep -F "allow:$n $name\"" \
                        | sed -n 's/.* -d \([0-9.]*\)\/32 .*/\1/p' | sort -u)
                    if [[ -z $fwips ]]; then
                        fail "$name aufgelöst ($(echo $addrs)), aber keine Regel (Adresse verworfen? journalctl -u sandbox-firewall-refresh)"
                        continue
                    fi
                    ok "$name: Regel für $(echo $fwips)"
                    ex grep -qE "^[0-9.]+ $name\$" /etc/hosts && ok "$name in /etc/hosts des Containers" \
                        || fail "$name fehlt in /etc/hosts des Containers"
                    caddrs=$(ex getent ahostsv4 "$name" | awk '{print $1}' | sort -u)
                    [[ $caddrs == "$fwips" ]] && ok "$name: Container löst auf die Adressen der Firewall auf" \
                        || fail "$name: Container ($(echo $caddrs)) ≠ Firewall ($(echo $fwips))"
                    addrs=$fwips
                    ip=$(head -1 <<<"$addrs")
                fi
                expect_allowed "$n" "$name" "$lo" "$name:$lo"
                expect_blocked "$ip:$blocked_port" "$name:$blocked_port (nicht freigegeben)" ;;
        esac
    done < <(awk '{sub(/#.*/, "")} NF==3 {print NR, $1, $2, $3}' "$ALLOW_CONF")
fi

# 3b. Refresh ändert bei gleichbleibender Auflösung nichts
before=$(iptables -S SANDBOX-ALLOW)
SANDBOX_USER=$SBX_USER "$FW" --refresh >/dev/null 2>&1 && [[ $(iptables -S SANDBOX-ALLOW) == "$before" ]] \
    && ok "--refresh idempotent" || fail "--refresh fehlgeschlagen oder Regeln geändert"

# 3c. Validierung: gültige Datei, Grenzfall (Name -> Loopback) und gewollte Fehler
printf 'host tcp 11434\nexample.lan@192.168.0.0/24 tcp 22\n192.168.0.0/24 udp 5000-5010\n' > "$TMP/good.conf"
"$FW" --check "$TMP/good.conf" >/dev/null 2>&1 && ok "--check: gültige Datei akzeptiert" \
    || fail "--check: gültige Datei abgelehnt"
echo 'localhost tcp 8080' > "$TMP/edge.conf"
out=$("$FW" --check "$TMP/edge.conf" 2>&1)
[[ $? -eq 0 && $out == *"127.0.0.1 verworfen"* && $out != *"-d 127."* ]] \
    && ok "--check: Name -> 127.0.0.1 wird verworfen" || fail "--check: Name -> 127.0.0.1 nicht verworfen"
for bad in '0.0.0.0/0 tcp 80' '10.0.0.0/8 tcp 80' 'host tcp 22' 'host tcp 20-30' 'host tcp 2375' \
           '192.168.0.0/24 tcp 1-200' '127.0.0.1 tcp 80' '172.17.0.0/24 tcp 80' "$hostip tcp 80" \
           'dev1@10.0.0.0/8 tcp 22' 'host icmp 1' 'host tcp 80 extra'; do
    echo "$bad" > "$TMP/bad.conf"
    "$FW" --check "$TMP/bad.conf" >/dev/null 2>&1 && fail "--check akzeptiert: $bad" || ok "--check lehnt ab: $bad"
done

# 4. Genau ein Host-Verzeichnis gemountet, schreibbar
mounts=$("${D[@]}" inspect -f '{{range .Mounts}}{{.Type}}:{{.Source}}:{{.Destination}}:{{.RW}} {{end}}' "$C")
[[ $mounts == "bind:$DATA_DIR:/data:true " ]] && ok "einziger Mount: $DATA_DIR -> /data" \
    || fail "unerwartete Mounts: $mounts"
ex sh -c 'echo x > /data/.probe && rm /data/.probe' && ok "/data schreibbar" || fail "/data nicht schreibbar"

SSH_DIR=$DATA_DIR/.home/.ssh

# 4s. sandbox-ssh-sync.sh als Host-User (ohne root) mit Test-Quelle, danach Abgleich mit dem echten SSH_SRC
#     gewünscht: Key 600 / .pub 644, Container-UID · Grenzfall: Symlink und ungültiger Name übersprungen,
#     gelöschte Datei verschwindet · Fehler: Quelle im Sandbox-Projekt wird abgelehnt
if [[ -n $HOST_USER && -d $SSH_DIR ]]; then
    TSRC=$(mktemp -d /tmp/sandbox-ssh-test.XXXXXX)
    echo "privat" > "$TSRC/id_test"; echo "oeffentlich" > "$TSRC/id_test.pub"; echo x > "$TSRC/bad name"
    ln -s /etc/passwd "$TSRC/link"
    chmod 600 "$TSRC/id_test"; chmod 700 "$TSRC"; chown -R -h "$HOST_USER:" "$TSRC"
    if SSH_SRC=$TSRC as_user "$DIR/sandbox-ssh-sync.sh" >"$TMP/ssh.log" 2>&1; then
        [[ $(stat -c '%a %u' "$SSH_DIR/id_test" 2>/dev/null) == "600 $CUID" ]] && cmp -s "$TSRC/id_test" "$SSH_DIR/id_test" \
            && ok "ssh-sync: Key kopiert, 600, Host-UID $CUID" || fail "ssh-sync: id_test fehlt/falsche Rechte"
        [[ $(stat -c '%a' "$SSH_DIR/id_test.pub" 2>/dev/null) == 644 ]] && ok "ssh-sync: .pub 644" || fail "ssh-sync: id_test.pub nicht 644"
        [[ ! -e $SSH_DIR/link && ! -L $SSH_DIR/link && ! -e "$SSH_DIR/bad name" ]] \
            && ok "ssh-sync: Symlink und ungültiger Name übersprungen" || fail "ssh-sync: Symlink/ungültiger Name kopiert"
        getfacl -R -P -s -p "$SSH_DIR" 2>/dev/null | grep -q . && fail "ssh-sync: ~/.ssh hat ACLs" || ok "ssh-sync: ~/.ssh ohne ACLs"
        rm -f "$TSRC/id_test.pub"
        SSH_SRC=$TSRC as_user "$DIR/sandbox-ssh-sync.sh" >/dev/null 2>&1
        [[ ! -e $SSH_DIR/id_test.pub ]] && ok "ssh-sync: in Quelle gelöschte Datei entfernt" || fail "ssh-sync: id_test.pub nicht entfernt"
    else
        fail "sandbox-ssh-sync.sh fehlgeschlagen:"; sed 's/^/      /' "$TMP/ssh.log"
    fi
    SSH_SRC=$DIR/ssh as_user "$DIR/sandbox-ssh-sync.sh" >/dev/null 2>&1 \
        && fail "ssh-sync akzeptiert Quelle im Sandbox-Projekt" || ok "ssh-sync lehnt Quelle im Sandbox-Projekt ab"
    rm -rf "$TSRC"
    # Echten Stand wiederherstellen (entfernt id_test über das Manifest)
    as_user "$DIR/sandbox-ssh-sync.sh" >/dev/null 2>&1 && [[ ! -e $SSH_DIR/id_test ]] \
        && ok "ssh-sync: Abgleich mit $SSH_SRC" || fail "ssh-sync: Abgleich mit $SSH_SRC fehlgeschlagen"
fi

# 4a. ~/.ssh im Container: 0700, Container-UID, ohne ACLs (sonst verweigert OpenSSH die Keys)
if [[ -d $SSH_DIR ]]; then
    [[ $(stat -c '%a %u' "$SSH_DIR") == "700 $CUID" ]] && ok "$SSH_DIR: 0700, Host-UID $CUID" \
        || fail "$SSH_DIR: $(stat -c '%a %u' "$SSH_DIR"), erwartet 700 $CUID"
    getfacl -R -P -s -p "$SSH_DIR" 2>/dev/null | grep -q . \
        && fail "$SSH_DIR enthält ACLs (setup-host.sh ausführen)" || ok "$SSH_DIR ohne ACLs"
    ex sh -c 'echo x > ~/.ssh/.probe && rm ~/.ssh/.probe' && ok "~/.ssh im Container schreibbar" \
        || fail "~/.ssh im Container nicht schreibbar"
    # Kopie aus SSH_SRC: Inhalt gleich, privat 600 / .pub 644, Eigentümer Container-UID
    for src in "$SSH_SRC"/*; do
        [[ -f $src && ! -L $src ]] || continue
        f=${src##*/}; want=600; [[ $f == *.pub ]] && want=644
        dst=$SSH_DIR/$f
        if ! cmp -s "$src" "$dst"; then
            fail "~/.ssh/$f weicht von $src ab – ./sandbox-ssh-sync.sh"
        elif [[ $(stat -c '%a %u' "$dst") != "$want $CUID" ]]; then
            fail "~/.ssh/$f: $(stat -c '%a %u' "$dst"), erwartet $want $CUID"
        else
            ok "~/.ssh/$f = $src ($want)"
        fi
    done
    [[ -d $SSH_SRC && $(( 8#$(stat -c %a "$SSH_SRC") & 8#077 )) -eq 0 ]] && ok "$SSH_SRC nur für Eigentümer" \
        || fail "$SSH_SRC fehlt oder ist für Gruppe/andere zugänglich (chmod 700)"
else
    fail "$SSH_DIR fehlt – setup-host.sh ausführen"
fi

# 4b. Dateien des Containers für den Host-User les-/schreibbar (sandbox-data-acl.timer):
#     privat angelegte Datei/Verzeichnis (600/700) werden freigegeben; Symlink wird nicht verfolgt,
#     ~/.ssh bleibt ohne ACLs
#     Echte Zugriffe statt test -r/-w: uutils-test (Ubuntu) wertet ACLs nicht aus
if [[ -n $HOST_USER ]]; then
    systemctl is-active -q sandbox-data-acl.timer && ok "sandbox-data-acl.timer aktiv" \
        || fail "sandbox-data-acl.timer inaktiv – setup-host.sh ausführen"
    P=$DATA_DIR/.acl-probe
    ex sh -c 'umask 077; rm -rf /data/.acl-probe; mkdir /data/.acl-probe && echo x > /data/.acl-probe/f &&
        chmod 600 /data/.acl-probe/f && chmod 700 /data/.acl-probe &&
        printf "#!/bin/sh\nexit 0\n" > /data/.acl-probe/e && chmod 700 /data/.acl-probe/e &&
        echo x > ~/.ssh/.acl-probe && ln -s ../.home/.ssh/.acl-probe /data/.acl-probe/l'
    systemctl start sandbox-data-acl.service
    runuser -u "$HOST_USER" -- sh -c 'cat "$1" >/dev/null && echo y >> "$1"' _ "$P/f" && ok "$HOST_USER liest/schreibt Datei des Containers (600)" \
        || fail "$HOST_USER hat keinen Zugriff auf $P/f ($(stat -c %a "$P/f"))"
    runuser -u "$HOST_USER" -- sh -c 'cd "$1" && touch .h && rm .h' _ "$P" && ok "$HOST_USER betritt/schreibt Verzeichnis des Containers (700)" \
        || fail "$HOST_USER hat keinen Zugriff auf $P ($(stat -c %a "$P"))"
    (( 8#$(stat -c %a "$P/f") & 8#010 )) && fail "$P/f wurde ausführbar ($(stat -c %a "$P/f"))" \
        || ok "Datei bleibt nicht ausführbar ($(stat -c %a "$P/f"))"
    runuser -u "$HOST_USER" -- "$P/e" && ok "$HOST_USER führt ausführbare Datei des Containers aus (700)" \
        || fail "$HOST_USER kann $P/e nicht ausführen ($(stat -c %a "$P/e"))"
    getfacl -P -s -p "$SSH_DIR/.acl-probe" 2>/dev/null | grep -q . \
        && fail "Symlink verfolgt: ~/.ssh/.acl-probe hat ACLs" || ok "Symlink nicht verfolgt, ~/.ssh unverändert"
    # Sofort aus dem Container: share-data (ohne Timer); ~/.ssh wird verweigert
    if ex sh -c 'echo x > /data/.acl-probe/g && chmod 600 /data/.acl-probe/g && share-data /data/.acl-probe'; then
        runuser -u "$HOST_USER" -- sh -c 'cat "$1" >/dev/null && echo y >> "$1"' _ "$P/g" \
            && ok "share-data im Container gibt Datei sofort frei" || fail "share-data: $HOST_USER hat keinen Zugriff auf $P/g"
        ex sh -c 'chmod 670 /data/.acl-probe/g && share-data /data/.acl-probe'
        (( 8#$(stat -c %a "$P/g") & 8#010 )) && fail "share-data lässt x auf $P/g stehen" \
            || ok "share-data entfernt fälschliches x"
    else
        fail "share-data im Container fehlt/schlägt fehl – docker --context sandbox compose build && compose up -d"
    fi
    ex share-data /data/.home/.ssh 2>/dev/null && fail "share-data hat ~/.ssh angenommen" \
        || ok "share-data verweigert ~/.ssh"
    ex sh -c 'rm -rf /data/.acl-probe ~/.ssh/.acl-probe'
fi

# 5. Rest schreibgeschützt
ex sh -c 'touch /etc/.probe' 2>/dev/null && fail "Root-FS schreibbar" || ok "Root-FS schreibgeschützt"

# /tmp bleibt noexec; opencode läuft trotzdem (Wrapper setzt TMPDIR nach $HOME)
ex sh -c 'printf "#!/bin/sh\n" > /tmp/.x && chmod 700 /tmp/.x && /tmp/.x' 2>/dev/null \
    && fail "/tmp ist ausführbar (noexec fehlt)" || ok "/tmp ist noexec"
ex rm -f /tmp/.x
if ex sh -c 'command -v opencode >/dev/null'; then
    ex grep -q 'opencode-tmp' /usr/local/bin/opencode \
        && ok "opencode-Wrapper setzt TMPDIR" || fail "opencode-Wrapper fehlt – docker --context sandbox compose build"
    ex opencode --version >/dev/null 2>&1 \
        && ok "opencode startet" || fail "opencode startet nicht (ex opencode --version)"
fi

# 6. Keine Capabilities, no-new-privileges
caps=$(awk '/^CapEff/{print $2}' "/proc/$pid/status")
[[ $caps == 0000000000000000 ]] && ok "keine Capabilities" || fail "Capabilities aktiv: $caps"
nnp=$(awk '/^NoNewPrivs/{print $2}' "/proc/$pid/status")
[[ $nnp == 1 ]] && ok "no-new-privileges aktiv" || fail "no-new-privileges fehlt"

exit $rc
