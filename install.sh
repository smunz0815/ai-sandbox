#!/usr/bin/env bash
# Läuft beim "docker build" als root IM IMAGE (nicht auf dem Host).
# Hier alles eintragen, was nicht per apt (packages.txt) installiert wird.
set -euo pipefail

NODE_MAJOR=24                      # Node.js LTS; Debian liefert nur 20, Claude Code braucht >= 22

CPAN_MODULES=(
    # JSON::XS
    # Mojolicious
)

NPM_GLOBAL=(
    @anthropic-ai/claude-code   # Claude Code (claude)
    opencode-ai                 # opencode
    # typescript
)

# Node.js aus offiziellem Tarball nach /usr/local (mit SHA256-Prüfung)
case "$(dpkg --print-architecture)" in
    amd64) NODE_ARCH=x64 ;;
    arm64) NODE_ARCH=arm64 ;;
    *)     echo "FEHLER: Architektur nicht unterstützt" >&2; exit 1 ;;
esac
NODE_VER=$(curl -fsSL https://nodejs.org/dist/index.json \
    | jq -r --arg m "v$NODE_MAJOR." '[.[] | select(.version | startswith($m))][0].version')
[[ $NODE_VER == v* ]] || { echo "FEHLER: Node-Version für $NODE_MAJOR nicht gefunden" >&2; exit 1; }
NODE_TGZ=node-$NODE_VER-linux-$NODE_ARCH.tar.gz
cd /tmp
curl -fsSLO "https://nodejs.org/dist/$NODE_VER/$NODE_TGZ"
curl -fsSL "https://nodejs.org/dist/$NODE_VER/SHASUMS256.txt" | grep " $NODE_TGZ\$" | sha256sum -c -
tar -xzf "$NODE_TGZ" -C /usr/local --strip-components=1 --no-same-owner \
    --exclude=CHANGELOG.md --exclude=LICENSE --exclude=README.md
rm -f "$NODE_TGZ"
cd /
echo "Node.js $(node --version), npm $(npm --version)"

if (( ${#CPAN_MODULES[@]} )); then
    cpanm --notest "${CPAN_MODULES[@]}"
    rm -rf /root/.cpanm
fi

if (( ${#NPM_GLOBAL[@]} )); then
    npm install -g "${NPM_GLOBAL[@]}"
    npm cache clean --force
fi

# share-data: eigene Dateien in /data sofort für den Host-User freigeben (sonst sandbox-data-acl.timer,
# alle 3 min). Bei Dateien mit ACL sind die Gruppenbits die ACL-Maske -> chmod g=rw / g=rwx genügt.
cat > /usr/local/bin/share-data <<'EOF'
#!/bin/bash
# Aufruf: share-data [pfad]   (Standard: /data). ~/.ssh bleibt ausgenommen (OpenSSH).
set -euo pipefail
die() { echo "FEHLER: $*" >&2; exit 1; }
target=$(realpath -e -- "${1:-/data}") || die "${1:-/data} existiert nicht"
case "$target/" in
    /data/.home/.ssh/*) die "~/.ssh wird nicht freigegeben" ;;
    /data/*)            ;;
    *)                  die "$target liegt nicht in /data" ;;
esac
# Dateien rw (auch fälschliches x entfernen), Verzeichnisse und für den Eigentümer ausführbare Dateien rwx
me=$(id -u)
find "$target" -path /data/.home/.ssh -prune -o -user "$me" -type f ! -perm -u=x \
    \( ! -perm -g=rw -o -perm -g=x \) -exec chmod g=rw {} +
find "$target" -path /data/.home/.ssh -prune -o -user "$me" \( -type d -o -type f -perm -u=x \) \
    ! -perm -g=rwx -exec chmod g=rwx {} +
EOF
chmod 755 /usr/local/bin/share-data

# opencode-Wrapper: Bun entpackt native Bibliotheken (OpenTUI) nach $TMPDIR und lädt sie per dlopen.
# /tmp ist noexec -> "failed to map segment from shared object". TMPDIR nur für opencode nach $HOME.
OC_BIN=/usr/local/bin/opencode
if [[ -L $OC_BIN ]]; then
    OC_REAL=$(readlink -f "$OC_BIN")
    [[ -x $OC_REAL ]] || { echo "FEHLER: opencode-Ziel $OC_REAL fehlt" >&2; exit 1; }
    rm -f "$OC_BIN"
    cat > "$OC_BIN" <<EOF
#!/bin/bash
# Wrapper (install.sh): TMPDIR ausführbar, da /tmp noexec ist
set -euo pipefail
export TMPDIR="\${HOME:?}/.cache/opencode-tmp"
mkdir -p -m 700 "\$TMPDIR"
exec "$OC_REAL" "\$@"
EOF
    chmod 755 "$OC_BIN"
fi

# Eigene Schritte, z. B.:
# curl -fsSL https://example.com/tool.tar.gz | tar -xz -C /usr/local/bin
