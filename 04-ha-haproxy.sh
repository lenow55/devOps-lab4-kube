#!/usr/bin/env bash
# ==============================================================================
# ЭТАП 4 (Только 3 мастера): Установка и настройка HAProxy для балансировки
# kube-apiserver на общем IPv4 VIP (<API_VIP>:8443 -> 3 мастера :6443).
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[[ -f "${SCRIPT_DIR}/00-cluster.env" ]] && source "${SCRIPT_DIR}/00-cluster.env"
source "${SCRIPT_DIR}/00-lib.sh"

VIP="${API_VIP:-}"
PORT="${API_PORT:-8443}"
M1_IP="${MASTER1_IP:-}"
M2_IP="${MASTER2_IP:-}"
M3_IP="${MASTER3_IP:-}"
M1_NAME="${MASTER1_NAME:-k8s-master-1}"
M2_NAME="${MASTER2_NAME:-k8s-master-2}"
M3_NAME="${MASTER3_NAME:-k8s-master-3}"

usage() {
  cat <<EOF
Использование:
  sudo $0 [--vip <API_VIP>] [--port <8443>] [--m1 <IP>] [--m2 <IP>] [--m3 <IP>] [--assets-dir <путь>] [--offline|--online]

Параметры (по умолчанию берутся из 00-cluster.env):
  --vip IPv4         Виртуальный IPv4 Control Plane (по умолчанию: ${API_VIP:-не задан})
  --port PORT        Порт фронтенда HAProxy (по умолчанию: ${API_PORT:-8443})
  --m1 IPv4          IPv4 первого мастера (по умолчанию: ${MASTER1_IP:-не задан})
  --m2 IPv4          IPv4 второго мастера (по умолчанию: ${MASTER2_IP:-не задан})
  --m3 IPv4          IPv4 третьего мастера (по умолчанию: ${MASTER3_IP:-не задан})
  --assets-dir DIR   Путь к папке assets/ (по умолчанию: ${ASSETS_DIR})
  --offline          Только локальный кэш assets/
  --online           Игнорировать кэш
  -h, --help         Показать справку
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --vip) VIP="$2"; shift 2 ;;
    --port) PORT="$2"; shift 2 ;;
    --m1) M1_IP="$2"; shift 2 ;;
    --m2) M2_IP="$2"; shift 2 ;;
    --m3) M3_IP="$2"; shift 2 ;;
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

if [[ -z "${VIP}" || -z "${M1_IP}" || -z "${M2_IP}" || -z "${M3_IP}" ]]; then
  echo "[ОШИБКА] Задайте --vip, --m1, --m2, --m3 (или заполните 00-cluster.env)." >&2
  exit 1
fi

echo "=== [1/3] Установка HAProxy и включение ip_nonlocal_bind ==="
if should_use_local_apt; then
  echo "[КЭШ] Установка haproxy из ${ASSETS_DIR}/apt-repo"
  apt_install_from_local_repo haproxy
else
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  apt-get install -y -qq haproxy
fi

echo "net.ipv4.ip_nonlocal_bind = 1" > /etc/sysctl.d/99-haproxy.conf
sysctl --system >/dev/null

echo "=== [2/3] Формирование конфигурации /etc/haproxy/haproxy.cfg ==="
[[ ! -f /etc/haproxy/haproxy.cfg.orig ]] && cp /etc/haproxy/haproxy.cfg /etc/haproxy/haproxy.cfg.orig
sed -i '/^# >>> K8S-LAB-HAPROXY-START/,/^# <<< K8S-LAB-HAPROXY-END/d' /etc/haproxy/haproxy.cfg

cat <<EOF >> /etc/haproxy/haproxy.cfg
# >>> K8S-LAB-HAPROXY-START
frontend kubernetes-frontend
    bind ${VIP}:${PORT}
    mode tcp
    option tcplog
    default_backend kubernetes-backend

backend kubernetes-backend
    mode tcp
    option tcp-check
    balance roundrobin
    server ${M1_NAME} ${M1_IP}:6443 check fall 3 rise 2
    server ${M2_NAME} ${M2_IP}:6443 check fall 3 rise 2
    server ${M3_NAME} ${M3_IP}:6443 check fall 3 rise 2
# <<< K8S-LAB-HAPROXY-END
EOF

echo "=== [3/3] Проверка синтаксиса и запуск HAProxy ==="
haproxy -c -f /etc/haproxy/haproxy.cfg
systemctl enable --now haproxy
systemctl restart haproxy

echo ""
echo "=============================================================================="
echo "[ГОТОВО] Этап 4 (HAProxy) завершён на мастере $(hostname)"
echo "  Frontend: ${VIP}:${PORT} -> ${M1_IP}, ${M2_IP}, ${M3_IP} (:6443)"
echo "Контрольная проверка:"
echo "  ss -tlnp | grep ${PORT} && systemctl is-active haproxy"
echo "=============================================================================="
