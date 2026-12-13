#!/usr/bin/env bash
# ==============================================================================
# ЭТАП 6 (Только k8s-master-1): Инициализация Control Plane (без выхода в сеть
# при наличии локальных образов), настройка kubeconfig и установка Flannel CNI
# из assets/manifests/ с явным флагом --iface=<CLUSTER_IFACE>.
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[[ -f "${SCRIPT_DIR}/00-cluster.env" ]] && source "${SCRIPT_DIR}/00-cluster.env"
source "${SCRIPT_DIR}/00-lib.sh"

IFACE="${CLUSTER_IFACE:-}"
ADVERTISE_IP="${MASTER1_IP:-}"
ENDPOINT="${API_DNS:-}:${API_PORT:-8443}"
CIDR="${POD_CIDR:-10.244.0.0/16}"
TARGET_USER="${SUDO_USER:-root}"

usage() {
  cat <<EOF
Использование:
  sudo $0 [--iface <enp0s3>] [--ip <IP-master-1>] [--endpoint <k8s-api.lab:8443>] [--pod-cidr <10.244.0.0/16>] [--assets-dir <путь>] [--offline|--online]

Параметры (по умолчанию берутся из 00-cluster.env):
  -i, --iface IFACE        Кластерный интерфейс для Flannel (по умолчанию: ${CLUSTER_IFACE:-не задан})
  -a, --ip IPv4            --apiserver-advertise-address (по умолчанию: ${MASTER1_IP:-не задан})
  -e, --endpoint HOST:PORT --control-plane-endpoint (по умолчанию: ${API_DNS:-}:${API_PORT:-8443})
      --pod-cidr CIDR      Сеть подов (по умолчанию: ${POD_CIDR:-10.244.0.0/16})
      --assets-dir DIR     Путь к папке assets/ (по умолчанию: ${ASSETS_DIR})
      --offline            Только локальные образы и манифесты из assets/
      --online             Скачивать образы и манифест Flannel из интернета
  -h, --help               Показать справку
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -i|--iface) IFACE="$2"; shift 2 ;;
    -a|--ip) ADVERTISE_IP="$2"; shift 2 ;;
    -e|--endpoint) ENDPOINT="$2"; shift 2 ;;
    --pod-cidr) CIDR="$2"; shift 2 ;;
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

if [[ -z "${IFACE}" || -z "${ADVERTISE_IP}" || -z "${ENDPOINT}" ]]; then
  echo "[ОШИБКА] Проверьте --iface, --ip и --endpoint." >&2
  exit 1
fi

TARGET_HOME="$(getent passwd "${TARGET_USER}" | cut -d: -f6)"
INIT_LOG="${TARGET_HOME}/kubeadm-init.log"
K8S_EXACT_VER="$(kubeadm version -o short)"

echo "=== [1/4] Проверка системных образов (${K8S_EXACT_VER}) ==="
check_k8s_images_loaded() {
  local loaded
  loaded="$(ctr -n k8s.io images ls -q)"
  local img
  while IFS= read -r img; do
    [[ -z "${img}" ]] && continue
    if ! grep -qxF "${img}" <<< "${loaded}"; then
      return 1
    fi
  done < <(kubeadm config images list --kubernetes-version="${K8S_EXACT_VER}")
  return 0
}

if [[ "${CACHE_MODE}" != "online" ]]; then
  if ! check_k8s_images_loaded && has_local_images; then
    echo "[КЭШ] Импорт недостающих образов из ${ASSETS_DIR}/images/k8s-all-images.tar..."
    ctr -n k8s.io images import "${ASSETS_DIR}/images/k8s-all-images.tar" >/dev/null
  fi
fi

if check_k8s_images_loaded; then
  echo "[КЭШ] Все системные образы ${K8S_EXACT_VER} уже присутствуют локально в containerd."
elif [[ "${CACHE_MODE}" == "offline" ]]; then
  echo "[ОШИБКА] Режим --offline, но не все системные образы ${K8S_EXACT_VER} найдены в containerd." >&2
  echo "         Пересоберите кэш через 00-build-assets.sh с той же версией kubeadm." >&2
  exit 1
else
  echo "[ОНЛАЙН] Загрузка системных образов через kubeadm..."
  kubeadm config images pull \
    --kubernetes-version="${K8S_EXACT_VER}" \
    --cri-socket=unix:///run/containerd/containerd.sock
fi

echo "=== [2/4] Инициализация первого мастера (kubeadm init ${K8S_EXACT_VER}) ==="
# Явный --kubernetes-version исключает обращение kubeadm к dl.k8s.io в оффлайн-сети
kubeadm init \
  --kubernetes-version="${K8S_EXACT_VER}" \
  --control-plane-endpoint="${ENDPOINT}" \
  --upload-certs \
  --apiserver-advertise-address="${ADVERTISE_IP}" \
  --pod-network-cidr="${CIDR}" \
  --cri-socket=unix:///run/containerd/containerd.sock | tee "${INIT_LOG}"

chown "${TARGET_USER}:${TARGET_USER}" "${INIT_LOG}"

echo "=== [3/4] Настройка ~/.kube/config для пользователя ${TARGET_USER} ==="
mkdir -p "${TARGET_HOME}/.kube"
cp -f /etc/kubernetes/admin.conf "${TARGET_HOME}/.kube/config"
chown -R "${TARGET_USER}:${TARGET_USER}" "${TARGET_HOME}/.kube"
chmod 600 "${TARGET_HOME}/.kube/config"

export KUBECONFIG=/etc/kubernetes/admin.conf

echo "=== [4/4] Установка Flannel CNI с явным интерфейсом --iface=${IFACE} ==="
FLANNEL_FILE="${TARGET_HOME}/kube-flannel.yml"
LOCAL_FLANNEL="${ASSETS_DIR}/manifests/kube-flannel.yml"

if [[ "${CACHE_MODE}" != "online" && -s "${LOCAL_FLANNEL}" ]]; then
  echo "[КЭШ] Использование локального манифеста: ${LOCAL_FLANNEL}"
  cp -f "${LOCAL_FLANNEL}" "${FLANNEL_FILE}"
elif [[ "${CACHE_MODE}" == "offline" ]]; then
  echo "[ОШИБКА] Режим --offline, но манифест Flannel не найден: ${LOCAL_FLANNEL}" >&2
  exit 1
else
  echo "[ОНЛАЙН] Загрузка манифеста Flannel из GitHub..."
  fetch_url "https://github.com/flannel-io/flannel/releases/latest/download/kube-flannel.yml" "${FLANNEL_FILE}"
fi

sed -i -E "s|^([[:space:]]*)- --kube-subnet-mgr|\1- --kube-subnet-mgr\n\1- --iface=${IFACE}|" "${FLANNEL_FILE}"

if ! grep -q -- "--iface=${IFACE}" "${FLANNEL_FILE}"; then
  echo "[ОШИБКА] Не удалось прописать --iface=${IFACE} в ${FLANNEL_FILE}." >&2
  exit 1
fi

chown "${TARGET_USER}:${TARGET_USER}" "${FLANNEL_FILE}"
kubectl apply -f "${FLANNEL_FILE}"

echo ""
echo "=============================================================================="
echo "[ГОТОВО] Этап 6 завершён! Лог с командами join сохранён в: ${INIT_LOG}"
echo "Далее вручную выполните kubeadm join:"
echo "  - На master-2 и master-3 добавьте --apiserver-advertise-address=<IP> и --cri-socket=unix:///run/containerd/containerd.sock"
echo "  - На worker-1 и worker-2 добавьте --cri-socket=unix:///run/containerd/containerd.sock"
echo "Контрольная проверка: kubectl get nodes -o wide"
echo "=============================================================================="
