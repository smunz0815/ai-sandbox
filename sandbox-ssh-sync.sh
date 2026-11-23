#!/usr/bin/env bash
# SSH-Keys + config aus SSH_SRC nach ~/.ssh im laufenden Container kopieren – ohne root.
# Aufruf (als normaler Host-User, ohne root):  ./sandbox-ssh-sync.sh
#
# Gleiche Regeln wie setup-host.sh Abschnitt 6a (doc/README.md Abschnitt 9):
#  - nur normale Dateien, Name [A-Za-z0-9._-], keine Symlinks/Unterordner
#  - privat 0600, *.pub 0644, ~/.ssh 0700, Eigentümer Container-UID (Schreiben im Container als app)
#  - in SSH_SRC gelöschte Dateien verschwinden aus ~/.ssh (Liste ~/.ssh/.from-sandbox-ssh)
# Kopie statt Mount: die Dateien gehen per stdin (tar) in den Container, es wird nichts zurückgelesen.
set -euo pipefail

CTX="${SANDBOX_CONTEXT:-sandbox}"
C=sandbox
APP_UID=1000                                                      # muss zu APP_UID im Dockerfile passen
SBX_USER=sandbox
SAFE_NAME='^[A-Za-z0-9][A-Za-z0-9._-]*$'
DIR="$(cd "$(dirname "$0")" && pwd)"

die()  { echo "FEHLER: $*" >&2; exit 1; }
warn() { echo "WARNUNG: $*" >&2; }

# Pfad NAME aus .env (gemeinsam mit compose.yaml): absolut, ohne Leerzeichen/Anführungszeichen/..
conf_path() {
    local v
    [[ -f $DIR/.env ]] || die "$DIR/.env fehlt – cp .env.example .env und Pfade anpassen"
    v=$(sed -n "s/^$1=//p" "$DIR/.env" 2>/dev/null | tail -n 1)
    [[ $v =~ ^/[A-Za-z0-9._/-]+$ && /$v/ != */../* && $v != */USER/* ]] \
        || die "$1 fehlt oder ungültig in $DIR/.env (absoluter Pfad, ohne Leerzeichen/Anführungszeichen/.., Platzhalter USER ersetzen)"
    printf '%s\n' "${v%/}"
}
DATA_DIR=$(conf_path DATA_DIR)
SSH_SRC="${SSH_SRC:-$(conf_path SSH_SRC)}"   # Umgebung überschreibt (test.sh nutzt eine Test-Quelle)

[[ $EUID -ne 0 ]] || die "nicht als root ausführen (als normaler User)"
for a in "$DATA_DIR" "$DIR"; do   # SSH_SRC weder in noch über Data-Verzeichnis oder Sandbox-Projekt
    case "${SSH_SRC%/}/" in "${a%/}/"*) die "$SSH_SRC liegt in $a" ;; esac
    case "${a%/}/" in "${SSH_SRC%/}/"*) die "$a liegt in $SSH_SRC" ;; esac
done
[[ -d $SSH_SRC && ! -L $SSH_SRC ]] || die "$SSH_SRC fehlt oder ist kein Verzeichnis (mkdir -m 700 $SSH_SRC)"
(( (8#$(stat -c %a "$SSH_SRC") & 8#077) == 0 )) \
    || warn "$SSH_SRC für Gruppe/andere zugänglich – chmod 700 $SSH_SRC"

# Nur gegen den rootless-Daemon des Users sandbox
SUID=$(id -u "$SBX_USER" 2>/dev/null) || die "User $SBX_USER fehlt – sudo ./setup-host.sh"
host=$(docker context inspect "$CTX" --format '{{.Endpoints.docker.Host}}' 2>/dev/null) \
    || die "Docker-Context $CTX fehlt – sudo ./setup-host.sh"
[[ $host == "unix:///run/user/$SUID/docker.sock" ]] \
    || die "Context $CTX zeigt auf $host statt auf den rootless-Daemon von $SBX_USER"
D=(docker --context "$CTX")
[[ $("${D[@]}" inspect -f '{{.State.Running}}' "$C" 2>/dev/null) == true ]] \
    || die "Container $C läuft nicht – ./sandbox-start.sh"

files=()
for src in "$SSH_SRC"/* "$SSH_SRC"/.[!.]*; do
    [[ -e $src || -L $src ]] || continue
    f=${src##*/}
    if [[ -L $src || ! -f $src || ! $f =~ $SAFE_NAME ]]; then
        warn "$src übersprungen (nur normale Dateien, Name [A-Za-z0-9._-])"
        continue
    fi
    files+=("$f")
done

# Im Container (als app): entpacken in ein Temp-Verzeichnis in ~/.ssh, Rechte setzen, umbenennen,
# Dateien aus dem alten Manifest entfernen, die nicht mehr in SSH_SRC sind.
# ACLs: das Image hat kein setfacl. .ssh legt setup-host.sh einmalig ohne ACLs an; hat es doch
# welche (z. B. per Default-ACL neu entstanden), bricht der Sync ab statt OpenSSH-Fehler zu erzeugen.
# shellcheck disable=SC2016
inner='
set -eu
S=$HOME/.ssh M=.from-sandbox-ssh
die() { echo "FEHLER: $*" >&2; exit 1; }
[ ! -L "$S" ] || die "~/.ssh ist ein Symlink"
[ -d "$S" ] || die "~/.ssh fehlt – einmalig sudo ./setup-host.sh (legt es ohne ACLs an)"
case $(ls -ld "$S" | cut -c11) in +) die "~/.ssh hat ACLs – einmalig sudo ./setup-host.sh" ;; esac
chmod 700 "$S"
umask 077
T=$(mktemp -d "$S/.sync.XXXXXX")
trap "rm -rf \"$T\"" EXIT
tar -xf - -C "$T" --no-same-owner --no-same-permissions
for f in "$@"; do
	[ -f "$T/$f" ] && [ ! -L "$T/$f" ] || die "$f fehlt im Archiv"
	case $f in *.pub) chmod 644 "$T/$f" ;; *) chmod 600 "$T/$f" ;; esac
	mv -f "$T/$f" "$S/$f"
done
if [ -f "$S/$M" ] && [ ! -L "$S/$M" ]; then
	while IFS= read -r f; do
		case $f in ""|.*/*|*/*|.|..) continue ;; esac
		keep=0; for n in "$@"; do [ "$n" = "$f" ] && keep=1; done
		[ $keep = 1 ] && continue
		rm -f -- "$S/$f" && echo "~/.ssh/$f entfernt (nicht mehr in SSH_SRC)"
	done < "$S/$M"
fi
rm -f "$S/$M"
for f in "$@"; do printf "%s\n" "$f"; done > "$S/$M"
'
# Liste per -T (auch leer gültig: leeres Archiv -> im Container nur Aufräumen)
if (( ${#files[@]} )); then printf '%s\0' "${files[@]}"; fi \
    | tar -C "$SSH_SRC" -cf - --no-recursion --null -T - \
    | "${D[@]}" exec -i -u "$APP_UID" "$C" sh -c "$inner" sh "${files[@]}" \
    || die "Kopieren nach ~/.ssh im Container fehlgeschlagen"
echo "~/.ssh im Container: 0700, ohne ACLs; aus $SSH_SRC kopiert: ${files[*]:-nichts}"
