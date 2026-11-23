#!/usr/bin/env bash
# Startet die Sandbox – als normaler User, ohne root. Einziger vorgesehener Start
# (compose.yaml: restart "no", kein Autostart beim Boot).
#
# Aufruf:  ./sandbox-start.sh [--build] [--no-ssh] [--shell]
#   --build    Image vorher neu bauen (compose up --build)
#   --no-ssh   SSH-Keys nicht abgleichen (sonst: ./sandbox-ssh-sync.sh)
#   --shell    danach Shell im Container öffnen
#
# Prüft vorher (nur lesend): richtiger Daemon (rootless, User sandbox), Firewall aktiv,
# Kernelmodul br_netfilter, Netz sandbox, Stand von sandbox-allow.conf.
set -euo pipefail

CTX="${SANDBOX_CONTEXT:-sandbox}"
C=sandbox
NET=sandbox
SBX_USER=sandbox
ALLOW_SRC=sandbox-allow.conf
ALLOW_DST=/etc/sandbox/allow.conf
DIR="$(cd "$(dirname "$0")" && pwd)"

die()  { echo "FEHLER: $*" >&2; exit 1; }
warn() { echo "WARNUNG: $*" >&2; }

build=() ssh=1 shell=0
for a in "$@"; do
    case $a in
        --build)   build=(--build) ;;
        --no-ssh)  ssh=0 ;;
        --shell)   shell=1 ;;
        -h|--help) sed -n '5,9p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *)         die "unbekannte Option '$a' (--build | --no-ssh | --shell)" ;;
    esac
done

[[ $EUID -ne 0 ]] || die "nicht als root ausführen (als normaler User)"
SUID=$(id -u "$SBX_USER" 2>/dev/null) || die "User $SBX_USER fehlt – einmalig: sudo ./setup-host.sh"
SOCK=unix:///run/user/$SUID/docker.sock

# 1. Richtiger Daemon: Context muss auf den rootless-Socket von $SBX_USER zeigen (nie System-Docker)
host=$(docker context inspect "$CTX" --format '{{.Endpoints.docker.Host}}' 2>/dev/null) \
    || die "Docker-Context $CTX fehlt – einmalig: sudo ./setup-host.sh"
[[ $host == "$SOCK" ]] || die "Context $CTX zeigt auf $host statt auf $SOCK (rootless-Daemon von $SBX_USER)"
D=(docker --context "$CTX")

# 2. Firewall (fail-closed: ohne sie läuft der Daemon ohnehin nicht)
systemctl is-active -q sandbox-firewall.service \
    || die "sandbox-firewall.service inaktiv – sudo systemctl start sandbox-firewall.service"

# 3. Daemon erreichbar und rootless
timeout 20 "${D[@]}" info --format '{{json .SecurityOptions}}' 2>/dev/null | grep -q rootless \
    || die "rootless-Daemon nicht erreichbar – sudo systemctl restart user@$SUID.service (Details: ./setup-host.sh --check)"

# 4. br_netfilter: ohne Modul legt der Daemon das Netz beim Start nicht an
if [[ ! -d /sys/module/br_netfilter ]]; then
    die "Kernelmodul br_netfilter fehlt – sudo modprobe br_netfilter && sudo systemctl restart user@$SUID.service
       (dauerhaft: sudo ./setup-host.sh, siehe doc/todo/setup-host-einmalig.md)"
fi
"${D[@]}" network inspect "$NET" >/dev/null 2>&1 || die "Netz $NET fehlt im rootless-Daemon – sudo ./setup-host.sh"

# 5. Stand der Netz-Ausnahmen (nur Hinweis)
if [[ -f $DIR/$ALLOW_SRC ]]; then
    cmp -s "$DIR/$ALLOW_SRC" "$ALLOW_DST" \
        || warn "$ALLOW_SRC weicht von $ALLOW_DST ab – aktiv ist $ALLOW_DST. Übernehmen: sudo ./setup-host.sh --allow"
elif [[ -e $ALLOW_DST ]]; then
    warn "$ALLOW_SRC fehlt, $ALLOW_DST ist noch aktiv – entfernen: sudo ./setup-host.sh --allow"
fi

# 6. Start
if ! out=$("${D[@]}" compose -f "$DIR/compose.yaml" up -d "${build[@]}" 2>&1); then
    echo "$out" >&2
    if grep -qE 'network .* (does not exist|not found)|br_netfilter' <<<"$out"; then
        die "Netz $NET im Daemon nicht angelegt (Daemon lief ohne br_netfilter) – sudo systemctl restart user@$SUID.service"
    fi
    die "compose up fehlgeschlagen"
fi
[[ -z $out ]] || echo "$out"
[[ $("${D[@]}" inspect -f '{{.State.Running}}' "$C" 2>/dev/null) == true ]] || die "Container $C läuft nicht"
echo "Sandbox läuft. Rechnernamen aus $ALLOW_SRC stehen spätestens nach 2 min in /etc/hosts des Containers."

# 7. SSH-Keys abgleichen
if (( ssh )); then
    "$DIR/sandbox-ssh-sync.sh" || warn "SSH-Abgleich fehlgeschlagen (Container läuft trotzdem)"
fi

if (( shell )); then
    exec "${D[@]}" exec -it "$C" bash
fi
echo "Shell: ./start-sandbox-bash   Anhalten: docker --context $CTX compose stop"
