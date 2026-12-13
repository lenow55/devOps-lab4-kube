#!/usr/bin/env bash
# ==============================================================================
# ЭТАП 2 (Все 5 машин): Отключение Swap, модули ядра, sysctl (IPv4),
# установка containerd (SystemdCgroup = true) и импорт образов из assets/images/.
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[[ -f "${SCRIPT_DIR}/00-cluster.env" ]] && source "${SCRIPT_DIR}/00-cluster.env"
source "${SCRIPT_DIR}/00-lib.sh"

SKIP_IMAGES=false

usage() {
  cat <<EOF
Использование:
  sudo $0 [--assets-dir <путь>] [--offline|--online] [--skip-images]

Параметры:
  --assets-dir DIR   Путь к папке assets/ (по умолчанию: ${ASSETS_DIR})
  --offline          Только локальный кэш assets/ (включая импорт образов)
  --online           Игнорировать кэш, ставить containerd из интернета
  --skip-images      Не импортировать assets/images/k8s-all-images.tar на этом шаге
  -h, --help         Показать справку
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --assets-dir) ASSETS_DIR="$2"; shift 2 ;;
    --offline) CACHE_MODE="offline"; shift ;;
    --online) CACHE_MODE="online"; shift ;;
    --skip-images) SKIP_IMAGES=true; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "[ОШИБКА] Неизвестный параметр: $1" >&2; usage; exit 1 ;;
  esac
done

if [[ "${EUID}" -ne 0 ]]; then
  echo "[ОШИБКА] Запустите скрипт с правами root (через sudo)." >&2
  exit 1
fi

echo "=== [1/5] Отключение Swap ==="
swapoff -a
sed -i -E '/^[[:space:]]*[^#].*[[:space:]]swap[[:space:]]/ s/^/#/' /etc/fstab

echo "=== [2/5] Загрузка модулей ядра (overlay, br_netfilter) и настройка sysctl ==="
cat <<EOF > /etc/modules-load.d/k8s.conf
overlay
br_netfilter
EOF

modprobe overlay
modprobe br_netfilter

cat <<EOF > /etc/sysctl.d/99-kubernetes-cri.conf
net.bridge.bridge-nf-call-iptables = 1
net.ipv4.ip_forward = 1
EOF

sysctl --system >/dev/null

echo "=== [3/5] Установка containerd.io ==="
if should_use_local_apt; then
  echo "[КЭШ] Установка containerd.io из ${ASSETS_DIR}/apt-repo"
  apt_install_from_local_repo containerd.io
else
  echo "[ОНЛАЙН] Подключение репозитория Docker и установка containerd.io"
  export DEBIAN_FRONTEND=noninteractive
  install -m 0755 -d /etc/apt/keyrings
  fetch_url "https://download.docker.com/linux/ubuntu/gpg" \
    | gpg --batch --yes --dearmor -o /etc/apt/keyrings/docker.gpg
  chmod a+r /etc/apt/keyrings/docker.gpg

  CODENAME="$(. /etc/os-release && echo "${VERSION_CODENAME}")"
  ARCH="$(dpkg --print-architecture)"
  echo "deb [arch=${ARCH} signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/ubuntu ${CODENAME} stable" \
    > /etc/apt/sources.list.d/docker.list

  apt-get update -qq
  apt-get install -y -qq containerd.io
fi

echo "=== [4/5] Настройка containerd (SystemdCgroup = true) и запуск службы ==="
mkdir -p /etc/containerd
containerd config default > /etc/containerd/config.toml
sed -i 's/SystemdCgroup = false/SystemdCgroup = true/g' /etc/containerd/config.toml

systemctl enable --now containerd
systemctl restart containerd

if ! systemctl is-active --quiet containerd; then
  echo "[ОШИБКА] Служба containerd не запустилась." >&2
  systemctl status containerd --no-pager >&2
  exit 1
fi

echo "=== [5/5] Предзагрузка контейнерных образов из локального кэша ==="
if [[ "${SKIP_IMAGES}" == true || "${CACHE_MODE}" == "online" ]]; then
  echo "[ПРОПУСК] Импорт локальных образов отключён."
elif has_local_images; then
  echo "[КЭШ] Импорт ${ASSETS_DIR}/images/k8s-all-images.tar в namespace k8s.io..."
  ctr -n k8s.io images import "${ASSETS_DIR}/images/k8s-all-images.tar" >/dev/null
  IMG_COUNT="$(ctr -n k8s.io images ls -q | grep -vc '@sha256:' || true)"
  echo "[OK] Образы загружены в containerd (тегов в k8s.io: ${IMG_COUNT})."
elif [[ "${CACHE_MODE}" == "offline" ]]; then
  echo "[ОШИБКА] Режим --offline, но архив образов не найден: ${ASSETS_DIR}/images/k8s-all-images.tar" >&2
  exit 1
else
  echo "[ИНФО] Архив assets/images/k8s-all-images.tar не найден — образы будут скачиваться из интернета."
fi

echo ""
echo "=============================================================================="
echo "[ГОТОВО] Этап 2 завершён на узле $(hostname)"
echo "Контрольная проверка для преподавателя:"
echo "  1) free -h | grep -i swap"
echo "  2) lsmod | grep -E 'overlay|br_netfilter'"
echo "  3) grep SystemdCgroup /etc/containerd/config.toml && systemctl is-active containerd"
echo "  4) sudo ctr -n k8s.io images ls -q | head"
echo "=============================================================================="
