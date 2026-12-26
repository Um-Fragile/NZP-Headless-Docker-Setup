#!/usr/bin/env bash
# =============================================================================
# nzp-server-setup.sh - NZ:P (Nazi Zombies: Portable) dedicated server in Docker
#
# Target: headless Ubuntu Server (x86_64 or arm64). Run once as root/sudo:
#     sudo ./nzp-server-setup.sh
# Re-running is safe: it re-applies /etc/nzp-server/nzp-server.conf and
# recreates the container (game data in /var/lib/nzp-server is kept).
#
# What it does
#   1. Installs dependencies (curl, jq, Docker Engine from Docker's apt repo)
#   2. Writes a config file  /etc/nzp-server/nzp-server.conf  (edit, then re-run
#      this script or run `sudo nzp-server recreate`)
#   3. Builds a small image (/opt/nzp-server) and creates the container
#   4. Installs a daily systemd timer that rebuilds the image on a fresh base,
#      checks GitHub for new NZ:P engine/content builds and restarts the
#      container if anything changed. The container downloads the update itself
#      on start, so you never have to redeploy this script.
#
# ENGINE=vril (default): the engine the handheld ports (Vita/3DS/PSP/Switch) are
# built on. Standard Quake protocol, UDP 26000, answers LAN discovery.
# ENGINE=fte: the docs' FTEQW dedicated server for PC/web clients (UDP 27500).
#
# Reference: https://docs.nzp.gay/server/server-setup
# =============================================================================
set -euo pipefail

INSTALL_DIR=/opt/nzp-server
CONF_DIR=/etc/nzp-server
CONF=$CONF_DIR/nzp-server.conf
DATA_DIR=/var/lib/nzp-server

log()  { printf '\033[1;32m[nzp-setup]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[nzp-setup]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[nzp-setup]\033[0m %s\n' "$*" >&2; exit 1; }

[[ $EUID -eq 0 ]] || exec sudo -E bash "$0" "$@"
command -v apt-get >/dev/null || die "This script targets Ubuntu/Debian (apt-get not found)."

# --------------------------------------------------------------------------
# 1. Dependencies
# --------------------------------------------------------------------------
log "Installing base packages..."
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq ca-certificates curl gnupg jq >/dev/null

if command -v docker >/dev/null && docker info >/dev/null 2>&1; then
    log "Docker already installed: $(docker --version)"
else
    log "Installing Docker Engine from Docker's official apt repository..."
    . /etc/os-release
    distro=$ID; [[ $distro == ubuntu || $distro == debian ]] || distro=ubuntu
    codename=${UBUNTU_CODENAME:-$VERSION_CODENAME}
    install -m 0755 -d /etc/apt/keyrings
    curl -fsSL "https://download.docker.com/linux/$distro/gpg" -o /etc/apt/keyrings/docker.asc
    chmod a+r /etc/apt/keyrings/docker.asc
    echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/$distro $codename stable" \
        > /etc/apt/sources.list.d/docker.list
    apt-get update -qq
    apt-get install -y -qq docker-ce docker-ce-cli containerd.io docker-buildx-plugin >/dev/null
    systemctl enable --now docker
fi

# --------------------------------------------------------------------------
# 2. Config file (never overwritten once it exists)
# --------------------------------------------------------------------------
mkdir -p "$CONF_DIR" "$INSTALL_DIR" "$DATA_DIR/config"
if [[ ! -f $CONF ]]; then
    log "Writing default config to $CONF"
    cat > "$CONF" <<'EOF'
# NZ:P server config. Sourced as bash. After editing run: sudo nzp-server recreate

# --- Server --------------------------------------------------------------
# vril = handhelds (Vita/3DS/...) + same-engine PC builds, plain Quake UDP.
#        Clients MUST run the same NZ:P nightly build as the server.
# fte  = docs' FTEQW server for the desktop/web FTE builds (PORT 27500).
ENGINE=vril
# --- Map rotation (vril only) -------------------------------------------
# Off by default. When ON, after a game ends and the server empties it restarts
# on the next map. Not all maps are stable, so only maps you list are used.
# List lives in /var/lib/nzp-server/config/map-rotation.txt (one map per line,
# # comments; edits apply live, no restart). If that file is absent,
# MAP_ROTATION below is used. Unknown maps are skipped with a log warning.
ROTATION_ENABLED=0
ROTATION_ORDER=sequential      # sequential | random
MAP_ROTATION="ndu 4all"
ROTATION_POLL_SECONDS=5
# Max players (vril only)
MAX_PLAYERS=4
# (fte only) native = desktop UDP, web = browser WebSocket/TCP
# NOTE: one server instance speaks one protocol. Web clients join with
# "connect ws://<server-ip>:<port>" typed in the console of an http:// (not https) page.
MODE=native
# 26000 is the Quake default for vril; use 27500 for fte
PORT=26000
MAP=ndu
SERVER_HOSTNAME="NZP_Docker_Server"   # no spaces for vril
# (fte only) LAN-only: 0 = not advertised to frag-net (join by IP).
SV_PUBLIC=0
# Optional extra engine args / cvars, e.g. "+set sv_mintic 0.03 +set net_mtu 1200"
EXTRA_ARGS=""
# Drop any .cfg files into /var/lib/nzp-server/config/ ; they are copied into the
# game dir on every start and 'extra.cfg' (if present) is exec'd at startup.

# --- Networking ----------------------------------------------------------
# host = recommended by frag-net docs (avoids wrong/ephemeral public ports)
# bridge = normal Docker NAT with the port published
NETWORK_MODE=host
# Open PORT in ufw if ufw is active (1/0). Only private LAN ranges
# (10/8, 172.16/12, 192.168/16) are allowed in, never the whole internet.
OPEN_FIREWALL=1

# --- Updates -------------------------------------------------------------
# AUTO_UPDATE: container fetches newer engine/content from GitHub on each start.
AUTO_UPDATE=1
# HOST_AUTO_UPDATE: daily systemd timer that checks for updates and restarts the
# container when one is found (also rebuilds the image on a fresh base image).
# The restart briefly disconnects players. Time is set in the timer (04:30).
HOST_AUTO_UPDATE=1

# --- Update sources (GitHub release assets) ------------------------------
# vril: one bundle (engine + game data) from the NZ:P nightly release.
VRIL_REPO=nzp-team/nzportable
VRIL_TAG=nightly
# fte: Engine = NZ:P's FTEQW nosdl binary. Content = game data bundle
# (nzp/ folder with qwprogs.dat/csprogs.dat/menu.dat + assets).
ENGINE_REPO=nzp-team/fteqw
ENGINE_TAG=bleeding-edge
CONTENT_REPO=nzp-team/fteqw
CONTENT_TAG=legacy
CONTENT_ASSET=nzportable-linux64.zip
# Optional GitHub token to avoid API rate limits (rarely needed)
GITHUB_TOKEN=""
EOF
    chmod 600 "$CONF"
fi

if [[ ! -f $DATA_DIR/config/map-rotation.txt ]]; then
    cat > "$DATA_DIR/config/map-rotation.txt" <<'EOF'
# Maps for rotation (used when ROTATION_ENABLED=1). One per line; edits apply live.
# Uncomment the maps you trust. Stability of each map is untested - try them first
# with:  connect to the server, or set MAP= in the conf and recreate.
ndu
4all
#hangar
#lexi_facility
#lexi_house
#lexi_overlook
#lexi_temple
#nzp_warehouse
#nzp_warehouse2
#wahnsinn
#fegefeuer
#dung3on
#bunker-defense
#boxxer
#loop
#b1oodv3
#b1oodv4
#christmas_special
#nzp_xmas2
EOF
fi

# --------------------------------------------------------------------------
# 3. Image build context
# --------------------------------------------------------------------------
log "Writing image build files to $INSTALL_DIR"

cat > "$INSTALL_DIR/Dockerfile" <<'EOF'
# 26.04: the nightly vril build links libFLAC.so.14 (not in 24.04)
FROM ubuntu:26.04
RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates curl jq unzip \
      libsdl2-2.0-0 libsdl2-mixer-2.0-0 libgl1 \
 && rm -rf /var/lib/apt/lists/* \
 && (userdel -r ubuntu 2>/dev/null || true) \
 && useradd -u 1000 -m -s /usr/sbin/nologin nzp \
 && mkdir /data && chown nzp:nzp /data
COPY --chmod=755 nzp-update.sh /usr/local/bin/nzp-update
COPY --chmod=755 nzp-rotate.sh /usr/local/bin/nzp-rotate
COPY --chmod=755 entrypoint.sh /usr/local/bin/entrypoint.sh
USER nzp
ENV NZP_DATA=/data SDL_AUDIODRIVER=dummy SDL_VIDEODRIVER=dummy
VOLUME /data
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
EOF

# ---- updater: runs inside the container -----------------------------------
cat > "$INSTALL_DIR/nzp-update.sh" <<'EOF'
#!/usr/bin/env bash
# nzp-update check|apply|status
#   check  : exit 0 = up to date, 10 = update available, 2 = could not check
#   apply  : download+install whatever is missing/outdated (server must be stopped)
# A component's "signature" is asset id+size+updated_at+sha256 from the GitHub API.
set -euo pipefail

DATA=${NZP_DATA:-/data}
ENGINE=${ENGINE:-vril}
GAME=$DATA/game-$ENGINE
STATE=$DATA/state-$ENGINE
VRIL_REPO=${VRIL_REPO:-nzp-team/nzportable}
VRIL_TAG=${VRIL_TAG:-nightly}
ENGINE_REPO=${ENGINE_REPO:-nzp-team/fteqw}
ENGINE_TAG=${ENGINE_TAG:-bleeding-edge}
CONTENT_REPO=${CONTENT_REPO:-nzp-team/fteqw}
CONTENT_TAG=${CONTENT_TAG:-legacy}
CONTENT_ASSET=${CONTENT_ASSET:-nzportable-linux64.zip}

case "$(uname -m)" in
    x86_64)        ENGINE_ASSET=${ENGINE_ASSET:-pc-nzp-linux64-nosdl.zip};      VRIL_ASSET=nzportable-linux64.zip ;;
    aarch64|arm64) ENGINE_ASSET=${ENGINE_ASSET:-pc-nzp-linux_arm64-nosdl.zip};  VRIL_ASSET=nzportable-linuxarm64.zip ;;
    armv7l|armhf)  ENGINE_ASSET=${ENGINE_ASSET:-pc-nzp-linux_armhf-nosdl.zip};  VRIL_ASSET=nzportable-linuxarmhf.zip ;;
    *) echo "unsupported arch $(uname -m)" >&2; exit 1 ;;
esac

mkdir -p "$GAME" "$STATE" "$DATA/tmp" "$DATA/config"
say() { echo "[nzp-update] $*" >&2; }

api() {  # api <repo> <tag>  -> release JSON
    local auth=()
    [[ -n ${GITHUB_TOKEN:-} ]] && auth=(-H "Authorization: Bearer $GITHUB_TOKEN")
    curl -fsSL --retry 3 --max-time 60 "${auth[@]}" \
        -H 'Accept: application/vnd.github+json' \
        "https://api.github.com/repos/$1/releases/tags/$2"
}

# remote_info <repo> <tag> <asset>  -> "<signature>\t<download-url>"
remote_info() {
    api "$1" "$2" | jq -er --arg n "$3" '
        .assets[] | select(.name == $n)
        | "\(.id)-\(.size)-\(.updated_at)-\(.digest // "")\t\(.browser_download_url)"'
}

case $ENGINE in
    vril) components=(bundle) ;;
    fte)  components=(engine content) ;;
    *) echo "ENGINE must be vril or fte" >&2; exit 1 ;;
esac
spec() {  # spec <component> -> repo tag asset
    case $1 in
        bundle)  echo "$VRIL_REPO $VRIL_TAG $VRIL_ASSET" ;;
        engine)  echo "$ENGINE_REPO $ENGINE_TAG $ENGINE_ASSET" ;;
        content) echo "$CONTENT_REPO $CONTENT_TAG $CONTENT_ASSET" ;;
    esac
}
local_sig() { cat "$STATE/$1.sig" 2>/dev/null || true; }
installed() {
    case $1 in
        bundle)  [[ -x $GAME/nzportable64 && -d $GAME/nzp ]] ;;
        engine)  [[ -x $GAME/nzportable64 ]] ;;
        content) [[ -d $GAME/nzp && -f $GAME/default.fmf ]] ;;
    esac
}

install_engine() {  # install_engine <zip>
    local d; d=$(mktemp -d "$DATA/tmp/eng.XXXXXX")
    unzip -q -o "$1" -d "$d"
    local bin; bin=$(find "$d" -type f -name 'nzportable*' | head -n1)
    [[ -n $bin ]] || { say "no engine binary in archive"; rm -rf "$d"; return 1; }
    install -m 0755 "$bin" "$GAME/nzportable64.new"
    mv -f "$GAME/nzportable64.new" "$GAME/nzportable64"
    rm -rf "$d"
}

install_bundle() {  # install_bundle <zip>  (vril: engine + nzp/ in one zip)
    local d; d=$(mktemp -d "$DATA/tmp/bun.XXXXXX")
    unzip -q -o "$1" -d "$d"
    [[ -f $d/nzportable64 ]] || { say "no engine binary in archive"; rm -rf "$d"; return 1; }
    [[ -d $d/nzp ]] || { say "archive has no nzp/ directory"; rm -rf "$d"; return 1; }
    install -m 0755 "$d/nzportable64" "$GAME/nzportable64.new"
    mv -f "$GAME/nzportable64.new" "$GAME/nzportable64"
    rm -rf "$GAME/nzp.old"
    [[ -d $GAME/nzp ]] && mv "$GAME/nzp" "$GAME/nzp.old"
    mv "$d/nzp" "$GAME/nzp"
    rm -rf "$GAME/nzp.old" "$d"
}

install_content() {  # install_content <zip>
    local d; d=$(mktemp -d "$DATA/tmp/cnt.XXXXXX")
    unzip -q -o "$1" -d "$d"
    [[ -d $d/nzp ]] || { say "archive has no nzp/ directory"; rm -rf "$d"; return 1; }
    [[ -f $d/default.fmf ]] && cp -f "$d/default.fmf" "$GAME/default.fmf"
    rm -rf "$GAME/nzp.old"
    [[ -d $GAME/nzp ]] && mv "$GAME/nzp" "$GAME/nzp.old"
    mv "$d/nzp" "$GAME/nzp"
    rm -rf "$GAME/nzp.old" "$d"
}

cmd=${1:-check}
need=()
for c in "${components[@]}"; do
    read -r repo tag asset <<<"$(spec "$c")"
    if ! info=$(remote_info "$repo" "$tag" "$asset"); then
        say "cannot query $repo@$tag/$asset"
        # Offline/API failure: fine if already installed, otherwise fatal for apply
        if [[ $cmd == check ]]; then exit 2; fi
        installed "$c" && continue
        exit 1
    fi
    sig=${info%%$'\t'*}; url=${info#*$'\t'}
    if ! installed "$c" || [[ $(local_sig "$c") != "$sig" ]]; then
        need+=("$c|$sig|$url|$asset")
        say "$c: update available ($asset)"
    else
        say "$c: up to date"
    fi
done

case $cmd in
    check)  [[ ${#need[@]} -eq 0 ]] && exit 0 || exit 10 ;;
    status) exit 0 ;;
    apply)
        for item in "${need[@]}"; do
            IFS='|' read -r c sig url asset <<<"$item"
            say "downloading $asset ..."
            zip=$DATA/tmp/$asset
            curl -fsSL --retry 3 --max-time 1800 -o "$zip" "$url"
            case $sig in *-sha256:*)  # verify digest when GitHub provides one
                want=${sig##*sha256:}; got=$(sha256sum "$zip" | cut -d' ' -f1)
                [[ $want == "$got" ]] || { say "checksum mismatch for $asset"; rm -f "$zip"; exit 1; } ;;
            esac
            "install_$c" "$zip"
            rm -f "$zip"
            echo "$sig" > "$STATE/$c.sig"
            say "$c installed"
        done
        # user config overlay (survives content updates)
        shopt -s nullglob
        for f in "$DATA"/config/*.cfg; do cp -f "$f" "$GAME/nzp/"; done
        ;;
    *) echo "usage: nzp-update check|apply|status" >&2; exit 1 ;;
esac
EOF

# ---- map rotation helper ---------------------------------------------------
cat > "$INSTALL_DIR/nzp-rotate.sh" <<'EOF'
#!/usr/bin/env bash
# nzp-rotate - map rotation helper for the vril engine.
#   nzp-rotate list  <gamedir>                 valid maps from the rotation list
#   nzp-rotate start <gamedir> <default-map>   map to launch with
#   nzp-rotate watch <gamedir> <engine-pid>    background watcher
# The engine's stdin console is not usable, so the watcher polls the server with
# a Quake server-info query. When players were present and the server becomes empty
# (game over / everyone left) it records the next map and stops the engine; the
# entrypoint supervisor relaunches it on that map.
# Map list: $DATA/config/map-rotation.txt (re-read live) or MAP_ROTATION (space separated).
set -u
DATA=${NZP_DATA:-/data}
STATE=$DATA/state-${ENGINE:-vril}
LIST=$DATA/config/map-rotation.txt
PORT=${PORT:-26000}
POLL=${ROTATION_POLL_SECONDS:-5}
log() { echo "[rotate] $*" >&2; }

maps() {  # maps <gamedir>
    local m raw
    if [[ -f $LIST ]]; then raw=$(sed 's/#.*//' "$LIST"); else raw=${MAP_ROTATION:-}; fi
    for m in $raw; do
        if [[ -f $1/nzp/maps/$m.bsp ]]; then echo "$m"; else log "skipping '$m' (no nzp/maps/$m.bsp)"; fi
    done
}

probe() {  # prints "<map> <players>" or nothing
    local hex b i f=0 cur="" map="" players=""
    exec 4<>"/dev/udp/127.0.0.1/$PORT" 2>/dev/null || return 1
    printf '\x80\x00\x00\x0c\x02QUAKE\x00\x03' >&4
    hex=$(timeout 2 dd bs=512 count=1 <&4 2>/dev/null | od -An -v -tx1 | tr -d ' \n')
    exec 4<&- 4>&-
    [[ ${#hex} -gt 12 ]] || return 1
    # 4-byte header + 0x83, then NUL-terminated address, hostname, map, then players byte
    for ((i=10; i<${#hex}; i+=2)); do
        b=${hex:i:2}
        if ((f<3)); then
            if [[ $b == 00 ]]; then ((f==2)) && map=$cur; cur=""; ((f++))
            else cur+=$(printf "\\x$b"); fi
        else players=$((16#$b)); break; fi
    done
    [[ -n $map && -n $players ]] && echo "$map $players"
}

next_map() {  # next_map <gamedir> <current>
    local -a list; mapfile -t list < <(maps "$1")
    local n=${#list[@]} idx cur=-1 i
    ((n)) || return 1
    if [[ ${ROTATION_ORDER:-sequential} == random ]]; then
        idx=$((RANDOM % n))
        if ((n>1)) && [[ ${list[idx]} == "$2" ]]; then idx=$(((idx+1) % n)); fi
    else
        for i in "${!list[@]}"; do [[ ${list[i]} == "$2" ]] && cur=$i; done
        idx=$(((cur+1) % n))
    fi
    echo "${list[idx]}"
}

case ${1:-} in
    list)  maps "$2" ;;
    start) # resume the last map if it is still in the list, else the default
        mkdir -p "$STATE"; last=$(cat "$STATE/current_map" 2>/dev/null || true)
        if [[ -n $last ]] && maps "$2" 2>/dev/null | grep -qx "$last"; then echo "$last"; else echo "$3"; fi ;;
    watch)
        game=$2; epid=$3; had=0; mkdir -p "$STATE"
        while kill -0 "$epid" 2>/dev/null; do
            sleep "$POLL"
            read -r map players < <(probe) || continue
            [[ -n ${players:-} ]] || continue
            if ((players > 0)); then had=1; continue; fi
            ((had)) || continue
            had=0
            nm=$(next_map "$game" "$map") || { log "rotation list has no valid maps"; continue; }
            [[ $nm == "$map" ]] && continue
            log "server empty on '$map' -> next map '$nm'"
            echo "$nm" > "$STATE/next_map"
            kill "$epid" 2>/dev/null
            break
        done ;;
    *) echo "usage: nzp-rotate list|start|watch" >&2; exit 1 ;;
esac
EOF

# ---- container entrypoint ---------------------------------------------------
cat > "$INSTALL_DIR/entrypoint.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
DATA=${NZP_DATA:-/data}
ENGINE=${ENGINE:-vril}
GAME=$DATA/game-$ENGINE

# Update/install on every start (AUTO_UPDATE=0 only installs if missing).
if [[ ${AUTO_UPDATE:-1} == 1 ]]; then
    nzp-update apply || { echo "[entrypoint] update failed; trying to start existing install" >&2; }
elif [[ ! -x $GAME/nzportable64 || ! -d $GAME/nzp ]]; then
    nzp-update apply
fi
[[ -x $GAME/nzportable64 && -d $GAME/nzp ]] || { echo "[entrypoint] game files missing, aborting" >&2; exit 1; }

# keep user cfgs in place even if update was skipped
shopt -s nullglob; for f in "$DATA"/config/*.cfg; do cp -f "$f" "$GAME/nzp/"; done

if [[ $ENGINE == vril ]]; then
    SERVER_HOSTNAME=${SERVER_HOSTNAME// /_}   # engine splits the command line on spaces
    unset DISPLAY WAYLAND_DISPLAY
    cd "$GAME"
    build_args() {   # build_args <map>
        args=(-dedicated "${MAX_PLAYERS:-4}" -port "${PORT:-26000}"
              +hostname "${SERVER_HOSTNAME:-NZP_Docker_Server}")
        [[ -f $GAME/nzp/extra.cfg ]] && args+=(+exec extra.cfg)
        # shellcheck disable=SC2206
        [[ -n ${EXTRA_ARGS:-} ]] && args+=(${EXTRA_ARGS})
        args+=(+map "$1")
    }
    if [[ ${ROTATION_ENABLED:-0} != 1 ]]; then
        build_args "${MAP:-ndu}"
        echo "[entrypoint] starting: ./nzportable64 ${args[*]}"
        exec ./nzportable64 "${args[@]}"
    fi

    # Map rotation: supervise the engine; a watcher stops it when the server
    # empties after a game and we relaunch on the next map in the list.
    state=$DATA/state-$ENGINE; mkdir -p "$state"
    stop=0; epid=""
    trap 'stop=1; [[ -n $epid ]] && kill "$epid" 2>/dev/null' TERM INT
    echo "[entrypoint] map rotation ON (${ROTATION_ORDER:-sequential}); maps: $(nzp-rotate list "$GAME" 2>/dev/null | tr '\n' ' ')"
    while ((!stop)); do
        map=$(nzp-rotate start "$GAME" "${MAP:-ndu}")
        echo "$map" > "$state/current_map"; rm -f "$state/next_map"
        build_args "$map"
        echo "[entrypoint] starting: ./nzportable64 ${args[*]}"
        ./nzportable64 "${args[@]}" & epid=$!
        nzp-rotate watch "$GAME" "$epid" & wpid=$!
        wait "$epid" || true
        kill "$wpid" 2>/dev/null || true; epid=""
        ((stop)) && break
        if [[ -f $state/next_map ]]; then echo "[entrypoint] rotating to $(cat "$state/next_map")"
            cp "$state/next_map" "$state/current_map"
        else echo "[entrypoint] engine exited unexpectedly; restarting in 3s" >&2; sleep 3; fi
    done
    exit 0
fi

case ${MODE:-native} in
    native) proto=NZP-REBOOT;     portcvar=sv_port ;;
    web)    proto=NZP-REBOOT-WEB; portcvar=sv_port_tcp ;;
    *) echo "MODE must be native or web" >&2; exit 1 ;;
esac

args=(-dedicated -basedir "$GAME"
      +set com_protocolname "$proto"
      +set "$portcvar" "${PORT:-27500}"
      +set sv_public "${SV_PUBLIC:-1}"
      +set hostname "${SERVER_HOSTNAME:-NZP Docker Server}")
[[ -f $GAME/nzp/extra.cfg ]] && args+=(+exec extra.cfg)
# shellcheck disable=SC2206
[[ -n ${EXTRA_ARGS:-} ]] && args+=(${EXTRA_ARGS})
args+=(+map "${MAP:-ndu}")

cd "$GAME"
echo "[entrypoint] starting: ./nzportable64 ${args[*]}"
exec ./nzportable64 "${args[@]}"
EOF

# --------------------------------------------------------------------------
# 4. Host control script: nzp-server
# --------------------------------------------------------------------------
cat > /usr/local/sbin/nzp-server <<'EOF'
#!/usr/bin/env bash
# nzp-server start|stop|restart|status|logs|update|recreate|auto-update
set -euo pipefail
CONF=/etc/nzp-server/nzp-server.conf
INSTALL_DIR=/opt/nzp-server
DATA_DIR=/var/lib/nzp-server
NAME=nzp-server
IMAGE=nzp-server:latest
[[ $EUID -eq 0 ]] || exec sudo "$0" "$@"
# shellcheck disable=SC1090
source "$CONF"

build() { docker build --pull -q -t "$IMAGE" "$INSTALL_DIR" >/dev/null; }

recreate() {
    docker rm -f "$NAME" >/dev/null 2>&1 || true
    mkdir -p "$DATA_DIR/config"; chown -R 1000:1000 "$DATA_DIR"
    local proto=udp net=()
    [[ ${ENGINE:-vril} == fte && ${MODE:-native} == web ]] && proto=tcp
    if [[ ${NETWORK_MODE:-host} == host ]]; then net=(--network host)
    else net=(-p "${PORT}:${PORT}/${proto}"); fi
    docker run -d --name "$NAME" --init --restart unless-stopped "${net[@]}" \
        -v "$DATA_DIR:/data" \
        -e ENGINE -e MAX_PLAYERS -e ROTATION_ENABLED -e ROTATION_ORDER -e MAP_ROTATION -e ROTATION_POLL_SECONDS -e VRIL_REPO -e VRIL_TAG -e MODE -e PORT -e MAP -e SERVER_HOSTNAME -e SV_PUBLIC -e EXTRA_ARGS -e AUTO_UPDATE \
        -e ENGINE_REPO -e ENGINE_TAG -e CONTENT_REPO -e CONTENT_TAG -e CONTENT_ASSET -e GITHUB_TOKEN \
        "$IMAGE" >/dev/null
    if [[ ${OPEN_FIREWALL:-1} == 1 ]] && command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q 'Status: active'; then
        for net in 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16; do
            ufw allow from "$net" to any port "$PORT" proto "$proto" comment 'NZP server (LAN)' >/dev/null
        done
        echo "ufw: allowed ${PORT}/${proto} from private LAN ranges"
    fi
}

timer() {
    if [[ ${HOST_AUTO_UPDATE:-1} == 1 ]]; then systemctl enable --now nzp-server-update.timer >/dev/null 2>&1
    else systemctl disable --now nzp-server-update.timer >/dev/null 2>&1 || true; fi
}

case ${1:-status} in
    start|stop|restart) docker "$1" "$NAME" ;;
    status)  docker ps -a --filter "name=^$NAME$" --format 'table {{.Names}}\t{{.Status}}\t{{.Image}}'
             systemctl list-timers nzp-server-update.timer --no-pager 2>/dev/null | head -3 || true ;;
    logs)    shift; docker logs "${@:--n200}" "$NAME" ;;
    build)   build ;;
    recreate) build; recreate; timer ;;
    update)  # manual: apply updates now
             docker restart "$NAME" >/dev/null; echo "Restarted; container pulls updates on start (see: nzp-server logs)" ;;
    auto-update)
        [[ ${HOST_AUTO_UPDATE:-1} == 1 ]] || { echo "HOST_AUTO_UPDATE=0, skipping"; exit 0; }
        before=$(docker image inspect -f '{{.Id}}' "$IMAGE" 2>/dev/null || true)
        build
        after=$(docker image inspect -f '{{.Id}}' "$IMAGE")
        if [[ $before != "$after" ]]; then
            echo "Base image changed; recreating container"; recreate; exit 0
        fi
        rc=0; docker exec "$NAME" nzp-update check || rc=$?
        case $rc in
            10) echo "NZ:P update available; restarting container"; docker restart "$NAME" >/dev/null ;;
            0)  echo "Up to date" ;;
            *)  echo "Update check failed (rc=$rc); leaving server running" ;;
        esac ;;
    *) echo "usage: nzp-server start|stop|restart|status|logs|update|recreate|auto-update"; exit 1 ;;
esac
EOF
chmod 755 /usr/local/sbin/nzp-server

# --------------------------------------------------------------------------
# 5. systemd timer for auto-update
# --------------------------------------------------------------------------
cat > /etc/systemd/system/nzp-server-update.service <<'EOF'
[Unit]
Description=Check for NZ:P server updates and restart if needed
After=docker.service network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/nzp-server auto-update
EOF
cat > /etc/systemd/system/nzp-server-update.timer <<'EOF'
[Unit]
Description=Daily NZ:P server update check

[Timer]
OnCalendar=*-*-* 04:30:00
RandomizedDelaySec=15m
Persistent=true

[Install]
WantedBy=timers.target
EOF
systemctl daemon-reload

# --------------------------------------------------------------------------
# 6. Build + run
# --------------------------------------------------------------------------
log "Building image and creating container (first start downloads ~150 MB of game files)..."
/usr/local/sbin/nzp-server recreate

log "Waiting for the server to come up..."
for _ in $(seq 1 90); do
    docker logs nzp-server 2>&1 | grep -q 'Initialized' && break
    [[ $(docker inspect -f '{{.State.Running}}' nzp-server) == true ]] || break
    sleep 2
done
docker logs --tail 15 nzp-server 2>&1 || true

cat <<EOF

Done.
  Config:      $CONF   (edit, then: sudo nzp-server recreate)
  Game data:   $DATA_DIR
  Manage:      sudo nzp-server status|logs|restart|stop|update|recreate
  Auto-update: $(grep -q '^HOST_AUTO_UPDATE=1' "$CONF" && echo "ON - daily ~04:30 (systemctl list-timers nzp-server-update.timer)" || echo "OFF")

LAN play: server listens on UDP $(. "$CONF"; echo "${PORT:-26000}") (engine: $(. "$CONF"; echo "${ENGINE:-vril}")).
  Vita/3DS: Cooperative -> LAN/Join -> pick the server from the list, or enter
  this machine's LAN IP. Handhelds must run the SAME NZ:P nightly build as the
  server. No router port-forwarding is needed.
EOF
