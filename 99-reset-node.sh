#!/usr/bin/env bash
# ==============================================================================
# АВАРИЙНЫЙ СБРОС УЗЛА: Полная очистка состояния kubeadm, etcd, CNI и iptables.
# ==============================================================================
set -euo pipefail

FORCE=false
[[ "${1:-}" == "--yes" ]] && FORCE=true

if [[ "${EUID}" -ne 0 ]]; then
  echo "[ОШИБКА] Запустите скрипт с правами root (через sudo)." >&2
  exit 1
fi

if [[ "${FORCE}" != true ]]; then
  read -r -p "ВНИМАНИЕ: удалить состояние Kubernetes, etcd и CNI на $(hostname)? [y/N]: " ans
  [[ "${ans}" =~ ^[Yy]$ ]] || { echo "Отменено."; exit 0; }
fi

kubeadm reset -f || true
rm -rf /etc/cni/net.d /var/lib/etcd
if [[ -n "${SUDO_USER:-}" ]]; then
  USER_HOME="$(getent passwd "${SUDO_USER}" | cut -d: -f6)"
  rm -f "${USER_HOME}/.kube/config"
fi
rm -f /root/.kube/config

iptables -F
iptables -t nat -F
iptables -t mangle -F
iptables -X
ip link delete cni0 2>/dev/null || true
ip link delete flannel.1 2>/dev/null || true

systemctl restart containerd kubelet || true
echo "[ГОТОВО] Узел $(hostname) полностью очищен."
