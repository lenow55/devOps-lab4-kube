#!/usr/bin/env bash
# ==============================================================================
# ЭТАП 3 (Все 5 машин): Установка kubeadm, kubelet, kubectl (из assets/apt-repo
# или pkgs.k8s.io), синхронизация pause-образа и привязка kubelet (--node-ip).
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[[ -f "${SCRIPT_DIR}/00-cluster.env" ]] && source "${SCRIPT_DIR}/00-cluster.env"
source "${SCRIPT_DIR}/00-lib.sh"

IFACE="${CLUSTER_IFACE:-}"
NODE_IP=""
K8S_VER="${K8S_VERSION:-v1.37}"

usage() {
  cat <<EOF
Использование:
  sudo $0 [--iface <интерфейс>] [--ip <IPv4-узла>] [--k8s-version <v1.37>] [--assets-dir <путь>] [--offline|--online]

Параметры:
  -i, --iface IFACE        Кластерный интерфейс (по умолчанию: ${CLUSTER_IFACE:-не задан})
  -a, --ip IPv4            IPv4-адрес узла для --node-ip (если не задан, берётся с --iface)
  -v, --k8s-version VER    Ветка Kubernetes для онлайн-режима (по умолчанию: ${K8S_VERSION:-v1.37})
      --assets-dir DIR     Путь к папке assets/ (по умолчанию: ${ASSETS_DIR})
      --offline            Только локальный кэш assets/
      --online             Игнорировать кэш, ставить из pkgs.k8s.io
  -h, --help               Показать справку
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -i|--iface) IFACE="$2"; shift 2 ;;
    -a|--ip) NODE_IP="$2"; shift 2 ;;
    -v|--k8s-version) K8S_VER="$2"; shift 2 ;;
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

if [[ -z "${IFACE}" ]]; then
  echo "[ОШИБКА] Укажите кластерный интерфейс через --iface или CLUSTER_IFACE." >&2
  exit 1
fi

if ! ip link show dev "${IFACE}" >/dev/null 2>&1; then
  echo "[ОШИБКА] Интерфейс '${IFACE}' не найден." >&2
  exit 1
fi

DETECTED_IP="$(ip -4 -o addr show dev "${IFACE}" | awk '{print $4}' | cut -d/ -f1 | head -n1 || true)"
if [[ -z "${DETECTED_IP}" ]]; then
  echo "[ОШИБКА] На интерфейсе '${IFACE}' нет IPv4-адреса." >&2
  exit 1
fi

if [[ -z "${NODE_IP}" ]]; then
  NODE_IP="${DETECTED_IP}"
elif ! ip -4 -o addr show dev "${IFACE}" | awk '{print $4}' | cut -d/ -f1 | grep -qx "${NODE_IP}"; then
  echo "[ОШИБКА] Адрес ${NODE_IP} не назначен на интерфейс '${IFACE}' (найден: ${DETECTED_IP})." >&2
  exit 1
fi

echo "=== [1/3] Установка kubelet, kubeadm, kubectl и фиксация версий ==="
apt-mark unhold kubelet kubeadm kubectl >/dev/null 2>&1 || true

if should_use_local_apt; then
  echo "[КЭШ] Установка из локального APT-репозитория: ${ASSETS_DIR}/apt-repo"
  apt_install_from_local_repo kubelet kubeadm kubectl
else
  echo "[ОНЛАЙН] Подключение репозитория pkgs.k8s.io (${K8S_VER})"
  export DEBIAN_FRONTEND=noninteractive
  install -m 0755 -d /etc/apt/keyrings
  fetch_url "https://pkgs.k8s.io/core:/stable:/${K8S_VER}/deb/Release.key" \
    | gpg --batch --yes --dearmor -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg
  chmod 644 /etc/apt/keyrings/kubernetes-apt-keyring.gpg

  echo "deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] https://pkgs.k8s.io/core:/stable:/${K8S_VER}/deb/ /" \
    > /etc/apt/sources.list.d/kubernetes.list
  chmod 644 /etc/apt/sources.list.d/kubernetes.list

  apt-get update -qq
  apt-get install -y -qq kubelet kubeadm kubectl
fi

apt-mark hold kubelet kubeadm kubectl

echo "=== [2/3] Синхронизация sandbox_image (pause) в containerd с версией kubeadm ==="
K8S_EXACT_VER="$(kubeadm version -o short)"
PAUSE_IMG="$(kubeadm config images list --kubernetes-version="${K8S_EXACT_VER}" 2>/dev/null | grep '/pause:' | head -n1 || true)"
if [[ -n "${PAUSE_IMG}" && -f /etc/containerd/config.toml ]]; then
  if ! grep -q "sandbox_image = \"${PAUSE_IMG}\"" /etc/containerd/config.toml; then
    sed -i -E "s|sandbox_image = \"[^\"]+\"|sandbox_image = \"${PAUSE_IMG}\"|" /etc/containerd/config.toml
    systemctl restart containerd
    echo "[OK] Обновлён sandbox_image в containerd -> ${PAUSE_IMG}"
  fi
fi

echo "=== [3/3] Явная привязка kubelet к ${NODE_IP} (интерфейс ${IFACE}) ==="
cat <<EOF > /etc/default/kubelet
KUBELET_EXTRA_ARGS=--node-ip=${NODE_IP}
EOF

systemctl daemon-reload
systemctl enable --now kubelet

echo ""
echo "=============================================================================="
echo "[ГОТОВО] Этап 3 завершён на узле $(hostname)"
echo "  Версия kubeadm : ${K8S_EXACT_VER}"
echo "  Kubelet node-ip: ${NODE_IP} (интерфейс ${IFACE})"
echo "Контрольная проверка: убедитесь, что версии одинаковы на всех 5 машинах."
echo "=============================================================================="
