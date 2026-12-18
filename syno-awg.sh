#!/bin/bash
set -e

[ "$EUID" -ne 0 ] && echo "Запустите через sudo!" && exit 1

DEFAULT_BASE=$(ls -d /volume*/docker 2>/dev/null | head -n 1)
DEFAULT_BASE=${DEFAULT_BASE:-/volume1/docker}
DEFAULT_DIR="${DEFAULT_BASE}/amneziawg"
DEFAULT_IF=$(ip -4 route show default | awk '/default/ {print $5; exit}')
DEFAULT_SRC=$(ip -4 addr show "$DEFAULT_IF" 2>/dev/null | awk '/inet / {print $2}' | cut -d/ -f1 | head -n 1)

echo "=== Установка AmneziaWG на Synology NAS ==="
read -rp "Каталог установки [${DEFAULT_DIR}]: " AWG_DIR
AWG_DIR=${AWG_DIR:-$DEFAULT_DIR}

read -rp "Локальный интерфейс NAS [${DEFAULT_IF}]: " LAN_IF
LAN_IF=${LAN_IF:-$DEFAULT_IF}

read -rp "Локальный IP NAS [${DEFAULT_SRC}]: " LAN_SRC
LAN_SRC=${LAN_SRC:-$DEFAULT_SRC}

read -rp "Доп. подсеть за NAS (напр. 192.168.0.0/20, Enter - пропустить): " EXTRA_NET
EXTRA_GW=""
if [ -n "$EXTRA_NET" ]; then
    read -rp "Шлюз для ${EXTRA_NET} (напр. 192.168.1.4): " EXTRA_GW
fi

mkdir -p "$AWG_DIR/config"
TMP_CONF="/tmp/awg_raw_$$.conf"

read -rp "Путь к .conf с VPS (или Enter, чтобы вставить текст конфига): " CONF_PATH
if [ -n "$CONF_PATH" ]; then
    [ ! -f "$CONF_PATH" ] && echo "Файл не найден: $CONF_PATH" && exit 1
    tr -d '\r' < "$CONF_PATH" > "$TMP_CONF"
else
    echo "Вставьте содержимое .conf и нажмите Enter, затем Ctrl+D:"
    tr -d '\r' > "$TMP_CONF"
fi

if ! grep -qi '^\[Interface\]' "$TMP_CONF" || ! grep -qi '^\[Peer\]' "$TMP_CONF"; then
    rm -f "$TMP_CONF"
    echo "Ошибка: некорректный конфиг AmneziaWG."
    exit 1
fi

awk '
{
    low = tolower($0)
    if (low ~ /^[[:space:]]*(dns|mtu|table)[[:space:]]*=/) next
    print $0
    if (low ~ /^[[:space:]]*\[interface\][[:space:]]*$/) {
        print "MTU = 1280"
        print "Table = off"
    }
}
' "$TMP_CONF" > "$AWG_DIR/config/awg0.conf"
rm -f "$TMP_CONF"
chmod 600 "$AWG_DIR/config/awg0.conf"

cat <<'EOF' > "$AWG_DIR/Dockerfile"
FROM golang:alpine AS builder
RUN apk add --no-cache git make build-base linux-headers
WORKDIR /src
RUN git clone --depth 1 https://github.com/amnezia-vpn/amneziawg-go.git && \
    cd amneziawg-go && make && cp amneziawg-go /usr/local/bin/
RUN git clone --depth 1 https://github.com/amnezia-vpn/amneziawg-tools.git && \
    cd amneziawg-tools/src && make && \
    make WITH_WGQUICK=yes WITH_SYSTEMDUNITS=no WITH_BASHCOMPLETION=no PREFIX=/usr/local install

FROM alpine:latest
RUN apk add --no-cache bash iproute2 iptables ip6tables
COPY --from=builder /usr/local/bin/ /usr/local/bin/
COPY entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh
ENTRYPOINT ["/entrypoint.sh"]
EOF

cat <<'EOF' > "$AWG_DIR/entrypoint.sh"
#!/bin/bash
set -e

cleanup() {
    awg-quick down /etc/amnezia/amneziawg/awg0.conf 2>/dev/null || true
    exit 0
}
trap cleanup TERM INT

ip link del awg0 2>/dev/null || true
awg-quick up /etc/amnezia/amneziawg/awg0.conf

while ip link show awg0 >/dev/null 2>&1; do
    sleep 10 &
    wait $!
done
EOF
chmod +x "$AWG_DIR/entrypoint.sh"

cat <<'EOF' > "$AWG_DIR/docker-compose.yml"
services:
  amneziawg:
    build: .
    image: amneziawg-syno:local
    container_name: amneziawg
    network_mode: host
    restart: unless-stopped
    cap_add:
      - NET_ADMIN
      - SYS_MODULE
    devices:
      - /dev/net/tun:/dev/net/tun
    volumes:
      - ./config:/etc/amnezia/amneziawg:ro
    environment:
      - WG_QUICK_USERSPACE_IMPLEMENTATION=amneziawg-go
EOF

BOOT_SCRIPT="$AWG_DIR/awg-boot.sh"
cat <<EOF > "$BOOT_SCRIPT"
#!/bin/sh
LAN_IF="$LAN_IF"
LAN_SRC="$LAN_SRC"
EXTRA_NET="$EXTRA_NET"
EXTRA_GW="$EXTRA_GW"
EOF

cat <<'EOF' >> "$BOOT_SCRIPT"
mkdir -p /dev/net
[ ! -c /dev/net/tun ] && mknod /dev/net/tun c 10 200
modprobe tun 2>/dev/null

if [ "$1" != "now" ]; then
    sleep 30
fi

d=0
while [ "$d" -lt 15 ]; do
    docker info >/dev/null 2>&1 && break
    d=$((d + 1))
    sleep 2
done
docker start amneziawg 2>/dev/null || true

i=0
while [ "$i" -lt 30 ]; do
    ip -4 addr show awg0 2>/dev/null | grep -q 'inet ' && break
    i=$((i + 1))
    sleep 2
done

sysctl -w net.ipv4.ip_forward=1 >/dev/null
sysctl -w net.ipv4.conf.all.rp_filter=0 >/dev/null
[ -n "$LAN_IF" ] && sysctl -w "net.ipv4.conf.${LAN_IF}.rp_filter=0" >/dev/null 2>&1
sysctl -w net.ipv4.conf.awg0.rp_filter=0 >/dev/null 2>&1
sysctl -w net.ipv4.conf.all.accept_redirects=0 >/dev/null
[ -n "$LAN_IF" ] && sysctl -w "net.ipv4.conf.${LAN_IF}.accept_redirects=0" >/dev/null 2>&1

AWG_IP=$(ip -4 addr show awg0 2>/dev/null | awk '/inet / {print $2}' | cut -d/ -f1 | head -n 1)
AWG_SUBNET=$(ip -4 route show dev awg0 proto kernel scope link 2>/dev/null | awk '{print $1; exit}')
if [ -z "$AWG_SUBNET" ] && [ -n "$AWG_IP" ]; then
    AWG_SUBNET="${AWG_IP%.*}.0/24"
fi

for tbl in main static-table "${LAN_IF}-table"; do
    if [ -n "$EXTRA_NET" ] && [ -n "$EXTRA_GW" ] && [ -n "$LAN_IF" ]; then
        if [ -n "$LAN_SRC" ]; then
            ip route replace "$EXTRA_NET" via "$EXTRA_GW" dev "$LAN_IF" src "$LAN_SRC" table "$tbl" 2>/dev/null
        else
            ip route replace "$EXTRA_NET" via "$EXTRA_GW" dev "$LAN_IF" table "$tbl" 2>/dev/null
        fi
    fi
    if [ -n "$AWG_IP" ] && [ -n "$AWG_SUBNET" ]; then
        ip route replace "$AWG_SUBNET" dev awg0 scope link src "$AWG_IP" table "$tbl" 2>/dev/null
    fi
done

if [ -n "$AWG_IP" ] && [ -n "$AWG_SUBNET" ]; then
    ip route replace "$AWG_SUBNET" dev awg0 scope link src "$AWG_IP" table 200
    ip route replace default dev awg0 table 200
    ip rule del to "$AWG_SUBNET" table 200 2>/dev/null || true
    ip rule del from "$AWG_IP/32" table 200 2>/dev/null || true
    ip rule add to "$AWG_SUBNET" table 200 priority 90
    ip rule add from "$AWG_IP/32" table 200 priority 100
fi
ip route flush cache 2>/dev/null || true

for chain in DOCKER-USER DEFAULT_FORWARD FORWARD; do
    iptables -C "$chain" -i awg0 -j ACCEPT 2>/dev/null || iptables -I "$chain" 1 -i awg0 -j ACCEPT 2>/dev/null
    iptables -C "$chain" -o awg0 -j ACCEPT 2>/dev/null || iptables -I "$chain" 1 -o awg0 -j ACCEPT 2>/dev/null
done

if [ -n "$LAN_IF" ]; then
    iptables -t nat -C POSTROUTING -o "$LAN_IF" -j MASQUERADE 2>/dev/null || iptables -t nat -I POSTROUTING 1 -o "$LAN_IF" -j MASQUERADE
fi
EOF
chmod +x "$BOOT_SCRIPT"

cat <<EOF > /usr/local/etc/rc.d/S99awg-syno.sh
#!/bin/sh
case "\$1" in
    start)
        "$BOOT_SCRIPT" boot >/var/log/awg-syno.log 2>&1 &
        ;;
esac
exit 0
EOF
chmod 755 /usr/local/etc/rc.d/S99awg-syno.sh

mkdir -p /dev/net
[ ! -c /dev/net/tun ] && mknod /dev/net/tun c 10 200
modprobe tun 2>/dev/null

docker rm -f amneziawg 2>/dev/null || true
if docker compose version >/dev/null 2>&1; then
    (cd "$AWG_DIR" && docker compose up -d --build)
else
    (cd "$AWG_DIR" && docker-compose up -d --build)
fi

"$BOOT_SCRIPT" now

echo ""
echo "=== Готово ==="
ip -br addr show awg0 2>/dev/null || true
ip rule show | grep 200 || true
docker exec amneziawg awg show 2>/dev/null || true
echo ""
echo "Автозапуск добавлен в /usr/local/etc/rc.d/S99awg-syno.sh"
echo "Дополнительно (для надежности при обновлении DSM) можно добавить в Планировщик задач (Загрузка, root):"
echo "  ${BOOT_SCRIPT} boot"
echo "Автозапуск добавлен в /usr/local/etc/rc.d/S99awg-syno.sh"
echo "Дополнительно (для надежности при обновлении DSM) можно добавить в Планировщик задач (Загрузка, root):"
echo "  ${BOOT_SCRIPT} boot"
