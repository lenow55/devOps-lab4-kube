#!/usr/bin/env bash
# ==============================================================================
# ЭТАП 1 (Все 5 машин): Hostname, проверка интерфейса/IPv4, отключение IPv6,
# заполнение /etc/hosts, отключение UFW и установка базовых пакетов
# (автоматически из assets/apt-repo/, если кэш присутствует).
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[[ -f "${SCRIPT_DIR}/00-cluster.env" ]] && source "${SCRIPT_DIR}/00-cluster.env"
source "${SCRIPT_DIR}/00-lib.sh"

NODE_HOSTNAME=""
IFACE="${CLUSTER_IFACE:-}"
EXPECTED_IP=""
RESET_MACHINE_ID=false

usage() {
  cat <<EOF
Использование:
  sudo $0 --hostname <имя-узла> [--iface <интерфейс>] [--ip <статический-IPv4>] [--reset-machine-id] [--assets-dir <путь>] [--offline|--online]

Параметры:
  -n, --hostname NAME      Имя хоста (например: k8s-master-1, k8s-worker-1) [обязательно]
  -i, --iface IFACE        Кластерный интерфейс (по умолчанию: ${CLUSTER_IFACE:-не задан})
  -a, --ip IPv4            Ожидаемый статический IPv4 на интерфейсе (для строгой проверки)
      --reset-machine-id   Сбросить machine-id (выполнять на клонированных ВМ VirtualBox)
      --assets-dir DIR     Путь к папке assets/ (по умолчанию: ${ASSETS_DIR})
      --offline            Только локальный кэш assets/ (ошибка, если кэша нет)
      --online             Игнорировать кэш, ставить из интернета
  -h, --help               Показать справку
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
  -n | --hostname)
    NODE_HOSTNAME="$2"
    shift 2
    ;;
  -i | --iface)
    IFACE="$2"
    shift 2
    ;;
  -a | --ip)
    EXPECTED_IP="$2"
    shift 2
    ;;
  --reset-machine-id)
    RESET_MACHINE_ID=true
    shift
    ;;
  --assets-dir)
    ASSETS_DIR="$2"
    shift 2
    ;;
  --offline)
    CACHE_MODE="offline"
    shift
    ;;
  --online)
    CACHE_MODE="online"
    shift
    ;;
  -h | --help)
    usage
    exit 0
    ;;
  *)
    echo "[ОШИБКА] Неизвестный параметр: $1" >&2
    usage
    exit 1
    ;;
  esac
done

if [[ "${EUID}" -ne 0 ]]; then
  echo "[ОШИБКА] Запустите скрипт с правами root (через sudo)." >&2
  exit 1
fi

if [[ -z "${NODE_HOSTNAME}" || -z "${IFACE}" ]]; then
  echo "[ОШИБКА] Необходимо указать --hostname и кластерный интерфейс (--iface или CLUSTER_IFACE)." >&2
  usage
  exit 1
fi

if ! ip link show dev "${IFACE}" >/dev/null 2>&1; then
  echo "[ОШИБКА] Сетевой интерфейс '${IFACE}' не найден. Доступные интерфейсы:" >&2
  ip -br link >&2
  exit 1
fi

CURRENT_IP="$(ip -4 -o addr show dev "${IFACE}" | awk '{print $4}' | cut -d/ -f1 | head -n1 || true)"
if [[ -z "${CURRENT_IP}" ]]; then
  echo "[ОШИБКА] На интерфейсе '${IFACE}' не назначен IPv4-адрес. Настройте статический IPv4 в NetworkManager." >&2
  exit 1
fi

if [[ -n "${EXPECTED_IP}" && "${CURRENT_IP}" != "${EXPECTED_IP}" ]]; then
  echo "[ОШИБКА] На интерфейсе '${IFACE}' найден IP ${CURRENT_IP}, но ожидался ${EXPECTED_IP}." >&2
  exit 1
fi

echo "=== [1/5] Проверка machine-id и задание hostname: ${NODE_HOSTNAME} ==="
if [[ "${RESET_MACHINE_ID}" == true ]]; then
  rm -f /etc/machine-id /var/lib/dbus/machine-id
  dbus-uuidgen --ensure=/etc/machine-id
  dbus-uuidgen --ensure
  echo "[OK] machine-id перегенерирован: $(cat /etc/machine-id)"
fi
hostnamectl set-hostname "${NODE_HOSTNAME}"

echo "=== [2/5] Полное отключение IPv6 на уровне ядра ==="
cat <<EOF >/etc/sysctl.d/99-disable-ipv6.conf
net.ipv6.conf.all.disable_ipv6 = 1
net.ipv6.conf.default.disable_ipv6 = 1
net.ipv6.conf.lo.disable_ipv6 = 1
EOF
sysctl --system >/dev/null

if command -v nmcli >/dev/null 2>&1; then
  while IFS= read -r conn; do
    [[ -n "${conn}" ]] && nmcli connection modify "${conn}" ipv6.method disabled 2>/dev/null || true
  done < <(nmcli -t -f NAME connection show)
fi

echo "=== [3/5] Отключение UFW (для VRRP, Flannel VXLAN, MetalLB и портов K8s) ==="
if command -v ufw >/dev/null 2>&1; then
  ufw disable || true
fi

echo "=== [4/5] Обновление /etc/hosts (идемпотентно, без IPv6 и 127.0.1.1) ==="
[[ ! -f /etc/hosts.orig ]] && cp /etc/hosts /etc/hosts.orig

sed -i -E \
  -e '/^# >>> K8S-LAB-START/,/^# <<< K8S-LAB-END/d' \
  -e 's/^([[:space:]]*(::1|fe00::|ff00::|ff02::|127\.0\.1\.1))/# \1/' \
  /etc/hosts

cat <<EOF >>/etc/hosts
# >>> K8S-LAB-START
${API_VIP} ${API_DNS}
${MASTER1_IP} ${MASTER1_NAME}
${MASTER2_IP} ${MASTER2_NAME}
${MASTER3_IP} ${MASTER3_NAME}
${WORKER1_IP} ${WORKER1_NAME}
${WORKER2_IP} ${WORKER2_NAME}
${LB_VIP} ${TEST_APP_DNS}
# <<< K8S-LAB-END
EOF

echo "=== [5/5] Установка базовых пакетов ==="
BASE_PKGS=(openssh-server curl gnupg2 ca-certificates apt-transport-https neovim)
if should_use_local_apt; then
  echo "[КЭШ] Установка из локального APT-репозитория: ${ASSETS_DIR}/apt-repo"
  apt_install_from_local_repo "${BASE_PKGS[@]}"
else
  echo "[ОНЛАЙН] Установка из стандартных репозиториев Ubuntu"
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  apt-get install -y -qq "${BASE_PKGS[@]}"
fi

echo ""
echo "=============================================================================="
echo "[ГОТОВО] Этап 1 завершён на узле $(hostname) (${IFACE} -> ${CURRENT_IP})"
echo "Контрольная проверка для преподавателя:"
echo "  1) ip -br a show dev ${IFACE}   # должен быть только IPv4, без inet6"
echo "  2) ping -4 -c 2 ${MASTER1_NAME} # проверка связи между узлами"
echo "=============================================================================="
