#!/usr/bin/env bash
# ==============================================================================
# ЭТАП 8 (Только k8s-master-1): Установка MetalLB (L2, IPv4, явный интерфейс)
# и Ingress-контроллера Traefik через Helm (из assets/ или онлайн).
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[[ -f "${SCRIPT_DIR}/00-cluster.env" ]] && source "${SCRIPT_DIR}/00-cluster.env"
source "${SCRIPT_DIR}/00-lib.sh"

IFACE="${CLUSTER_IFACE:-}"
POOL_IP="${LB_VIP:-}"
MLB_VER="${METALLB_VERSION:-v0.16.2}"

usage() {
  cat <<EOF
Использование:
  $0 [--iface <enp0s3>] [--lb-vip <192.168.60.20>] [--metallb-version <v0.16.2>] [--assets-dir <путь>] [--offline|--online]

Запускайте от обычного пользователя на k8s-master-1 (с настроенным ~/.kube/config).
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
  -i | --iface)
    IFACE="$2"
    shift 2
    ;;
  --lb-vip)
    POOL_IP="$2"
    shift 2
    ;;
  --metallb-version)
    MLB_VER="$2"
    shift 2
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

if [[ -z "${IFACE}" || -z "${POOL_IP}" ]]; then
  echo "[ОШИБКА] Укажите --iface и --lb-vip (или заполните 00-cluster.env)." >&2
  exit 1
fi

echo "=== [1/4] Включение strictARP в kube-proxy ==="
kubectl get configmap kube-proxy -n kube-system -o yaml |
  sed -e "s/strictARP: false/strictARP: true/" |
  kubectl apply -f - -n kube-system
kubectl rollout restart daemonset kube-proxy -n kube-system

echo "=== [2/4] Установка MetalLB ${MLB_VER} (Native) ==="
LOCAL_MLB="${ASSETS_DIR}/manifests/metallb-native.yaml"
if [[ "${CACHE_MODE}" != "online" && -s "${LOCAL_MLB}" ]]; then
  echo "[КЭШ] Применение локального манифеста: ${LOCAL_MLB}"
  kubectl apply -f "${LOCAL_MLB}"
elif [[ "${CACHE_MODE}" == "offline" ]]; then
  echo "[ОШИБКА] Режим --offline, но манифест MetalLB не найден: ${LOCAL_MLB}" >&2
  exit 1
else
  echo "[ОНЛАЙН] Применение манифеста MetalLB ${MLB_VER} из GitHub..."
  kubectl apply -f "https://raw.githubusercontent.com/metallb/metallb/${MLB_VER}/config/manifests/metallb-native.yaml"
fi

kubectl -n metallb-system rollout status deployment/controller --timeout=180s
kubectl -n metallb-system rollout status daemonset/speaker --timeout=180s

# Сформировать YAML-список адресов (поддерживает 1 IP, CIDR, диапазон или список через запятую)
echo "=== [3/4] Применение IPAddressPool (${POOL_IP}) и L2Advertisement (iface: ${IFACE}) ==="
ADDRESS_LINES=""
IFS=',' read -r -a POOL_ITEMS <<<"${POOL_IP}"
for item in "${POOL_ITEMS[@]}"; do
  [[ "${item}" != */* && "${item}" != *-* ]] && item="${item}/32"
  ADDRESS_LINES+="  - ${item}"$'\n'
done

cat <<EOF | kubectl apply -f -
apiVersion: metallb.io/v1beta1
kind: IPAddressPool
metadata:
  name: lab-pool
  namespace: metallb-system
spec:
  addresses:
${ADDRESS_LINES}---
apiVersion: metallb.io/v1beta1
kind: L2Advertisement
metadata:
  name: lab-l2
  namespace: metallb-system
spec:
  ipAddressPools:
  - lab-pool
  interfaces:
  - ${IFACE}
EOF

echo "=== [4/4] Установка Helm 3 и Traefik (LoadBalancer, SingleStack IPv4) ==="
LOCAL_HELM="${ASSETS_DIR}/helm/helm"
if ! command -v helm >/dev/null 2>&1; then
  if [[ "${CACHE_MODE}" != "online" && -f "${LOCAL_HELM}" ]]; then
    echo "[КЭШ] Установка локального бинарника Helm: ${LOCAL_HELM}"
    sudo install -m 0755 "${LOCAL_HELM}" /usr/local/bin/helm
  elif [[ "${CACHE_MODE}" == "offline" ]]; then
    echo "[ОШИБКА] Режим --offline, но helm не установлен и не найден в ${LOCAL_HELM}" >&2
    exit 1
  else
    fetch_url "https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3" | bash
  fi
fi

VALUES_FILE="${HOME}/traefik-values.yaml"
cat <<EOF >"${VALUES_FILE}"
deployment:
  replicas: 2

ingressClass:
  enabled: true
  isDefaultClass: true

providers:
  kubernetesIngress:
    enabled: true
    publishedService:
      enabled: true
  kubernetesCRD:
    enabled: true

service:
  enabled: true
  spec:
    type: LoadBalancer
    ipFamilyPolicy: SingleStack
    ipFamilies:
      - IPv4

ingressRoute:
  dashboard:
    enabled: true

global:
  checkNewVersion: false
  sendAnonymousUsage: false
EOF

LOCAL_CHART="$(find "${ASSETS_DIR}/helm" -maxdepth 1 -name 'traefik-*.tgz' 2>/dev/null | head -n1 || true)"
if [[ "${CACHE_MODE}" != "online" && -n "${LOCAL_CHART}" ]]; then
  echo "[КЭШ] Установка Traefik из локального чарта: ${LOCAL_CHART}"
  helm upgrade --install traefik "${LOCAL_CHART}" \
    --namespace traefik --create-namespace \
    -f "${VALUES_FILE}" --set ports.traefik.expose.default=true \
    --wait
elif [[ "${CACHE_MODE}" == "offline" ]]; then
  echo "[ОШИБКА] Режим --offline, но архив чарта Traefik не найден в ${ASSETS_DIR}/helm/" >&2
  exit 1
else
  echo "[ОНЛАЙН] Установка Traefik из репозитория traefik.github.io/charts..."
  helm repo add traefik https://traefik.github.io/charts >/dev/null 2>&1 || true
  helm repo update >/dev/null
  helm upgrade --install traefik traefik/traefik \
    --namespace traefik --create-namespace \
    -f "${VALUES_FILE}" --set ports.traefik.expose.default=true \
    --wait
fi

echo "=== Ожидание выдачи EXTERNAL-IP от MetalLB ==="
TRAEFIK_IP=""
for _ in $(seq 1 30); do
  TRAEFIK_IP="$(kubectl -n traefik get svc traefik -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || true)"
  [[ -n "${TRAEFIK_IP}" ]] && break
  sleep 1
done

if [[ -z "${TRAEFIK_IP}" ]]; then
  echo "[ОШИБКА] MetalLB не выдал EXTERNAL-IP сервису traefik за 30 секунд." >&2
  exit 1
fi
echo "Выданный адрес Traefik: ${TRAEFIK_IP}"

sudo -v
sudo sed -i -E \
  -e '/^# >>> K8S-LAB-INGRESS-START/,/^# <<< K8S-LAB-INGRESS-END/d' \
  -e '/[[:space:]](whoami\.lab|traefik\.lab)([[:space:]]|$)/d' \
  /etc/hosts

sudo tee -a /etc/hosts >/dev/null <<EOF
# >>> K8S-LAB-INGRESS-START
${TRAEFIK_IP} ${DOMAINS}
# <<< K8S-LAB-INGRESS-END
EOF

echo "[OK] В /etc/hosts на $(hostname) записано: ${TRAEFIK_IP} ${INGRESS_DOMAINS}"

echo ""
echo "=============================================================================="
echo "[ГОТОВО] Этап 8 завершён. Проверка сервиса Traefik:"
kubectl -n traefik get svc traefik
echo "Ожидаемый EXTERNAL-IP: ${TRAEFIK_IP}"
echo "=============================================================================="
