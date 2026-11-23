#!/usr/bin/env bash
# Einmalig als root auf dem Host ausführen:  sudo ./setup-host.sh
# Für den Alltag nicht nötig – Start: ./sandbox-start.sh, SSH-Keys: ./sandbox-ssh-sync.sh (ohne root)
#
# Aufruf:
#   sudo ./setup-host.sh           komplette Einrichtung (Schritte 1–7)
#   sudo ./setup-host.sh --allow   nur sandbox-allow.conf prüfen/einspielen, Firewall aktualisieren,
#                                  Daemon nur neu starten, wenn sich der Host-Loopback ändert
#   ./setup-host.sh --check        zeigt, was veraltet ist; ändert nichts, kein root nötig
#
# 1. Pakete prüfen/installieren, Kernelmodule (ip_tables, bridge, br_netfilter) dauerhaft laden
# 2. User "sandbox" anlegen (eigener, rechteloser Host-User)
# 3. Firewall für User "sandbox" installieren (fail-closed: Daemon startet nur mit Firewall),
#    Ausnahmen aus sandbox-allow.conf nach /etc/sandbox/allow.conf, Refresh-Timer für Rechnernamen
# 4. Rootless-Docker-Daemon für "sandbox" einrichten – der System-Docker bleibt unverändert
# 5. Netz "sandbox" im rootless-Daemon anlegen
# 6. Data-Verzeichnis anlegen, ACLs für die Container-UID (siehe doc/data-mount.md),
#    Timer: Dateien des Containers bleiben für $SUDO_USER les-/schreibbar
#    6a. SSH-Keys + config aus SSH_SRC nach .home/.ssh kopieren (0700, ohne ACLs)
# 7. Docker-Context "sandbox" für $SUDO_USER
set -euo pipefail

SBX_USER=sandbox                   # muss zu SBX_USER in test.sh passen
NET=sandbox
SUBNET=172.30.0.0/24               # liegt im Netz-Namespace des rootless-Daemons, keine Kollision mit Host-Netzen
APP_UID=1000                       # muss zu APP_UID im Dockerfile passen
HOST_USER="${SUDO_USER:-}"         # bekommt Zugriff auf Socket und neue Dateien in DATA_DIR
ALLOW_SRC=sandbox-allow.conf             # Netz-Ausnahmen (relativ zum Projekt), siehe doc/README.md
ALLOW_DST=/etc/sandbox/allow.conf
DIR="$(cd "$(dirname "$0")" && pwd)"
# Kernelmodule für den rootless-Daemon. Er darf selbst keine Module laden: Fehlt br_netfilter beim
# Boot, kommt das Netz "sandbox" (enable_icc=false) nicht hoch und der Container startet nicht.
MODULES="ip_tables bridge br_netfilter"
MODLOAD=/etc/modules-load.d/sandbox-rootless.conf

die() { echo "FEHLER: $*" >&2; exit 1; }

# Pfad NAME aus .env (gemeinsam mit compose.yaml): absolut, ohne Leerzeichen/Anführungszeichen/..
conf_path() {
    local v
    [[ -f $DIR/.env ]] || die "$DIR/.env fehlt – cp .env.example .env und Pfade anpassen"
    v=$(sed -n "s/^$1=//p" "$DIR/.env" 2>/dev/null | tail -n 1)
    [[ $v =~ ^/[A-Za-z0-9._/-]+$ && /$v/ != */../* && $v != */USER/* ]] \
        || die "$1 fehlt oder ungültig in $DIR/.env (absoluter Pfad, ohne Leerzeichen/Anführungszeichen/.., Platzhalter USER ersetzen)"
    printf '%s\n' "${v%/}"
}
DATA_DIR=$(conf_path DATA_DIR)     # Host-Verzeichnis -> /data (compose.yaml liest dieselbe .env)
SSH_SRC=$(conf_path SSH_SRC)       # SSH-Keys + config für die Sandbox (wird kopiert)
# Data-Verzeichnis nur unterhalb eines Home-Verzeichnisses, nie ein Home selbst oder ein Systempfad
[[ $DATA_DIR == /home/?*/?* ]] || die "DATA_DIR=$DATA_DIR: nur /home/<user>/<verzeichnis>… erlaubt (.env)"

MODE=full
case ${1:-} in
    "")        ;;
    --allow)   MODE=allow ;;
    --check)   MODE=check ;;
    -h|--help) sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *)         die "unbekannte Option '$1' (--allow | --check | --help)" ;;
esac

# has_host_rule <datei>: enthält die Ausnahmen eine host-Regel?
has_host_rule() { [[ -f $1 ]] && awk '{sub(/#.*/, "")} $1=="host"{f=1} END{exit !f}' "$1"; }

# --- --check: Zustand prüfen, ohne root, ändert nichts -----------------------
check_state() {
    local rc=0 suid sock m dropin want_lb have_lb ctx
    ok()  { echo "OK        $*"; }
    bad() { echo "VERALTET  $*"; rc=1; }
    suid=$(id -u "$SBX_USER" 2>/dev/null) || { bad "User $SBX_USER fehlt – sudo ./setup-host.sh"; return 1; }
    sock=unix:///run/user/$suid/docker.sock
    for m in $MODULES; do
        [[ -d /sys/module/$m ]] && ok "Kernelmodul $m geladen" || bad "Kernelmodul $m nicht geladen – sudo modprobe $m"
        grep -qx "$m" "$MODLOAD" 2>/dev/null && ok "$m in $MODLOAD" || bad "$m fehlt in $MODLOAD – sudo ./setup-host.sh"
    done
    dropin=/etc/systemd/system/user@$suid.service.d/sandbox-firewall.conf
    grep -q '^After=.*systemd-modules-load.service' "$dropin" 2>/dev/null \
        && ok "user@$suid startet nach systemd-modules-load" || bad "$dropin ohne systemd-modules-load – sudo ./setup-host.sh"
    systemctl is-active -q sandbox-firewall.service && ok "sandbox-firewall.service aktiv" \
        || bad "sandbox-firewall.service inaktiv – sudo ./setup-host.sh"
    for m in sandbox-firewall-refresh.timer sandbox-data-acl.timer; do
        systemctl is-active -q "$m" && ok "$m aktiv" || bad "$m inaktiv – sudo ./setup-host.sh"
    done
    cmp -s "$DIR/sandbox-firewall.sh" /usr/local/sbin/sandbox-firewall.sh && ok "sandbox-firewall.sh installiert und aktuell" \
        || bad "/usr/local/sbin/sandbox-firewall.sh weicht ab – sudo ./setup-host.sh"
    if [[ -f $DIR/$ALLOW_SRC ]]; then
        "$DIR/sandbox-firewall.sh" --check "$DIR/$ALLOW_SRC" >/dev/null 2>&1 && ok "$ALLOW_SRC gültig" \
            || bad "$ALLOW_SRC ungültig – ./sandbox-firewall.sh --check $ALLOW_SRC"
        cmp -s "$DIR/$ALLOW_SRC" "$ALLOW_DST" && ok "$ALLOW_DST = $ALLOW_SRC" \
            || bad "$ALLOW_DST weicht von $ALLOW_SRC ab – sudo ./setup-host.sh --allow"
    else
        [[ ! -e $ALLOW_DST ]] && ok "keine Netz-Ausnahmen" || bad "$ALLOW_DST vorhanden, $ALLOW_SRC nicht – sudo ./setup-host.sh --allow"
    fi
    # Host-Loopback: rootlesskit läuft mit --disable-host-loopback genau dann, wenn es keine host-Regel gibt
    want_lb=gesperrt; has_host_rule "$DIR/$ALLOW_SRC" && want_lb=offen
    if pgrep -u "$SBX_USER" -x rootlesskit >/dev/null; then
        have_lb=offen; pgrep -u "$SBX_USER" -a -x rootlesskit | grep -q -- --disable-host-loopback && have_lb=gesperrt
        [[ $have_lb == "$want_lb" ]] && ok "Host-Loopback im Daemon $have_lb (passt zu $ALLOW_SRC)" \
            || bad "Host-Loopback im Daemon $have_lb, laut $ALLOW_SRC $want_lb – sudo ./setup-host.sh --allow"
    fi
    if timeout 20 docker -H "$sock" info --format '{{json .SecurityOptions}}' 2>/dev/null | grep -q rootless; then
        ok "rootless-Daemon erreichbar"
        docker -H "$sock" network inspect "$NET" >/dev/null 2>&1 && ok "Netz $NET vorhanden" \
            || bad "Netz $NET fehlt – sudo ./setup-host.sh"
    else
        bad "rootless-Daemon nicht erreichbar – sudo systemctl restart user@$suid.service"
    fi
    ctx=$(docker context inspect "$NET" --format '{{.Endpoints.docker.Host}}' 2>/dev/null || true)
    [[ $ctx == "$sock" ]] && ok "Docker-Context $NET -> $sock" || bad "Docker-Context $NET fehlt/falsch ($ctx) – sudo ./setup-host.sh"
    return $rc
}
if [[ $MODE == check ]]; then
    check_state && { echo "Alles aktuell – Start: ./sandbox-start.sh"; exit 0; }
    exit 1
fi

[[ $EUID -eq 0 ]]              || die "als root ausführen (ohne root nur: $0 --check)"
command -v docker >/dev/null   || die "docker nicht installiert"
command -v iptables >/dev/null || die "iptables fehlt"
case "$DIR/" in "${DATA_DIR%/}/"*) die "Sandbox-Projekt $DIR liegt in $DATA_DIR – Container könnte eigene Konfiguration ändern" ;; esac
for a in "$DATA_DIR" "$DIR"; do   # SSH_SRC weder in noch über Data-Verzeichnis oder Sandbox-Projekt
    case "${SSH_SRC%/}/" in "${a%/}/"*) die "$SSH_SRC liegt in $a" ;; esac
    case "${a%/}/" in "${SSH_SRC%/}/"*) die "$a liegt in $SSH_SRC" ;; esac
done

# install_allow: Ausnahmen erst prüfen, dann einspielen. Die Firewall liest nur die Kopie unter /etc
# (root:root). Setzt HOST_LOOPBACK_DISABLED: Gibt es eine host-Regel, muss rootlesskit den
# Host-Loopback (10.0.2.2) durchlassen; gesperrt wird dann nur noch per Firewall.
install_allow() {
    install -d -m 755 "$(dirname "$ALLOW_DST")"
    if [[ -f $DIR/$ALLOW_SRC ]]; then
        "$DIR/sandbox-firewall.sh" --check "$DIR/$ALLOW_SRC" \
            || die "$ALLOW_SRC ungültig – nichts geändert"
        install -m 644 -o root -g root "$DIR/$ALLOW_SRC" "$ALLOW_DST"
    else
        rm -f "$ALLOW_DST"
        echo "keine $ALLOW_SRC – keine Netz-Ausnahmen"
    fi
    HOST_LOOPBACK_DISABLED=true
    has_host_rule "$ALLOW_DST" && HOST_LOOPBACK_DISABLED=false
    return 0
}

# write_override: Drop-in des rootless docker.service schreiben. OVERRIDE_CHANGED=1, wenn geändert.
# Netz-Treiber festlegen, Host-Loopback sperren (außer bei host-Regel), ohne br_netfilter nicht
# starten (sonst fehlt das Netz still), Socket für HOST_USER freigeben.
write_override() {
    local f=$CFG/systemd/user/docker.service.d/override.conf new
    new=$(
        echo "[Service]"
        echo 'Environment="DOCKERD_ROOTLESS_ROOTLESSKIT_NET=slirp4netns"'
        echo 'Environment="DOCKERD_ROOTLESS_ROOTLESSKIT_PORT_DRIVER=builtin"'
        echo "Environment=\"DOCKERD_ROOTLESS_ROOTLESSKIT_DISABLE_HOST_LOOPBACK=$HOST_LOOPBACK_DISABLED\""
        echo "ExecStartPre=/bin/sh -c 'test -d /sys/module/br_netfilter || { echo \"Kernelmodul br_netfilter fehlt (sudo modprobe br_netfilter, siehe setup-host.sh)\" >&2; exit 1; }'"
        if [[ -n $HOST_USER ]]; then
            echo "ExecStartPost=-/usr/bin/setfacl -m u:$HOST_USER:x %t"
            echo "ExecStartPost=-/usr/bin/setfacl -m u:$HOST_USER:rw %t/docker.sock"
        fi
    )
    OVERRIDE_CHANGED=0
    [[ -f $f && ! -L $f && $(cat "$f") == "$new" ]] && return 0
    rm -f "$f"
    printf '%s\n' "$new" > "$f"
    chown "$SBX_USER:" "$f"
    OVERRIDE_CHANGED=1
}

# --- --allow: nur Netz-Ausnahmen ---------------------------------------------
if [[ $MODE == allow ]]; then
    id "$SBX_USER" >/dev/null 2>&1 || die "User $SBX_USER fehlt – zuerst sudo ./setup-host.sh"
    systemctl is-active -q sandbox-firewall.service || die "sandbox-firewall.service inaktiv – zuerst sudo ./setup-host.sh"
    SUID=$(id -u "$SBX_USER")
    SHOME=$(getent passwd "$SBX_USER" | cut -d: -f6)
    RT=/run/user/$SUID
    CFG=$SHOME/.config
    [[ -d $CFG/systemd/user/docker.service.d ]] || die "$CFG/systemd/user/docker.service.d fehlt – zuerst sudo ./setup-host.sh"
    install_allow
    SANDBOX_USER=$SBX_USER /usr/local/sbin/sandbox-firewall.sh
    write_override
    if (( OVERRIDE_CHANGED )); then
        echo "Daemon-Konfiguration geändert (DISABLE_HOST_LOOPBACK=$HOST_LOOPBACK_DISABLED) – rootless-Daemon wird neu gestartet"
        sudo -u "$SBX_USER" env -i HOME="$SHOME" XDG_RUNTIME_DIR="$RT" DBUS_SESSION_BUS_ADDRESS="unix:path=$RT/bus" \
            PATH=/usr/bin:/bin systemctl --user daemon-reload
        sudo -u "$SBX_USER" env -i HOME="$SHOME" XDG_RUNTIME_DIR="$RT" DBUS_SESSION_BUS_ADDRESS="unix:path=$RT/bus" \
            PATH=/usr/bin:/bin systemctl --user restart docker.service
        echo "Container ist gestoppt – neu starten mit: ./sandbox-start.sh"
    fi
    echo "Ausnahmen aktiv. Prüfen: sudo ./test.sh"
    exit 0
fi

# --- 1. Pakete ---------------------------------------------------------------
missing=()
command -v newuidmap >/dev/null                     || missing+=(uidmap)
command -v slirp4netns >/dev/null                   || missing+=(slirp4netns)
command -v setfacl >/dev/null                       || missing+=(acl)
command -v jq >/dev/null                            || missing+=(jq)
command -v dockerd-rootless-setuptool.sh >/dev/null || missing+=(docker-ce-rootless-extras)
dpkg -s dbus-user-session >/dev/null 2>&1           || missing+=(dbus-user-session)
if (( ${#missing[@]} )); then
    echo "Installiere: ${missing[*]}"
    apt-get update
    apt-get install -y --no-install-recommends "${missing[@]}"
fi
# Kernelmodule, die der rootless-Daemon nicht selbst laden darf:
# - ip_tables: verlangt dockerd-rootless-setuptool.sh (auch bei reinem nf_tables-Host).
#   --skip-iptables wäre keine Lösung: Daemon liefe mit --iptables=false -> kein NAT, kein Internet.
# - bridge, br_netfilter: Netz "sandbox" mit enable_icc=false. Fehlen sie beim Boot, legt der Daemon
#   das Netz nicht an und der Container scheitert mit "network … does not exist".
# Dauerhaft über $MODLOAD; user@$SBX_USER startet nach systemd-modules-load (Schritt 3).
for m in $MODULES; do
    modprobe "$m" || die "Kernelmodul $m lässt sich nicht laden"
done
printf '# Docker-Sandbox (setup-host.sh): Module für den rootless-Daemon\n' > "$MODLOAD"
printf '%s\n' $MODULES >> "$MODLOAD"
echo "Kernelmodule $MODULES geladen (dauerhaft: $MODLOAD)"

# --- 2. User -----------------------------------------------------------------
if ! id "$SBX_USER" >/dev/null 2>&1; then
    useradd -m -s /usr/sbin/nologin -c "Docker-Sandbox (rootless)" "$SBX_USER"
fi
id -nG "$SBX_USER" | grep -qwE 'docker|sudo|adm|lxd' \
    && die "$SBX_USER ist Mitglied einer privilegierten Gruppe (docker/sudo/adm/lxd)"
SUID=$(id -u "$SBX_USER")
SHOME=$(getent passwd "$SBX_USER" | cut -d: -f6)
SUBUID=$(awk -F: -v u="$SBX_USER" '$1==u{print $2; exit}' /etc/subuid)
SUBGID=$(awk -F: -v u="$SBX_USER" '$1==u{print $2; exit}' /etc/subgid)
[[ -n $SUBUID && -n $SUBGID ]] \
    || die "$SBX_USER fehlt in /etc/subuid bzw. /etc/subgid (usermod --add-subuids/--add-subgids)"
# Rootless: Container-UID 0 -> $SUID, Container-UID n>0 -> SUBUID + n - 1
CUID=$((SUBUID + APP_UID - 1))
CGID=$((SUBGID + APP_UID - 1))
echo "Container-UID 0 -> Host-UID $SUID ($SBX_USER), Container-UID $APP_UID -> Host-UID $CUID"

# --- 3. Firewall + systemd-Units ---------------------------------------------
install_allow

install -m 755 "$DIR/sandbox-firewall.sh" /usr/local/sbin/sandbox-firewall.sh
cat > /etc/systemd/system/sandbox-firewall.service <<EOF
[Unit]
Description=Firewall fuer Docker-Sandbox (User $SBX_USER: kein Zugriff auf Host/LAN)
After=network-pre.target ufw.service
Before=user@$SUID.service

[Service]
Type=oneshot
Environment=SANDBOX_USER=$SBX_USER
ExecStart=/usr/local/sbin/sandbox-firewall.sh
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
# Fail-closed: Ohne Firewall startet die User-Session (und damit der Daemon) nicht.
# Erst nach systemd-modules-load: br_netfilter muss beim Start des Daemons geladen sein.
install -d "/etc/systemd/system/user@$SUID.service.d"
cat > "/etc/systemd/system/user@$SUID.service.d/sandbox-firewall.conf" <<EOF
[Unit]
Requires=sandbox-firewall.service
Wants=systemd-modules-load.service
After=sandbox-firewall.service systemd-modules-load.service
EOF
# Rechnernamen in allow.conf alle 2 Minuten neu auflösen (nur Chain SANDBOX-ALLOW)
cat > /etc/systemd/system/sandbox-firewall-refresh.service <<EOF
[Unit]
Description=Sandbox-Firewall: Rechnernamen der Ausnahmen neu aufloesen
After=sandbox-firewall.service
Requisite=sandbox-firewall.service

[Service]
Type=oneshot
Environment=SANDBOX_USER=$SBX_USER
ExecStart=/usr/local/sbin/sandbox-firewall.sh --refresh
EOF
cat > /etc/systemd/system/sandbox-firewall-refresh.timer <<EOF
[Unit]
Description=Sandbox-Firewall: Ausnahmen alle 2 Minuten aktualisieren

[Timer]
OnBootSec=1min
OnUnitActiveSec=2min
AccuracySec=10s

[Install]
WantedBy=timers.target
EOF
systemctl daemon-reload
systemctl reenable sandbox-firewall.service
systemctl start sandbox-firewall.service
SANDBOX_USER=$SBX_USER /usr/local/sbin/sandbox-firewall.sh   # Regeln aktualisieren, ohne die Session neu zu starten
systemctl reenable sandbox-firewall-refresh.timer
systemctl restart sandbox-firewall-refresh.timer

# --- 4. Rootless-Daemon ------------------------------------------------------
loginctl enable-linger "$SBX_USER"
systemctl start "user@$SUID.service"
RT=/run/user/$SUID
SOCK=$RT/docker.sock
for _ in {1..20}; do [[ -S $RT/bus ]] && break; sleep 0.5; done
[[ -S $RT/bus ]] || die "User-Session von $SBX_USER startet nicht ($RT/bus fehlt)"

as_sbx() {
    (cd "$SHOME" && sudo -u "$SBX_USER" env -i HOME="$SHOME" USER="$SBX_USER" \
        XDG_RUNTIME_DIR="$RT" DBUS_SESSION_BUS_ADDRESS="unix:path=$RT/bus" \
        PATH=/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin "$@")
}

CFG=$SHOME/.config
for d in "$CFG" "$CFG/docker" "$CFG/systemd" "$CFG/systemd/user" "$CFG/systemd/user/docker.service.d"; do
    install -d -o "$SBX_USER" -g "$SBX_USER" -m 700 "$d"
done

# Daemon-Konfiguration: öffentliche DNS, Registry-Mirror vom System-Docker übernehmen
mirrors=$(jq -c '."registry-mirrors" // []' /etc/docker/daemon.json 2>/dev/null || echo '[]')
jq -n --argjson m "$mirrors" '{dns: ["9.9.9.9", "1.1.1.1"], "registry-mirrors": $m}' \
    > "$CFG/docker/daemon.json"
chown "$SBX_USER:" "$CFG/docker/daemon.json"

write_override

if [[ ! -f $CFG/systemd/user/docker.service ]]; then
    as_sbx dockerd-rootless-setuptool.sh install
fi
as_sbx systemctl --user daemon-reload
as_sbx systemctl --user enable docker.service
as_sbx systemctl --user restart docker.service

D=(docker -H "unix://$SOCK")
for _ in {1..30}; do "${D[@]}" info >/dev/null 2>&1 && break; sleep 1; done
"${D[@]}" info --format '{{json .SecurityOptions}}' | grep -q rootless \
    || die "rootless-Daemon nicht erreichbar ($SOCK), siehe: sudo -u $SBX_USER XDG_RUNTIME_DIR=$RT journalctl --user -u docker"

# --- 5. Netzwerk (im rootless-Daemon) ----------------------------------------
if ! "${D[@]}" network inspect "$NET" >/dev/null 2>&1; then
    "${D[@]}" network create --driver bridge --subnet "$SUBNET" \
        -o com.docker.network.bridge.enable_icc=false \
        "$NET"
fi
# compose.yaml nutzt "$NET" als externes Netz: Fehlt es im System-Docker, schlägt ein
# versehentliches "docker compose up" ohne --context sandbox fehl (gewollt).
if docker -H unix:///var/run/docker.sock network inspect "$NET" >/dev/null 2>&1; then
    echo "WARNUNG: System-Docker hat ein Netz '$NET' -> Schutz gegen falschen Daemon fehlt."
    echo "         Entfernen mit: docker -H unix:///var/run/docker.sock network rm $NET"
fi

# --- 6. Data-Verzeichnis -----------------------------------------------------
# Eigentümer ist HOST_USER (bzw. root), kein chown auf die Container-UID.
# Container-UID $APP_UID (Host-UID $CUID) bekommt rwX per ACL, Default-ACL für neue Dateien.
# Symlinks werden übersprungen (setfacl würde sonst das Ziel ändern, evtl. außerhalb von DATA_DIR).
if [[ ! -d $DATA_DIR ]]; then
    install -d -m 750 ${HOST_USER:+-o "$HOST_USER" -g "$HOST_USER"} "$DATA_DIR"
    echo "$DATA_DIR angelegt"
fi
# HOME des Containers (compose.yaml: HOME=/data/.home)
[[ -d $DATA_DIR/.home ]] || install -d -m 750 ${HOST_USER:+-o "$HOST_USER" -g "$HOST_USER"} "$DATA_DIR/.home"
SSH_DIR=$DATA_DIR/.home/.ssh       # wird von den ACLs ausgenommen, siehe 6a

find "$DATA_DIR" -path "$SSH_DIR" -prune -o ! -type l -exec setfacl -m "u:$CUID:rwX,g:$CGID:rwX" {} +
find "$DATA_DIR" -path "$SSH_DIR" -prune -o -type d -exec setfacl -m "d:u:$CUID:rwX,d:g:$CGID:rwX" {} +
echo "ACL: Container-UID $APP_UID (Host-UID $CUID) darf $DATA_DIR lesen/schreiben"
# Vom Container angelegte Dateien gehören Host-UID $CUID -> HOST_USER per Default-ACL Zugriff geben
if [[ -n $HOST_USER ]]; then
    find "$DATA_DIR" -path "$SSH_DIR" -prune -o -type d -exec setfacl -m "d:u:$HOST_USER:rwX" {} +
    echo "ACL: $HOST_USER behält Zugriff auf neue Dateien in $DATA_DIR"

    # Die Default-ACL reicht nicht: Die Maske neuer Dateien folgt dem Modus beim Anlegen
    # (600/700 -> HOST_USER kein Zugriff, 644 -> nur lesen). Der Timer setzt die Maske alle 3 Minuten
    # für Dateien der Container-UID: Dateien rw, Verzeichnisse und für den Eigentümer ausführbare
    # Dateien rwx (Maske explizit: rwX würde x setzen, sobald ein ACL-Eintrag x hat). Läuft als $CUID (nur eigene
    # Dateien änderbar, kein root auf container-schreibbaren Pfaden), Symlinks werden übersprungen.
    cat > /etc/systemd/system/sandbox-data-acl.service <<EOF
[Unit]
Description=Sandbox: Dateien der Container-UID für $HOST_USER les-/schreibbar machen

[Service]
Type=oneshot
ExecStart=-/usr/bin/setpriv --reuid=$CUID --regid=$CGID --clear-groups -- /usr/bin/find $DATA_DIR -path $SSH_DIR -prune -o -user $CUID -type f ! -perm -u=x ( ! -perm -g=rw -o -perm -g=x ) -execdir /usr/bin/setfacl -m u:$HOST_USER:rw,u:$CUID:rw,g:$CGID:rw,m::rw {} +
ExecStart=-/usr/bin/setpriv --reuid=$CUID --regid=$CGID --clear-groups -- /usr/bin/find $DATA_DIR -path $SSH_DIR -prune -o -user $CUID ( -type d -o -type f -perm -u=x ) ! -perm -g=rwx -execdir /usr/bin/setfacl -m u:$HOST_USER:rwx,u:$CUID:rwx,g:$CGID:rwx,m::rwx {} +
EOF
    cat > /etc/systemd/system/sandbox-data-acl.timer <<'EOF'
[Unit]
Description=Sandbox: Zugriff des Host-Users auf das Data-Verzeichnis alle 3 Minuten nachziehen

[Timer]
OnBootSec=1min
OnUnitActiveSec=3min
AccuracySec=30s

[Install]
WantedBy=timers.target
EOF
    systemctl daemon-reload
    systemctl start sandbox-data-acl.service
    systemctl reenable sandbox-data-acl.timer
    systemctl restart sandbox-data-acl.timer
    echo "ACL: sandbox-data-acl.timer gibt $HOST_USER alle 3 Minuten Zugriff auf Dateien des Containers"
fi

# --- 6a. SSH: Keys + config aus SSH_SRC nach .home/.ssh (doc/README.md Abschnitt 9) ---
# Kopie statt Mount (keine weiteren Host-Mounts). OpenSSH verlangt Eigentümer = User im Container
# und keine Gruppenrechte (auch keine ACL-Maske) -> .ssh ohne ACLs, 0700, Host-UID $CUID.
# Alle Schreibzugriffe in .ssh laufen als $CUID (setpriv): .home ist für den Container schreibbar,
# ein dort untergeschobener Symlink kann root so nicht auf fremde Dateien umlenken.
as_cuid() { setpriv --reuid="$CUID" --regid="$CGID" --clear-groups -- "$@"; }
SAFE_NAME='^[A-Za-z0-9][A-Za-z0-9._-]*$'
MANIFEST=.from-sandbox-ssh          # Liste der zuletzt kopierten Dateien (zum Entfernen gelöschter)
if [[ ! -e $SSH_SRC ]]; then
    install -d -m 700 ${HOST_USER:+-o "$HOST_USER" -g "$HOST_USER"} "$SSH_SRC"
    echo "$SSH_SRC angelegt – Keys und config für die Sandbox hier ablegen"
fi
[[ -d $SSH_SRC && ! -L $SSH_SRC ]] || die "$SSH_SRC ist kein Verzeichnis"
(( (8#$(stat -c %a "$SSH_SRC") & 8#077) == 0 )) \
    || echo "WARNUNG: $SSH_SRC für Gruppe/andere zugänglich – chmod 700 $SSH_SRC"
[[ -L $SSH_DIR ]] && die "$SSH_DIR ist ein Symlink"
[[ -e $SSH_DIR && $(stat -c %u "$SSH_DIR") != "$CUID" ]] && chown -h "$CUID:$CGID" "$SSH_DIR"
as_cuid mkdir -p -m 700 "$SSH_DIR"
as_cuid setfacl -R -P -b "$SSH_DIR"
as_cuid chmod 700 "$SSH_DIR"
as_cuid find "$SSH_DIR" -mindepth 1 ! -type l -user "$CUID" -exec chmod go-rwx {} +
find "$SSH_DIR" -mindepth 1 ! -user "$CUID" -printf "WARNUNG: %p gehört nicht Host-UID $CUID\n"

old=$(as_cuid cat "$SSH_DIR/$MANIFEST" 2>/dev/null || true)
copied=()
for src in "$SSH_SRC"/* "$SSH_SRC"/.[!.]*; do
    [[ -e $src || -L $src ]] || continue
    f=${src##*/}
    if [[ -L $src || ! -f $src || ! $f =~ $SAFE_NAME ]]; then
        echo "WARNUNG: $src übersprungen (nur normale Dateien, Name [A-Za-z0-9._-])"
        continue
    fi
    mode=600; [[ $f == *.pub ]] && mode=644
    as_cuid sh -c 'umask 077; cat > "$1.tmp" && chmod "$2" "$1.tmp" && mv -f "$1.tmp" "$1"' \
        _ "$SSH_DIR/$f" "$mode" < "$src"
    copied+=("$f")
done
for f in $old; do
    [[ $f =~ $SAFE_NAME ]] || continue
    printf '%s\n' "${copied[@]}" | grep -qxF -- "$f" && continue
    as_cuid rm -f -- "$SSH_DIR/$f"
    echo "~/.ssh/$f entfernt (nicht mehr in $SSH_SRC)"
done
printf '%s\n' "${copied[@]}" | as_cuid sh -c 'umask 077; cat > "$1"' _ "$SSH_DIR/$MANIFEST"
echo "$SSH_DIR: 0700, Host-UID $CUID, ohne ACLs; aus $SSH_SRC kopiert: ${copied[*]:-nichts}"

# --- 7. Docker-Context für HOST_USER -----------------------------------------
if [[ -n $HOST_USER ]] && ! sudo -u "$HOST_USER" -H docker context inspect "$NET" >/dev/null 2>&1; then
    sudo -u "$HOST_USER" -H docker context create "$NET" \
        --description "Rootless-Daemon des Users $SBX_USER" \
        --docker "host=unix://$SOCK"
fi

echo
echo "Fertig. setup-host.sh ist ab jetzt nur bei Änderungen an der Firewall-Infrastruktur nötig"
echo "(Netz-Ausnahmen: sudo ./setup-host.sh --allow). Weiter als normaler User, ohne sudo:"
echo "  docker --context $NET compose build     # nach Änderung an Dockerfile/packages.txt/install.sh"
echo "  ./sandbox-start.sh                       # startet den Container (nicht automatisch beim Boot)"
echo "  sudo ./test.sh"
