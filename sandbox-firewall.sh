#!/usr/bin/env bash
# Firewall für den rootless-Docker-Daemon des Users "sandbox" (idempotent, via systemd)
# Bei rootless Docker verlässt sämtlicher Container-Verkehr den Host über slirp4netns,
# einen Prozess des Users "sandbox" -> Filterung per OUTPUT + owner-Match:
#  - Ziel Host-Bridges (docker0, br-*, virbr*): DROP
#  - Ausnahmen aus /etc/sandbox/allow.conf (Chain SANDBOX-ALLOW): ACCEPT
#  - Ziel Host (alle lokalen Adressen, Zustellung über lo): DROP
#  - Ziel private Netze (LAN, Docker-Netze des System-Daemons): DROP
#  - Ziel Internet: erlaubt
#  - IPv6: komplett DROP
#
# Aufruf:
#   sandbox-firewall.sh                  alle Regeln setzen (systemd: sandbox-firewall.service)
#   sandbox-firewall.sh --refresh        nur SANDBOX-ALLOW neu aufbauen (Rechnernamen neu auflösen,
#                                        systemd: sandbox-firewall-refresh.timer)
# Beide schreiben die aufgelösten Rechnernamen zusätzlich in /etc/hosts des Containers
# (Block "# BEGIN sandbox-allow"): Der Container nutzt so genau die Adressen der Firewall,
# auch für Namen, die nur der Host auflöst (mDNS/avahi, *.local).
#   sandbox-firewall.sh --check <datei>  Ausnahmen prüfen und anzeigen, nichts ändern (kein root nötig)
set -euo pipefail

SBX_USER="${SANDBOX_USER:-sandbox}"
ALLOW_CONF="${SANDBOX_ALLOW_CONF:-/etc/sandbox/allow.conf}"
STATE=/run/sandbox-firewall.allow     # letzter Stand von SANDBOX-ALLOW (Änderungen protokollieren)
IPT=iptables
PRIVATE_NETS="10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 169.254.0.0/16 100.64.0.0/10 127.0.0.0/8 224.0.0.0/4 240.0.0.0/4"
BRIDGE_IFS="docker0 br-+ virbr+"       # Host-Bridges: nie Ziel einer Ausnahme
NEVER_NETS="0.0.0.0/8 127.0.0.0/8 169.254.0.0/16 224.0.0.0/4 240.0.0.0/4"   # nie erlaubt
HOST_DENY_PORTS="22 53 2375 2376"     # SSH, DNS-Stub, Docker-API: nie per "host" freigeben
MIN_PREFIX=24                         # Netze höchstens /24
MAX_PORTS=100                         # Portbereich höchstens 100 Ports
MAX_ADDRS=4                           # Rechnername: höchstens 4 Adressen
RESOLVE_TIMEOUT=5
CONTAINER="${SANDBOX_CONTAINER:-sandbox}"
HOSTS_BEGIN="# BEGIN sandbox-allow (sandbox-firewall.sh)"
HOSTS_END="# END sandbox-allow"

die()  { echo "FEHLER: $*" >&2; exit 1; }
warn() { echo "WARNUNG: $*" >&2; }

# --- IPv4-Hilfsfunktionen ----------------------------------------------------
is_ip() {
    local o='(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])'
    [[ $1 =~ ^$o\.$o\.$o\.$o$ ]]
}
ip2int() {
    local IFS=.
    set -- $1
    echo $(( ($1 << 24) + ($2 << 16) + ($3 << 8) + $4 ))
}
mask() { local len=$1; echo $(( len ? (0xFFFFFFFF << (32 - len)) & 0xFFFFFFFF : 0 )); }
# in_net <ip> <netz/len>
in_net() {
    local m
    m=$(mask "${2#*/}")
    (( ($(ip2int "$1") & m) == ($(ip2int "${2%/*}") & m) ))
}
# overlap <netz/len> <netz/len>
overlap() { in_net "${1%/*}" "$2" || in_net "${2%/*}" "$1"; }
# is_cidr <netz/len>: Syntax, Präfix 0..32, Netzadresse ohne Host-Bits
is_cidr() {
    [[ $1 =~ ^([0-9.]+)\/([0-9]|[12][0-9]|3[0-2])$ ]] || return 1
    local addr=${BASH_REMATCH[1]} len=${BASH_REMATCH[2]}   # vor is_ip sichern (überschreibt BASH_REMATCH)
    is_ip "$addr" || return 1
    (( ($(ip2int "$addr") & ~$(mask "$len") & 0xFFFFFFFF) == 0 ))
}
is_name() {
    [[ $1 =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)*$ ]] \
        && [[ $1 =~ [A-Za-z] ]] && [[ $1 != host ]] && (( ${#1} <= 253 ))
}

# Eigene Adressen des Hosts und Netze der Host-Bridges (zur Laufzeit ermittelt)
HOST_ADDRS=$(ip -4 -o addr show 2>/dev/null | awk '{sub(/\/.*/, "", $4); print $4}')
BRIDGE_NETS=$(ip -4 -o addr show 2>/dev/null | awk '$2 ~ /^(docker0|br-|virbr)/ {print $4}' \
    | while read -r a; do
        len=${a#*/}; m=$(mask "$len"); n=$(( $(ip2int "${a%/*}") & m ))
        echo "$(( n >> 24 & 255 )).$(( n >> 16 & 255 )).$(( n >> 8 & 255 )).$(( n & 255 ))/$len"
    done)

# addr_problem <ip>: Grund, warum eine Zieladresse nie erlaubt ist (leer = in Ordnung)
addr_problem() {
    local ip=$1 net
    for net in $NEVER_NETS; do in_net "$ip" "$net" && { echo "liegt in $net"; return; }; done
    for net in $BRIDGE_NETS; do in_net "$ip" "$net" && { echo "liegt im Docker-/Bridge-Netz $net"; return; }; done
    grep -qxF "$ip" <<<"$HOST_ADDRS" && echo "ist eine Adresse des Hosts (dafür: host)"
    return 0
}
# net_problem <netz/len>
net_problem() {
    local cidr=$1 net
    for net in $NEVER_NETS; do overlap "$cidr" "$net" && { echo "überschneidet $net"; return; }; done
    for net in $BRIDGE_NETS; do overlap "$cidr" "$net" && { echo "überschneidet Docker-/Bridge-Netz $net"; return; }; done
    return 0
}

# --- allow.conf parsen -------------------------------------------------------
# Ausgabe je gültiger Zeile: "<zeilennr> <art> <ziel> <cidr|-> <proto> <von> <bis>"
# art: host | ip | net | name. Fehler -> stderr, Rückgabe 1.
parse_conf() {
    local file=$1 n=0 errors=0 line target proto ports extra kind cidr lo hi p err
    [[ -r $file ]] || { echo "FEHLER: $file nicht lesbar" >&2; return 1; }
    while IFS= read -r line || [[ -n $line ]]; do
        n=$((n + 1))
        line=${line%%#*}
        read -r target proto ports extra <<<"$line" || true
        [[ -z $target ]] && continue
        err=""
        cidr=-
        if [[ -n $extra || -z $ports ]]; then
            err="Format: <ziel>[@<CIDR>] <tcp|udp> <port>[-<port>]"
        elif [[ $proto != tcp && $proto != udp ]]; then
            err="Protokoll '$proto' – erlaubt: tcp, udp"
        elif [[ ! $ports =~ ^([0-9]{1,5})(-([0-9]{1,5}))?$ ]]; then
            err="Port '$ports' ungültig"
        else
            lo=$((10#${BASH_REMATCH[1]})); hi=$((10#${BASH_REMATCH[3]:-${BASH_REMATCH[1]}}))
            if (( lo < 1 || hi > 65535 || lo > hi )); then
                err="Port '$ports' außerhalb 1-65535"
            elif (( hi - lo + 1 > MAX_PORTS )); then
                err="Portbereich '$ports' größer als $MAX_PORTS Ports"
            fi
        fi
        if [[ -z $err ]]; then
            if [[ $target == host ]]; then
                kind=host
                for p in $HOST_DENY_PORTS; do
                    (( lo <= p && p <= hi )) && { err="Port $p für host gesperrt"; break; }
                done
            elif is_ip "$target"; then
                kind=ip
                err=$(addr_problem "$target")
            elif [[ $target == */* && $target != *@* ]]; then
                kind=net
                if ! is_cidr "$target"; then
                    err="Netz '$target' ungültig (Netzadresse ohne Host-Bits, z. B. 192.168.0.0/24)"
                elif (( ${target#*/} < MIN_PREFIX )); then
                    err="Netz '$target' zu groß (mindestens /$MIN_PREFIX)"
                else
                    err=$(net_problem "$target")
                fi
            elif [[ $target != *@*@* ]] && is_name "${target%@*}"; then
                kind=name
                if [[ $target == *@* ]]; then
                    cidr=${target#*@}; target=${target%@*}
                    if ! is_cidr "$cidr"; then
                        err="@CIDR '$cidr' ungültig"
                    elif (( ${cidr#*/} < MIN_PREFIX )); then
                        err="@CIDR '$cidr' zu groß (mindestens /$MIN_PREFIX)"
                    else
                        err=$(net_problem "$cidr")
                    fi
                fi
            else
                err="Ziel '$target' ungültig (host, Rechnername[@CIDR], IPv4 oder IPv4/CIDR)"
            fi
        fi
        if [[ -n $err ]]; then
            echo "FEHLER: $file:$n: $err" >&2
            errors=$((errors + 1))
            continue
        fi
        echo "$n $kind $target $cidr $proto $lo $hi"
    done < "$file"
    (( errors == 0 ))
}

# resolve <name> <cidr|->: gültige IPv4-Adressen (eine pro Zeile), verworfene -> stderr
resolve() {
    local name=$1 cidr=$2 addrs ip why
    addrs=$(timeout "$RESOLVE_TIMEOUT" getent ahostsv4 "$name" 2>/dev/null | awk '{print $1}' | sort -u) || true
    if [[ -z $addrs ]]; then
        warn "$name nicht auflösbar – keine Ausnahme (fail-closed)"
        return 0
    fi
    if (( $(wc -l <<<"$addrs") > MAX_ADDRS )); then
        warn "$name liefert mehr als $MAX_ADDRS Adressen – verworfen"
        return 0
    fi
    for ip in $addrs; do
        why=$(addr_problem "$ip")
        if [[ -z $why && $cidr != - ]] && ! in_net "$ip" "$cidr"; then
            why="liegt nicht in $cidr"
        fi
        if [[ -n $why ]]; then
            warn "$name -> $ip verworfen: $why"
            continue
        fi
        echo "$ip"
    done
}

# allow_rules <datei>: iptables-Regeln (restore-Format) für SANDBOX-ALLOW
allow_rules() {
    local entries n kind target cidr proto lo hi dport ip
    entries=$(parse_conf "$1") || return 1
    [[ -n $entries ]] || return 0
    while read -r n kind target cidr proto lo hi; do
        dport=$lo; (( hi > lo )) && dport="$lo:$hi"
        case $kind in
            host)
                # Host: über slirp4netns (10.0.2.2 -> 127.0.0.1) oder eine Host-Adresse, Zustellung über lo
                echo "-A SANDBOX-ALLOW -o lo -p $proto --dport $dport -m comment --comment \"allow:$n host\" -j ACCEPT" ;;
            ip|net)
                # ! -o lo: ein Netz, das die Host-Adresse enthält, öffnet nie den Host selbst
                echo "-A SANDBOX-ALLOW ! -o lo -d $target -p $proto --dport $dport -m comment --comment \"allow:$n $target\" -j ACCEPT" ;;
            name)
                for ip in $(resolve "$target" "$cidr"); do
                    echo "-A SANDBOX-ALLOW ! -o lo -d $ip -p $proto --dport $dport -m comment --comment \"allow:$n $target\" -j ACCEPT"
                done ;;
        esac
    done <<<"$entries"
}

conf_rules() {
    if [[ -e $ALLOW_CONF ]]; then
        allow_rules "$ALLOW_CONF" || die "$ALLOW_CONF ungültig – Regeln unverändert"
    fi
}

# hosts_entries <regeln>: "<ip> <name>" für alle Regeln aus Rechnernamen
hosts_entries() {
    sed -n 's/.* -d \([0-9.]*\) .*--comment "allow:[0-9]* \([^"]*\)".*/\1 \2/p' <<<"$1" \
        | awk '$2 !~ /^[0-9.\/]+$/' | sort -u
}

# --- Modus --check -----------------------------------------------------------
if [[ ${1:-} == --check ]]; then
    [[ -n ${2:-} ]] || die "Aufruf: $0 --check <datei>"
    rules=$(allow_rules "$2") || { echo "$2: ungültig" >&2; exit 1; }
    echo "$2: gültig"
    if [[ -n $rules ]]; then
        echo "Regeln für SANDBOX-ALLOW (Stand jetzt):"
        sed 's/^-A SANDBOX-ALLOW /  /' <<<"$rules"
    else
        echo "keine Ausnahmen"
    fi
    entries=$(hosts_entries "$rules")
    [[ -z $entries ]] || { echo "Einträge für /etc/hosts im Container:"; sed 's/^/  /' <<<"$entries"; }
    exit 0
fi

[[ $EUID -eq 0 ]]              || die "als root ausführen"
id "$SBX_USER" >/dev/null 2>&1 || die "User $SBX_USER existiert nicht"

# apply <restore-regeln>: atomar einspielen (eine Transaktion, kein Moment ohne Regeln)
apply() { printf '*filter\n%s\nCOMMIT\n' "$1" | iptables-restore --noflush; }
log_changes() {
    local rules=$1
    if [[ ! -f $STATE ]] || [[ $(cat "$STATE") != "$rules" ]]; then
        echo "sandbox-firewall: Ausnahmen:"
        if [[ -n $rules ]]; then sed 's/^-A SANDBOX-ALLOW /  /' <<<"$rules"; else echo "  keine"; fi
        printf '%s' "$rules" > "$STATE"
    fi
}

# update_container_hosts <regeln>: Block in /etc/hosts des laufenden Containers setzen
update_container_hosts() {
    local entries sock hp cur new
    entries=$(hosts_entries "$1")
    sock="unix:///run/user/$(id -u "$SBX_USER")/docker.sock"
    hp=$(timeout 10 docker -H "$sock" inspect -f '{{.HostsPath}}' "$CONTAINER" 2>/dev/null) || return 0  # läuft nicht
    [[ -n $hp ]] || return 0
    # Pfad kommt vom rootless-Daemon (= User $SBX_USER) -> nur als $SBX_USER lesen/schreiben,
    # sonst könnte ein manipulierter Daemon root auf beliebige Dateien schreiben lassen
    cur=$(runuser -u "$SBX_USER" -- cat "$hp" 2>/dev/null) || { warn "$hp nicht lesbar"; return 0; }
    new=$(awk -v b="$HOSTS_BEGIN" -v e="$HOSTS_END" '$0==b{s=1; next} $0==e{s=0; next} !s' <<<"$cur")
    [[ -z $entries ]] || new+=$'\n'"$HOSTS_BEGIN"$'\n'"$entries"$'\n'"$HOSTS_END"
    [[ $new == "$cur" ]] && return 0
    # in place (tee statt mv): /etc/hosts ist per Bind-Mount im Container, der Inode muss bleiben
    printf '%s\n' "$new" | runuser -u "$SBX_USER" -- tee "$hp" >/dev/null
    echo "sandbox-firewall: /etc/hosts im Container $CONTAINER aktualisiert"
}

# --- Modus --refresh ---------------------------------------------------------
if [[ ${1:-} == --refresh ]]; then
    $IPT -C SANDBOX-OUT -j SANDBOX-ALLOW 2>/dev/null \
        || die "SANDBOX-OUT ohne SANDBOX-ALLOW – zuerst $0 ohne Option ausführen"
    allow=$(conf_rules)
    apply "-F SANDBOX-ALLOW${allow:+$'\n'$allow}"
    log_changes "$allow"
    update_container_hosts "$allow"
    exit 0
fi

[[ -z ${1:-} ]] || die "unbekannte Option '$1' (--check <datei> | --refresh)"

# --- Vollständiger Aufbau ----------------------------------------------------
allow=$(conf_rules)
$IPT -N SANDBOX-OUT   2>/dev/null || true
$IPT -N SANDBOX-ALLOW 2>/dev/null || true
out=(
    "-F SANDBOX-OUT"
    "-F SANDBOX-ALLOW"
    "-A SANDBOX-OUT -m conntrack --ctstate ESTABLISHED,RELATED -j RETURN"
)
# Ausnahme: lokaler DNS-Stub (z. B. systemd-resolved 127.0.0.53). slirp4netns leitet DNS-Anfragen
# aus dem Daemon-Namespace (10.0.2.3) an den Resolver aus /etc/resolv.conf des Hosts weiter.
for ns in $(awk '$1=="nameserver" && $2 ~ /^127\./ {print $2}' /etc/resolv.conf); do
    out+=("-A SANDBOX-OUT -o lo -d $ns -p udp --dport 53 -j RETURN")
    out+=("-A SANDBOX-OUT -o lo -d $ns -p tcp --dport 53 -j RETURN")
done
for ifc in $BRIDGE_IFS; do
    out+=("-A SANDBOX-OUT -o $ifc -j DROP")      # vor den Ausnahmen: Docker-Netze nie erreichbar
done
out+=("-A SANDBOX-OUT -j SANDBOX-ALLOW")
out+=("-A SANDBOX-OUT -o lo -j DROP")             # alle Host-Adressen, auch die öffentliche
for net in $PRIVATE_NETS; do
    out+=("-A SANDBOX-OUT -d $net -j DROP")
done
out+=("-A SANDBOX-OUT -j RETURN")
[[ -n $allow ]] && out+=("$allow")
apply "$(printf '%s\n' "${out[@]}")"
log_changes "$allow"
update_container_hosts "$allow"

$IPT -C OUTPUT -m owner --uid-owner "$SBX_USER" -j SANDBOX-OUT 2>/dev/null \
    || $IPT -I OUTPUT 1 -m owner --uid-owner "$SBX_USER" -j SANDBOX-OUT

if command -v ip6tables >/dev/null; then
    ip6tables -C OUTPUT -m owner --uid-owner "$SBX_USER" -j DROP 2>/dev/null \
        || ip6tables -I OUTPUT 1 -m owner --uid-owner "$SBX_USER" -j DROP
fi

echo "sandbox-firewall: Regeln für User $SBX_USER aktiv"
