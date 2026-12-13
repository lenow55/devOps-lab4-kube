#!/usr/bin/env bash
# ==============================================================================
# ЭТАП 9: Доступ к доменам *.svc.cluster.local прямо с ВМ Ubuntu.
#   1) Сначала на master-1 (от обычного пользователя): ./09-host-cluster-dns.sh --coredns
#   2) Затем на ВСЕХ 5 ВМ (через sudo):                sudo ./09-host-cluster-dns.sh --node
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[[ -f "${SCRIPT_DIR}/00-cluster.env" ]] && source "${SCRIPT_DIR}/00-cluster.env"

MODE=""
COREDNS_IP="10.96.0.10"
DNS_UPSTREAM="${UPSTREAM_DNS:-8.8.8.8 1.1.1.1}"

usage() {
  cat <<EOF
Использование:
  Шаг 1 (только на master-1, от обычного пользователя):
    $0 --coredns [--upstream "8.8.8.8 1.1.1.1"]

  Шаг 2 (на ВСЕХ 5 ВМ, через sudo):
    sudo $0 --node [--coredns-ip 10.96.0.10]
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --coredns) MODE="coredns"; shift ;;
    --node) MODE="node"; shift ;;
    --coredns-ip) COREDNS_IP="$2"; shift 2 ;;
    --upstream) DNS_UPSTREAM="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "[ОШИБКА] Неизвестный параметр: $1" >&2; usage; exit 1 ;;
  esac
done

case "${MODE}" in
  coredns)
    echo "=== [1/2] Фиксация внешних DNS (${DNS_UPSTREAM}) в CoreDNS для защиты от петли ==="
    kubectl -n kube-system get configmap coredns -o yaml \
      | sed "s|forward \. /etc/resolv\.conf|forward . ${DNS_UPSTREAM}|" \
      | kubectl apply -f -
    kubectl -n kube-system rollout restart deployment/coredns
    kubectl -n kube-system rollout status deployment/coredns --timeout=120s

    ACTUAL_IP="$(kubectl -n kube-system get svc kube-dns -o jsonpath='{.spec.clusterIP}')"
    echo "=== [2/2] Готово! ClusterIP сервиса kube-dns: ${ACTUAL_IP} ==="
    echo "Теперь выполните на всех 5 ВМ: sudo $0 --node --coredns-ip ${ACTUAL_IP}"
    ;;

  node)
    if [[ "${EUID}" -ne 0 ]]; then
      echo "[ОШИБКА] Режим --node требует запуска через sudo." >&2
      exit 1
    fi

    echo "=== [1/2] Настройка Split DNS (~cluster.local -> ${COREDNS_IP}) в systemd-resolved ==="
    mkdir -p /etc/systemd/resolved.conf.d
    cat <<EOF > /etc/systemd/resolved.conf.d/k8s.conf
[Resolve]
DNS=${COREDNS_IP}
Domains=~cluster.local
EOF
    systemctl restart systemd-resolved

    echo "=== [2/2] Устранение перехвата .local модулем mdns4_minimal в /etc/nsswitch.conf ==="
    [[ ! -f /etc/nsswitch.conf.bak ]] && cp /etc/nsswitch.conf /etc/nsswitch.conf.bak
    sed -i 's/mdns4_minimal \[NOTFOUND=return\] //' /etc/nsswitch.conf

    echo ""
    echo "=============================================================================="
    echo "[ГОТОВО] Split DNS настроен на узле $(hostname). Проверка:"
    getent hosts kubernetes.default.svc.cluster.local || true
    getent hosts google.com || true
    echo "=============================================================================="
    ;;

  *)
    echo "[ОШИБКА] Укажите режим --coredns или --node." >&2
    usage
    exit 1
    ;;
esac
