#!/usr/bin/env bash
# ==============================================================================
# ЭТАП 5 (Только 3 мастера): Установка и настройка Keepalived (VRRP unicast)
# с явным указанием кластерного интерфейса и плавающего IPv4 VIP.
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[[ -f "${SCRIPT_DIR}/00-cluster.env" ]] && source "${SCRIPT_DIR}/00-cluster.env"
source "${SCRIPT_DIR}/00-lib.sh"

ROLE=""
PRIORITY=""
IFACE="${CLUSTER_IFACE:-}"
LOCAL_IP=""
VIP="${API_VIP:-}"
VIP_CIDR="${API_VIP_CIDR:-24}"
PEERS_CSV=""
ROUTER_ID="${VRRP_ROUTER_ID:-51}"
AUTH_PASS="${VRRP_AUTH_PASS:-K8sLab51}"

usage() {
  cat <<EOF
Использование:
  sudo $0 --role <MASTER|BACKUP> --priority <101|100|99> [--iface <enp0s3>] [--ip <IP-мастера>] [--vip <VIP>] [--peers <IP1,IP2>] [--assets-dir <путь>] [--offline|--online]

Пример для 3 мастеров:
  master-1: sudo $0 --role MASTER --priority 101 --iface enp0s3 --ip 192.168.60.11
  master-2: sudo $0 --role BACKUP --priority 100 --iface enp0s3 --ip 192.168.60.12
  master-3: sudo $0 --role BACKUP --priority 99  --iface enp0s3 --ip 192.168.60.13

Параметры:
  -r, --role ROLE        Роль VRRP: MASTER или BACKUP [обязательно]
  -p, --priority NUM     Приоритет (101 для master-1, 100 для master-2, 99 для master-3) [обязательно]
  -i, --iface IFACE      Кластерный интерфейс (по умолчанию: ${CLUSTER_IFACE:-не задан})
  -a, --ip IPv4          Локальный IPv4 этого мастера (если не задан, берётся с --iface)
      --vip IPv4         Плавающий VIP (по умолчанию: ${API_VIP:-не задан})
      --vip-cidr NUM     Маска VIP (по умолчанию: ${API_VIP_CIDR:-24})
      --peers IP1,IP2    IP двух других мастеров через запятую (автовычисляется из 00-cluster.env)
      --router-id NUM    virtual_router_id (по умолчанию: ${VRRP_ROUTER_ID:-51})
      --auth-pass PASS   Пароль VRRP до 8 символов (по умолчанию: ${VRRP_AUTH_PASS:-K8sLab51})
      --assets-dir DIR   Путь к папке assets/ (по умолчанию: ${ASSETS_DIR})
      --offline          Только локальный кэш assets/
      --online           Игнорировать кэш
  -h, --help             Показать справку
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -r|--role) ROLE="${2^^}"; shift 2 ;;
    -p|--priority) PRIORITY="$2"; shift 2 ;;
    -i|--iface) IFACE="$2"; shift 2 ;;
    -a|--ip) LOCAL_IP="$2"; shift 2 ;;
    --vip) VIP="$2"; shift 2 ;;
    --vip-cidr) VIP_CIDR="$2"; shift 2 ;;
    --peers) PEERS_CSV="$2"; shift 2 ;;
    --router-id) ROUTER_ID="$2"; shift 2 ;;
    --auth-pass) AUTH_PASS="$2"; shift 2 ;;
    --assets-dir) ASSETS_DIR="$2"; shift 2 ;;
    --offline) CACHE_MODE="offline"; shift ;;
    --online) CACHE_MODE="online"; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "[ОШИБКА] Неизвестный параметр: $1" >&2; usage; exit 1 ;;
  esac
done

if [[ "${EUID}" -ne 0 ]]; then
  echo "[ОШИБКА] Запустите скрипт с правами root (через sudo)." >&2
  exit 1
fi

if [[ "${ROLE}" != "MASTER" && "${ROLE}" != "BACKUP" ]]; then
  echo "[ОШИБКА] --role должен быть MASTER или BACKUP." >&2
  usage
  exit 1
fi

if ! [[ "${PRIORITY}" =~ ^[0-9]+$ ]] || (( PRIORITY < 21 || PRIORITY > 254 )); then
  echo "[ОШИБКА] --priority должен быть числом от 21 до 254 (рекомендуется 101 / 100 / 99)." >&2
  exit 1
fi

if [[ -z "${IFACE}" || -z "${VIP}" ]]; then
  echo "[ОШИБКА] Укажите --iface и --vip (или заполните 00-cluster.env)." >&2
  exit 1
fi

if ! ip link show dev "${IFACE}" >/dev/null 2>&1; then
  echo "[ОШИБКА] Интерфейс '${IFACE}' не найден." >&2
  exit 1
fi

DETECTED_IP="$(ip -4 -o addr show dev "${IFACE}" | awk '{print $4}' | cut -d/ -f1 | grep -vx "${VIP}" | head -n1 || true)"
if [[ -z "${LOCAL_IP}" ]]; then
  LOCAL_IP="${DETECTED_IP}"
fi

if [[ -z "${LOCAL_IP}" ]] || ! ip -4 -o addr show dev "${IFACE}" | awk '{print $4}' | cut -d/ -f1 | grep -qx "${LOCAL_IP}"; then
  echo "[ОШИБКА] Локальный IP '${LOCAL_IP}' не найден на интерфейсе '${IFACE}'." >&2
  exit 1
fi

PEERS=()
if [[ -n "${PEERS_CSV}" ]]; then
  IFS=',' read -r -a PEERS <<< "${PEERS_CSV}"
else
  for candidate in "${MASTER1_IP:-}" "${MASTER2_IP:-}" "${MASTER3_IP:-}"; do
    if [[ -n "${candidate}" && "${candidate}" != "${LOCAL_IP}" ]]; then
      PEERS+=("${candidate}")
    fi
  done
fi

if [[ "${#PEERS[@]}" -lt 2 ]]; then
  echo "[ОШИБКА] Не удалось определить 2 unicast_peer. Укажите их явно через --peers IP1,IP2." >&2
  exit 1
fi

echo "=== [1/3] Установка Keepalived ==="
if should_use_local_apt; then
  echo "[КЭШ] Установка keepalived из ${ASSETS_DIR}/apt-repo"
  apt_install_from_local_repo keepalived
else
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  apt-get install -y -qq keepalived
fi

echo "=== [2/3] Создание скрипта проверки kube-apiserver ==="
cat <<'EOF' > /etc/keepalived/check_apiserver.sh
#!/bin/sh
curl -sk --max-time 2 https://127.0.0.1:6443/livez | grep -q "^ok$"
EOF
chmod 755 /etc/keepalived/check_apiserver.sh

echo "=== [3/3] Генерация /etc/keepalived/keepalived.conf (unicast на ${IFACE}) ==="
PEER_BLOCK=""
for p in "${PEERS[@]}"; do
  PEER_BLOCK+="        ${p}"$'\n'
done

cat <<EOF > /etc/keepalived/keepalived.conf
global_defs {
    enable_script_security
    script_user root
}

vrrp_script check_apiserver {
    script "/etc/keepalived/check_apiserver.sh"
    interval 3
    weight -20
    fall 2
    rise 2
}

vrrp_instance VI_K8S {
    state ${ROLE}
    interface ${IFACE}
    virtual_router_id ${ROUTER_ID}
    priority ${PRIORITY}
    advert_int 1
    unicast_src_ip ${LOCAL_IP}
    unicast_peer {
${PEER_BLOCK}    }
    authentication {
        auth_type PASS
        auth_pass ${AUTH_PASS}
    }
    virtual_ipaddress {
        ${VIP}/${VIP_CIDR} dev ${IFACE}
    }
    track_script {
        check_apiserver
    }
}
EOF

systemctl enable --now keepalived
systemctl restart keepalived
sleep 2

echo ""
echo "=============================================================================="
echo "[ГОТОВО] Этап 5 (Keepalived) завершён на мастере $(hostname)"
echo "  Роль/Приоритет : ${ROLE} / ${PRIORITY}"
echo "  Интерфейс/IP   : ${IFACE} / ${LOCAL_IP}"
echo "  Unicast peers  : ${PEERS[*]}"
echo "  Плавающий VIP  : ${VIP}/${VIP_CIDR}"
echo "Контрольная проверка:"
echo "  1) ip -br a show dev ${IFACE}    # на master-1 должен появиться VIP ${VIP}"
echo "  2) ping -4 -c 2 ${API_DNS:-$VIP} # проверьте со всех 5 машин"
echo "=============================================================================="
