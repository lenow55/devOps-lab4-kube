#!/usr/bin/env bash
# ==============================================================================
# ЭТАП 7 (Только k8s-master-1, после присоединения всех 5 нод):
# Разрешение нагрузки и MetalLB на control-plane + раздача kubeconfig на воркеры.
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[[ -f "${SCRIPT_DIR}/00-cluster.env" ]] && source "${SCRIPT_DIR}/00-cluster.env"

SSH_USER=""

usage() {
  cat <<EOF
Использование:
  $0 [--ssh-user <имя-пользователя-на-воркерах>]

Что делает скрипт:
  1. Снимает taint control-plane:NoSchedule (разрешает планирование подов на мастерах).
  2. Снимает метку exclude-from-external-load-balancers (разрешает MetalLB анонс на мастерах).
  3. Если указан --ssh-user, копирует ~/.kube/config на ${WORKER1_NAME:-k8s-worker-1} и ${WORKER2_NAME:-k8s-worker-2}.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --ssh-user) SSH_USER="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "[ОШИБКА] Неизвестный параметр: $1" >&2; usage; exit 1 ;;
  esac
done

if [[ ! -f "${HOME}/.kube/config" ]]; then
  echo "[ОШИБКА] Файл ${HOME}/.kube/config не найден. Запускайте от обычного пользователя на master-1." >&2
  exit 1
fi

echo "=== [1/3] Снятие taint control-plane:NoSchedule со всех мастеров ==="
kubectl taint nodes --all node-role.kubernetes.io/control-plane- || true

echo "=== [2/3] Снятие метки exclude-from-external-load-balancers с мастеров ==="
kubectl label nodes "${MASTER1_NAME}" "${MASTER2_NAME}" "${MASTER3_NAME}" \
  node.kubernetes.io/exclude-from-external-load-balancers- || true

if [[ -n "${SSH_USER}" ]]; then
  echo "=== [3/3] Копирование kubeconfig на воркеры (пользователь ${SSH_USER}) ==="
  for NODE in "${WORKER1_NAME}" "${WORKER2_NAME}"; do
    echo "-> Копирование на ${NODE}..."
    ssh "${SSH_USER}@${NODE}" "mkdir -p ~/.kube"
    scp "${HOME}/.kube/config" "${SSH_USER}@${NODE}:~/.kube/config"
    ssh "${SSH_USER}@${NODE}" "chmod 600 ~/.kube/config"
  done
else
  echo "=== [3/3] Пропуск автокопирования SSH (--ssh-user не задан) ==="
  echo "  На master-2 и master-3 выполните:"
  echo "    mkdir -p ~/.kube && sudo cp -i /etc/kubernetes/admin.conf ~/.kube/config && sudo chown \$(id -u):\$(id -g) ~/.kube/config && chmod 600 ~/.kube/config"
fi

echo ""
echo "=============================================================================="
echo "[ГОТОВО] Этап 7 завершён. Текущий статус узлов:"
kubectl get nodes -o wide
echo "=============================================================================="
