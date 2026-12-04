#!/usr/bin/env bash
# Install (or update) the Blynk Modbus gateway on a Linux gateway: Docker,
# the RS485 ports, a compose file in /opt/blynk-modbus-gateway, then start
# it. Pair it afterwards from the Blynk app (Add device).
#
#   curl -fsSL https://raw.githubusercontent.com/Blynk-Technologies/modbus-gateway-install/main/install.sh | sudo bash
#   sudo IMAGE_TAR=modbus-gateway.tar.gz bash install.sh     # image from a docker save
#
# Generic on any Debian/Ubuntu gateway with Docker's packages; the platform
# blocks below add what a particular OS needs (RobustOS Pro on Robustel's
# EG series, see ../docs/robustel-eg-notes.md).
#
# Settings (environment variables):
#   PORTS              RS485 ports in config order (ports[0], ports[1]...).
#                      RobustOS: COM numbers, default "1,2". Elsewhere:
#                      device paths, e.g. "/dev/ttyUSB0"; if unset, the
#                      ports of the last install, else it lists the serial
#                      ports and asks (needs a terminal - fine with
#                      curl | sudo bash, it reads the answer from /dev/tty).
#   RELEASE            release of github.com/Blynk-Technologies/
#                      modbus-gateway-install to install the image from,
#                      e.g. 2026-11-26 (default the latest)
#   IMAGE_TAR          load the image from this file instead
#   IMAGE              pull this image from a registry instead
#   HEALTH_SECONDS     gateway health interval, 0 = off (default 300)
#   BLYNK_TEMPLATE_ID  the template to pair into (e.g. the one a Blueprint
#                      added to the account); unset keeps the last
#                      install's, empty (BLYNK_TEMPLATE_ID=) or none pairs
#                      as a dynamic device: the template is picked in the
#                      app (Android, developer accounts)
#   SET_RS485          RobustOS: switch those COM ports to RS485 (default 1)
#   SET_BLUETOOTH      RobustOS: turn Bluetooth on for pairing (default 1)
#   DOCKER_ROUTE_FIX   RobustOS: route replies to Docker's bridge networks
#                      when the link manager marks connections (default 1,
#                      0 = don't, and remove it if an earlier run added it)
#   DOCKER_ROUTE_NET   the range that rule covers (default 172.16.0.0/12;
#                      narrow it if the site uses 172.16-31.x.x itself)
#
# Running it again updates the image and the compose file; the pairing and
# the last config live in /opt/blynk-modbus-gateway/data and are kept.

set -euo pipefail

INSTALL_DIR=/opt/blynk-modbus-gateway
RELEASES_URL=https://github.com/Blynk-Technologies/modbus-gateway-install/releases
RELEASE=${RELEASE:-}
IMAGE_TAR=${IMAGE_TAR:-}
# Where the image comes from: a release's tarball (default), a local
# tarball, or a registry. Tarballs carry the tag modbus-gateway:latest.
if [ -n "${IMAGE:-}" ]; then
    IMAGE_FROM=registry
else
    IMAGE=modbus-gateway:latest
    if [ -n "$IMAGE_TAR" ]; then IMAGE_FROM=file; else IMAGE_FROM=release; fi
fi
HEALTH_SECONDS=${HEALTH_SECONDS:-300}
if [ -z "${BLYNK_TEMPLATE_ID+set}" ] && [ -f "$INSTALL_DIR/docker-compose.yml" ]; then
    BLYNK_TEMPLATE_ID=$(sed -n 's/^ *- BLYNK_TEMPLATE_ID=//p' "$INSTALL_DIR/docker-compose.yml" | head -n 1)
fi
BLYNK_TEMPLATE_ID=${BLYNK_TEMPLATE_ID:-}
if [ "$BLYNK_TEMPLATE_ID" = none ]; then BLYNK_TEMPLATE_ID=""; fi
SET_RS485=${SET_RS485:-1}
SET_BLUETOOTH=${SET_BLUETOOTH:-1}
DOCKER_ROUTE_FIX=${DOCKER_ROUTE_FIX:-1}
DOCKER_ROUTE_NET=${DOCKER_ROUTE_NET:-172.16.0.0/12}

say() { printf '\n==> %s\n' "$*"; }
die() { printf '\nError: %s\n' "$*" >&2; exit 1; }

if [ -n "$BLYNK_TEMPLATE_ID" ] && ! [[ "$BLYNK_TEMPLATE_ID" =~ ^TMPL[A-Za-z0-9_-]+$ ]]; then
    die "BLYNK_TEMPLATE_ID should look like TMPLxxxxxxxx (got '$BLYNK_TEMPLATE_ID')"
fi

# === RobustOS Pro (Robustel EG series) ====================================
# Its own CLI (clish) and config store (uci). Each function is one step of
# the main flow below, run only on RobustOS.

robustos_install_docker() {
    # Robustel's package server, already in RobustOS Pro's apt sources.
    # No recommends: they pull git etc. from Debian's mirrors, which can
    # fail (a stale index 404'd git on 2026-11-03) and aren't needed
    say "Installing Docker from Robustel's package server"
    apt-get update
    apt-get install -y --no-install-recommends docker-ce docker-ce-cli containerd.io docker-compose-plugin
}

# With load balancing or failover, RobustOS's link manager marks connections
# and routes marked traffic by its own tables (ip rule "fwmark ... lookup
# 101"), which have no route to Docker's bridge networks: replies to
# containers go out of the WAN instead. The gateway uses host networking
# and doesn't need this, but other containers and `docker build` do.
# Robustel's fix: look up the main table for that range, before Docker
# starts at boot.
robustos_route_fix() {
    local unit=/etc/systemd/system/docker-main-route.service
    if [ "$DOCKER_ROUTE_FIX" = 1 ] && ip rule show | grep -q fwmark; then
        say "Adding the Docker bridge route fix ($DOCKER_ROUTE_NET)"
        if [ -f "$unit" ]; then systemctl stop docker-main-route.service || true; fi
        cat > "$unit" <<EOF
[Unit]
Description=Route replies to Docker's bridge networks by the main table (Blynk Modbus gateway install.sh)
After=network.target
Before=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStartPre=-/bin/ip rule del to $DOCKER_ROUTE_NET lookup main priority 100
ExecStart=/bin/ip rule add to $DOCKER_ROUTE_NET lookup main priority 100
ExecStop=/bin/ip rule del to $DOCKER_ROUTE_NET lookup main priority 100

[Install]
WantedBy=multi-user.target
EOF
        systemctl daemon-reload
        systemctl enable --now docker-main-route.service >/dev/null
    elif [ -f "$unit" ] && [ "$DOCKER_ROUTE_FIX" != 1 ]; then
        say "Removing the Docker bridge route fix"
        systemctl disable --now docker-main-route.service >/dev/null || true
        rm -f "$unit"
        systemctl daemon-reload
    fi
}

# COM number -> its stable name in $name, switched to RS485 (they ship as
# RS232, and nothing answers)
robustos_port() {
    local port=$1 key
    case "$port" in *[!0-9]*|"") die "PORTS on RobustOS are COM numbers, e.g. 1,2" ;; esac
    name=/dev/ttyCOM$port
    [ -e "$name" ] || die "$name doesn't exist on this model"
    if [ "$SET_RS485" = 1 ]; then
        key="serial_port.port_setting[$port].port_type"
        if uci get "$key" 2>/dev/null | grep -q RS485; then
            echo "COM$port is already RS485"
        else
            say "Switching COM$port to RS485"
            uci set "$key" RS485
            uci commit
        fi
    fi
}

# The app pairs over Bluetooth, which is off after a factory reset. Same
# setting as the web UI's; the adapter comes up within ~40 s, no reboot
# (Robustel, 2026-11-03). Turned on that way, bluetoothd came up without
# GattManager1/LEAdvertisingManager1 on hci0 (pairing fails: "interface
# not found ... GattManager1") until it was restarted - so check for them.
robustos_bluetooth() {
    local i
    [ "$SET_BLUETOOTH" = 1 ] || return 0
    if uci get bluetooth_ros.enable 2>/dev/null | grep -q true; then
        echo "Bluetooth is already on"
    else
        say "Turning Bluetooth on"
        uci set bluetooth_ros.enable true
        uci commit
    fi
    for i in $(seq 1 30); do
        [ -e /sys/class/bluetooth/hci0 ] && break
        sleep 2
    done
    [ -e /sys/class/bluetooth/hci0 ] || return 0
    # Give it a while either way: just after the radio comes up, a restart
    # 5 s later still hadn't brought them back (2026-11-03)
    wait_ble_advertising 20 && return 0
    say "Restarting bluetoothd (BLE advertising isn't available yet)"
    systemctl restart bluetooth
    wait_ble_advertising 30 && return 0
    echo "Warning: bluetoothd has no BLE advertising on hci0 - pairing won't work until it does"
    echo "(try: sudo systemctl restart bluetooth)"
}

wait_ble_advertising() {
    local i
    for i in $(seq 1 "$1"); do
        busctl introspect org.bluez /org/bluez/hci0 2>/dev/null | grep -q LEAdvertisingManager1 && return 0
        sleep 1
    done
    return 1
}

# clish only runs on the host, so a timer writes its status output to files
# the container reads: model, serial number, firmware (and cellular, WAN
# traffic). Don't give the container the modem's AT port - RobustOS owns it.
# clish gives root in a systemd service (no login session) only a cut-down
# command set ("Unknown command"), so the timer runs as the admin user who
# ran this script - or the first member of the sudo group.
robustos_status_timer() {
    local status_user=${SUDO_USER:-}
    if [ -z "$status_user" ] || [ "$status_user" = root ]; then
        status_user=$(getent group sudo | cut -d: -f4 | cut -d, -f1)
    fi
    [ -n "$status_user" ] || die "no admin user for the RobustOS status timer - run this with sudo"
    printf 'status system\n' | runuser -u "$status_user" -- clish -b -q 2>/dev/null | grep -q device_model \
        || echo "Warning: clish 'status system' doesn't work for $status_user - Gateway Info will lack the model"
    mkdir -p "$INSTALL_DIR/robustel"
    chown "$status_user" "$INSTALL_DIR/robustel"
    cat > "$INSTALL_DIR/robustel-status.sh" <<EOF
#!/bin/sh
# Written by install.sh: RobustOS status for the Modbus gateway container
cd "$INSTALL_DIR/robustel" || exit 1
for s in system cellular wan_links; do
    printf 'status %s\n' "\$s" | $(command -v clish) -b -q > "\$s.tmp" 2>/dev/null && mv "\$s.tmp" "\$s.txt"
done
EOF
    chmod 755 "$INSTALL_DIR/robustel-status.sh"
    cat > /etc/systemd/system/blynk-robustel-status.service <<EOF
[Unit]
Description=RobustOS status for the Blynk Modbus gateway

[Service]
Type=oneshot
User=$status_user
ExecStart=$INSTALL_DIR/robustel-status.sh
EOF
    cat > /etc/systemd/system/blynk-robustel-status.timer <<EOF
[Unit]
Description=RobustOS status for the Blynk Modbus gateway, every 5 minutes

[Timer]
OnBootSec=30s
OnUnitActiveSec=5min

[Install]
WantedBy=timers.target
EOF
    systemctl daemon-reload
    systemctl enable --now blynk-robustel-status.timer >/dev/null
    systemctl start blynk-robustel-status.service
    EXTRA_VOLUMES="$EXTRA_VOLUMES      - ./robustel:/host/robustel:ro"$'\n'
}

# === Choosing the ports (not RobustOS) ====================================

# Cellular modems show up as USB serial ports too (the CompuLab's SIMCom
# gives five) - list them last, labelled, and never as the default.
MODEM_RE='simtech|simcom|quectel|sierra|telit|u-?blox|huawei|zte|fibocom|meig|modem'

# Serial ports worth offering, one per line as "path<TAB>note": USB
# adapters by their stable /dev/serial/by-id name, then SoC/USB UARTs, then
# modem ports. ttyS* only when they're real UARTs (sysfs type != 0) - PCs
# list 32 of them, mostly not there.
serial_candidates() {
    local p real seen=" " modems=""
    for p in /dev/serial/by-id/*; do
        [ -e "$p" ] || continue
        real=$(readlink -f "$p")
        seen="$seen$real "
        if printf '%s' "${p##*/}" | grep -qiE "$MODEM_RE"; then
            modems="$modems$p"$'\t'"cellular modem? $real"$'\n'
        else
            printf '%s\t%s\n' "$p" "USB, $real"
        fi
    done
    for p in /dev/ttyUSB* /dev/ttyACM* /dev/ttymxc* /dev/ttyAMA* /dev/ttySC* /dev/ttyS*; do
        [ -e "$p" ] || continue
        case "$seen" in *" $p "*) continue ;; esac
        case "$p" in /dev/ttyS[0-9]*)
            [ "$(cat "/sys/class/tty/${p#/dev/}/type" 2>/dev/null || echo 0)" != 0 ] || continue ;;
        esac
        printf '%s\t\n' "$p"
    done
    printf '%s' "$modems"
}

# Sets PORTS: the last install's, else asked on the terminal.
choose_ports() {
    local last="" list=() notes=() line i answer chosen tok default=""
    if [ -f "$INSTALL_DIR/docker-compose.yml" ]; then
        last=$(sed -n 's/^ *- MODBUS_PORT=//p' "$INSTALL_DIR/docker-compose.yml" | head -n 1)
    fi
    if [ -n "$last" ]; then
        PORTS=$last
        echo "Keeping the ports from the last install: $PORTS (set PORTS to change)"
        return
    fi
    if ! (exec </dev/tty) 2>/dev/null; then
        die "set PORTS to the RS485 device(s), e.g. PORTS=/dev/ttyUSB0 (no terminal to ask on)"
    fi
    while IFS=$'\t' read -r line i; do
        list+=("$line"); notes+=("$i")
    done < <(serial_candidates)
    if [ "${#list[@]}" -gt 0 ]; then
        case "${notes[0]}" in *modem*) ;; *) default=1 ;; esac
    fi
    say "Which serial port(s) is the RS485 bus on?"
    if [ "${#list[@]}" -eq 0 ]; then
        echo "No serial ports found (plug in the USB-RS485 adapter?)." >/dev/tty
    fi
    for i in "${!list[@]}"; do
        echo "  $((i + 1))) ${list[$i]}${notes[$i]:+  (${notes[$i]})}"
    done >/dev/tty
    while :; do
        if [ "${#list[@]}" -gt 0 ]; then
            printf 'Numbers or paths, in bus order (ports[0], ports[1]...), e.g. "1" or "1,2"%s: ' \
                "${default:+ [$default]}" >/dev/tty
        else
            printf 'Device path(s), e.g. /dev/ttyUSB0: ' >/dev/tty
        fi
        read -r answer </dev/tty || die "no answer - set PORTS instead"
        [ -n "$answer" ] || answer=$default
        chosen=""
        for tok in ${answer//,/ }; do
            case "$tok" in
                *[!0-9]*) ;;
                *) if [ "$tok" -ge 1 ] && [ "$tok" -le "${#list[@]}" ]; then
                       tok=${list[$((tok - 1))]}
                   else
                       echo "No port $tok in the list." >/dev/tty; chosen=""; continue 2
                   fi ;;
            esac
            [ -e "$tok" ] || { echo "$tok doesn't exist." >/dev/tty; chosen=""; continue 2; }
            chosen="${chosen:+$chosen,}$tok"
        done
        [ -n "$chosen" ] && break
    done
    PORTS=$chosen
}

# === Main flow ============================================================

[ "$(id -u)" -eq 0 ] || die "run as root (sudo bash install.sh)"
[ -z "$IMAGE_TAR" ] || [ -f "$IMAGE_TAR" ] || die "IMAGE_TAR: no file $IMAGE_TAR"
# Absolute, since the install later runs from $INSTALL_DIR
[ -z "$IMAGE_TAR" ] || IMAGE_TAR=$(readlink -f "$IMAGE_TAR")

ROBUSTOS=0
if command -v clish >/dev/null && command -v uci >/dev/null; then
    ROBUSTOS=1
    PORTS=${PORTS:-1,2}
    say "RobustOS Pro detected"
else
    [ -n "${PORTS:-}" ] || choose_ports
fi

# --- Docker ---------------------------------------------------------------
if ! command -v docker >/dev/null; then
    if [ "$ROBUSTOS" = 1 ]; then
        robustos_install_docker
    else
        say "Installing Docker (get.docker.com)"
        curl -fsSL https://get.docker.com | sh
    fi
fi
systemctl enable --now docker >/dev/null 2>&1 || true
if ! docker compose version >/dev/null 2>&1; then
    # Docker without the compose plugin for root - e.g. Debian's docker.io
    # with the plugin installed per user in ~/.docker/cli-plugins (the
    # CompuLab). Use the sudo user's copy, else Docker's release binary.
    plugin_dir=/usr/local/lib/docker/cli-plugins
    user_plugin=""
    if [ -n "${SUDO_USER:-}" ]; then
        user_plugin="$(getent passwd "$SUDO_USER" | cut -d: -f6)/.docker/cli-plugins/docker-compose"
    fi
    mkdir -p "$plugin_dir"
    if [ -n "$user_plugin" ] && [ -x "$user_plugin" ]; then
        say "Using $SUDO_USER's docker compose plugin for root ($plugin_dir)"
        install -m 755 "$user_plugin" "$plugin_dir/docker-compose"
    else
        say "Installing the docker compose plugin (github.com/docker/compose)"
        curl -fsSL -o "$plugin_dir/docker-compose" \
            "https://github.com/docker/compose/releases/latest/download/docker-compose-linux-$(uname -m | sed 's/^armv7l$/armv7/')" \
            && chmod 755 "$plugin_dir/docker-compose" \
            || die "couldn't install docker compose - install docker-compose-plugin"
    fi
    docker compose version >/dev/null 2>&1 \
        || die "docker compose still missing - install docker-compose-plugin"
fi
if [ "$ROBUSTOS" = 1 ]; then robustos_route_fix; fi

# --- RS485 ports ----------------------------------------------------------
# The container sees each port under the name given (or the platform's
# stable name), mapped from the real UART resolved now: links made at boot
# (RobustOS's /dev/ttyCOMn) may not exist yet when Docker starts it.
MODBUS_PORT=""
DEVICES=""
IFS=',' read -r -a port_list <<< "$PORTS"
for port in "${port_list[@]}"; do
    port=$(echo "$port" | tr -d ' ')
    if [ "$ROBUSTOS" = 1 ]; then
        robustos_port "$port"
    else
        name=$port
        [ -e "$name" ] || die "$name doesn't exist"
    fi
    real=$(readlink -f "$name")
    MODBUS_PORT="${MODBUS_PORT:+$MODBUS_PORT,}$name"
    DEVICES="$DEVICES      - $real:$name"$'\n'
done
echo "Modbus ports: $MODBUS_PORT"
echo "Blynk template: ${BLYNK_TEMPLATE_ID:-picked in the app when pairing}"

# --- Bluetooth (pairing) --------------------------------------------------
if [ "$ROBUSTOS" = 1 ]; then robustos_bluetooth; fi
if [ ! -e /sys/class/bluetooth/hci0 ]; then
    echo "Warning: no Bluetooth controller (hci0). Pairing from the Blynk app needs it -"
    if [ "$ROBUSTOS" = 1 ]; then
        echo "check Bluetooth is on in the RobustOS web UI, then run this again."
    fi
fi

mkdir -p "$INSTALL_DIR/data"
cd "$INSTALL_DIR"

# --- Platform status for gateway health -----------------------------------
EXTRA_VOLUMES=""
if [ "$ROBUSTOS" = 1 ]; then robustos_status_timer; fi

# --- Compose file ---------------------------------------------------------
if [ -f docker-compose.yml ]; then cp docker-compose.yml docker-compose.yml.bak; fi
{
cat <<EOF
# Written by install.sh - run it again to change settings
name: modbus-gateway

services:
  modbus-gateway:
    image: $IMAGE
    restart: unless-stopped
    # Stable BLE name suffix across container recreates
    uts: host
    # Host networking: the Gateway IP datastream needs it, and the gateway
    # then works however the host routes (RobustOS's link manager doesn't
    # route replies back to Docker's bridge networks without a fix)
    network_mode: host
    logging:
      driver: json-file
      options:
        max-size: "1m"
        max-file: "3"
    environment:
      - MODBUS_PORT=$MODBUS_PORT
      - GATEWAY_HEALTH_SECONDS=$HEALTH_SECONDS
EOF
if [ -n "$BLYNK_TEMPLATE_ID" ]; then echo "      - BLYNK_TEMPLATE_ID=$BLYNK_TEMPLATE_ID"; fi
echo "    devices:"
printf '%s' "$DEVICES"
cat <<EOF
    volumes:
      - ./data:/data
      - /var/run/dbus:/var/run/dbus
      - /etc/os-release:/host/etc/os-release:ro
EOF
printf '%s' "$EXTRA_VOLUMES"
} > docker-compose.yml

# --- Image and start ------------------------------------------------------
case "$IMAGE_FROM" in
file)
    say "Loading the image from $IMAGE_TAR"
    docker load -i "$IMAGE_TAR"
    ;;
release)
    case "$(uname -m)" in
        aarch64|arm64) arch=arm64 ;;
        x86_64|amd64) arch=amd64 ;;
        armv7l|armhf) arch=armv7 ;;   # 32-bit ARM, e.g. the Robustel EG5100
        *) die "no gateway image for $(uname -m) - set IMAGE_TAR or IMAGE" ;;
    esac
    if [ -n "$RELEASE" ]; then url="$RELEASES_URL/download/$RELEASE"; else url="$RELEASES_URL/latest/download"; fi
    url="$url/modbus-gateway-$arch.tar.gz"
    say "Downloading the gateway image (${RELEASE:-latest release}, $arch)"
    tmp=$(mktemp /tmp/modbus-gateway.XXXXXX)
    trap 'rm -f "$tmp"' EXIT
    curl -fL --retry 3 -o "$tmp" "$url" || die "couldn't download $url"
    docker load -i "$tmp"
    rm -f "$tmp"
    ;;
registry)
    say "Pulling $IMAGE"
    docker pull "$IMAGE"
    ;;
esac
say "Starting the gateway"
docker compose up -d

if [ -s data/credentials.env ]; then
    say "Done. Already paired - it's connecting with its saved token."
else
    if [ -n "$BLYNK_TEMPLATE_ID" ]; then
        say "Done. Now pair it: Blynk app -> Add device -> pick the gateway."
    else
        say "Done. Now pair it: Blynk app -> Add device -> pick the gateway and its template."
    fi
fi
echo "Logs: cd $INSTALL_DIR && docker compose logs -f"
