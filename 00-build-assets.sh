#!/usr/bin/env bash
# ==============================================================================
# ПРЕДВАРИТЕЛЬНАЯ СБОРКА КЭША assets/ (Выполняется ОДИН раз заранее на чистой
# копии эталонной ВМ Ubuntu с доступом в интернет).
#
# Собирает рядом со скриптами:
#   assets/apt-repo/   - все .deb пакеты и индекс Packages.gz
#   assets/manifests/  - kube-flannel.yml и metallb-native.yaml
#   assets/helm/       - бинарник helm и чарт traefik-*.tgz
#   assets/images/     - k8s-all-images.tar (K8s, Flannel, MetalLB, Traefik, whoami, busybox)
#   assets/MANIFEST.txt - сводка версий и список сохранённых образов
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[[ -f "${SCRIPT_DIR}/00-cluster.env" ]] && source "${SCRIPT_DIR}/00-cluster.env"
source "${SCRIPT_DIR}/00-lib.sh"

TARGET_ASSETS="${ASSETS_DIR:-${SCRIPT_DIR}/assets}"
K8S_VER="${K8S_VERSION:-v1.37}"
MLB_VER="${METALLB_VERSION:-v0.16.2}"
PLATFORM="${IMAGE_PLATFORM:-linux/amd64}"
EXTRA_IMAGES_CSV=""
SKIP_APT=false
SKIP_IMAGES=false
TARGET_USER="${SUDO_USER:-root}"

usage() {
  cat <<EOF
Использование:
  sudo $0 [--assets-dir <путь>] [--k8s-version <v1.37>] [--metallb-version <v0.16.2>] [--extra-images <img1,img2>]

Параметры:
  --assets-dir DIR          Куда сохранить кэш (по умолчанию: ${TARGET_ASSETS})
  --k8s-version VER         Ветка Kubernetes (по умолчанию: ${K8S_VER})
  --metallb-version VER     Версия MetalLB (по умолчанию: ${MLB_VER})
  --platform PLAT           Платформа образов (по умолчанию: ${PLATFORM})
  --extra-images LIST       Дополнительные образы через запятую (например: nginx:alpine,redis:7-alpine)
  --skip-apt                Не пересобирать assets/apt-repo/
  --skip-images             Не пересобирать assets/images/k8s-all-images.tar
  -h, --help                Показать справку

Рекомендация: запускайте на ЧИСТОЙ копии той же Ubuntu Desktop ВМ, что раздаётся студентам,
чтобы apt скачал все недостающие зависимости в assets/apt-repo/.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
  --assets-dir)
    TARGET_ASSETS="$2"
    shift 2
    ;;
  --k8s-version)
    K8S_VER="$2"
    shift 2
    ;;
  --metallb-version)
    MLB_VER="$2"
    shift 2
    ;;
  --platform)
    PLATFORM="$2"
    shift 2
    ;;
  --extra-images)
    EXTRA_IMAGES_CSV="$2"
    shift 2
    ;;
  --skip-apt)
    SKIP_APT=true
    shift
    ;;
  --skip-images)
    SKIP_IMAGES=true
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

export DEBIAN_FRONTEND=noninteractive
mkdir -p "${TARGET_ASSETS}"/{apt-repo,manifests,helm,images}

CODENAME="$(. /etc/os-release && echo "${VERSION_CODENAME}")"
ARCH="$(dpkg --print-architecture)"

echo "=== Подготовка внешних репозиториев (Docker + Kubernetes ${K8S_VER}) ==="
install -m 0755 -d /etc/apt/keyrings

fetch_url "https://download.docker.com/linux/ubuntu/gpg" |
  gpg --batch --yes --dearmor -o /etc/apt/keyrings/docker.gpg
chmod a+r /etc/apt/keyrings/docker.gpg
echo "deb [arch=${ARCH} signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/ubuntu ${CODENAME} stable" \
  >/etc/apt/sources.list.d/docker.list

fetch_url "https://pkgs.k8s.io/core:/stable:/${K8S_VER}/deb/Release.key" |
  gpg --batch --yes --dearmor -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg
chmod 644 /etc/apt/keyrings/kubernetes-apt-keyring.gpg
echo "deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] https://pkgs.k8s.io/core:/stable:/${K8S_VER}/deb/ /" \
  >/etc/apt/sources.list.d/kubernetes.list
chmod 644 /etc/apt/sources.list.d/kubernetes.list

apt-get update -qq

if [[ "${SKIP_APT}" != true ]]; then
  echo "=== [1/5] Загрузка .deb пакетов и сборка индекса assets/apt-repo/ ==="
  apt-get clean
  rm -f "${TARGET_ASSETS}/apt-repo"/*.deb "${TARGET_ASSETS}/apt-repo/Packages.gz"

  # --download-only --reinstall скачивает все нужные пакеты до установки чего-либо на донорской ВМ
  apt-get install --download-only --reinstall -y \
    openssh-server curl gnupg2 ca-certificates apt-transport-https neovim \
    containerd.io kubelet kubeadm kubectl haproxy keepalived

  cp /var/cache/apt/archives/*.deb "${TARGET_ASSETS}/apt-repo/"

  if ! command -v dpkg-scanpackages >/dev/null 2>&1; then
    apt-get install -y -qq dpkg-dev
  fi

  (
    cd "${TARGET_ASSETS}/apt-repo"
    dpkg-scanpackages . /dev/null 2>/dev/null | gzip -9c >Packages.gz
  )
  DEB_COUNT="$(find "${TARGET_ASSETS}/apt-repo" -maxdepth 1 -name '*.deb' | wc -l)"
  echo "[OK] Сохранено .deb пакетов: ${DEB_COUNT}"
else
  echo "=== [1/5] Пропуск сборки apt-repo (--skip-apt) ==="
fi

echo "=== [2/5] Загрузка манифестов Flannel и MetalLB ${MLB_VER} ==="
fetch_url "https://github.com/flannel-io/flannel/releases/latest/download/kube-flannel.yml" \
  "${TARGET_ASSETS}/manifests/kube-flannel.yml"
fetch_url "https://raw.githubusercontent.com/metallb/metallb/${MLB_VER}/config/manifests/metallb-native.yaml" \
  "${TARGET_ASSETS}/manifests/metallb-native.yaml"
echo "[OK] Манифесты сохранены в ${TARGET_ASSETS}/manifests/"

echo "=== [3/5] Загрузка бинарника Helm 3 и чарта Traefik ==="
if ! command -v helm >/dev/null 2>&1; then
  TMP_HELM_SCRIPT="$(mktemp)"
  fetch_url "https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3" "${TMP_HELM_SCRIPT}"
  bash "${TMP_HELM_SCRIPT}"
  rm -f "${TMP_HELM_SCRIPT}"
fi

install -m 0755 "$(command -v helm)" "${TARGET_ASSETS}/helm/helm"

rm -f "${TARGET_ASSETS}/helm"/traefik-*.tgz
helm repo add traefik https://traefik.github.io/charts >/dev/null 2>&1 || true
helm repo update >/dev/null
helm pull traefik/traefik --destination "${TARGET_ASSETS}/helm"
TRAEFIK_TGZ="$(find "${TARGET_ASSETS}/helm" -maxdepth 1 -name 'traefik-*.tgz' | head -n1)"
echo "[OK] Helm и чарт сохранены: $(basename "${TRAEFIK_TGZ}")"

EXPORTED_IMAGES=()
if [[ "${SKIP_IMAGES}" != true ]]; then
  echo "=== [4/5] Выгрузка всех контейнерных образов (${PLATFORM}) ==="
  # Ставим containerd.io и kubeadm на ВМ-доноре для получения точного списка образов этой версии
  apt-get install -y -qq containerd.io kubeadm
  mkdir -p /etc/containerd
  if [[ ! -f /etc/containerd/config.toml ]]; then
    containerd config default >/etc/containerd/config.toml
    sed -i 's/SystemdCgroup = false/SystemdCgroup = true/g' /etc/containerd/config.toml
  fi
  systemctl enable --now containerd

  K8S_EXACT_VER="$(kubeadm version -o short)"
  echo "Точная версия kubeadm в кэше: ${K8S_EXACT_VER}"

  RAW_IMAGES=()
  while IFS= read -r img; do
    [[ -n "${img}" ]] && RAW_IMAGES+=("${img}")
  done < <(kubeadm config images list --kubernetes-version="${K8S_EXACT_VER}")

  # Также добавляем дефолтный sandbox_image из containerd на случай несовпадения тега pause
  DEFAULT_PAUSE="$(containerd config default | awk -F'"' '/sandbox_image/ {print $2; exit}' || true)"
  [[ -n "${DEFAULT_PAUSE}" ]] && RAW_IMAGES+=("${DEFAULT_PAUSE}")

  # Извлекаем образы из Flannel, MetalLB и шаблона Traefik
  while IFS= read -r img; do
    [[ -n "${img}" ]] && RAW_IMAGES+=("${img}")
  done < <(
    {
      grep -hE '^[[:space:]]*image:[[:space:]]*' \
        "${TARGET_ASSETS}/manifests/kube-flannel.yml" \
        "${TARGET_ASSETS}/manifests/metallb-native.yaml"
      helm template traefik "${TRAEFIK_TGZ}" \
        --set deployment.replicas=2 \
        --set ingressRoute.dashboard.enabled=true |
        grep -hE '^[[:space:]]*image:[[:space:]]*'
    } | awk '{print $2}' | tr -d '"' | tr -d "'"
  )

  # Базовые учебные образы для проверок (whoami + busybox для DNS-тестов)
  RAW_IMAGES+=("docker.io/traefik/whoami:latest")
  RAW_IMAGES+=("docker.io/library/busybox:1.36")

  if [[ -n "${EXTRA_IMAGES_CSV}" ]]; then
    IFS=',' read -r -a EXTRA_ARR <<<"${EXTRA_IMAGES_CSV}"
    for extra in "${EXTRA_ARR[@]}"; do
      extra="${extra#"${extra%%[![:space:]]*}"}"
      extra="${extra%"${extra##*[![:space:]]}"}"
      [[ -n "${extra}" ]] && RAW_IMAGES+=("${extra}")
    done
  fi

  # Нормализуем и убираем дубликаты
  declare -A SEEN_IMGS=()
  for img in "${RAW_IMAGES[@]}"; do
    norm="$(normalize_image "${img}")"
    if [[ -z "${SEEN_IMGS[${norm}]+x}" ]]; then
      SEEN_IMGS["${norm}"]=1
      EXPORTED_IMAGES+=("${norm}")
    fi
  done

  for img in "${EXPORTED_IMAGES[@]}"; do
    echo "  -> Загрузка образа: ${img}"
    ctr -n k8s.io images pull --platform "${PLATFORM}" "${img}" >/dev/null
  done

  TMP_TAR="${TARGET_ASSETS}/images/k8s-all-images.tar.tmp"
  rm -f "${TMP_TAR}"
  echo "  -> Экспорт ${#EXPORTED_IMAGES[@]} образов в k8s-all-images.tar..."
  ctr -n k8s.io images export --platform "${PLATFORM}" "${TMP_TAR}" "${EXPORTED_IMAGES[@]}"
  mv -f "${TMP_TAR}" "${TARGET_ASSETS}/images/k8s-all-images.tar"
  echo "[OK] Архив образов готов: $(du -h "${TARGET_ASSETS}/images/k8s-all-images.tar" | awk '{print $1}')"
else
  echo "=== [4/5] Пропуск выгрузки образов (--skip-images) ==="
fi

echo "=== [5/5] Формирование сводки assets/MANIFEST.txt и прав доступа ==="
{
  echo "Дата сборки     : $(date -u '+%Y-%m-%d %H:%M:%S UTC')"
  echo "Ubuntu release  : $(. /etc/os-release && echo "${PRETTY_NAME}") (${CODENAME}, ${ARCH})"
  echo "Kubernetes ветка: ${K8S_VER} ($(command -v kubeadm >/dev/null && kubeadm version -o short || echo 'n/a'))"
  echo "MetalLB версия  : ${MLB_VER}"
  echo "Traefik чарт    : $(basename "${TRAEFIK_TGZ}")"
  echo "Платформа       : ${PLATFORM}"
  echo ""
  echo "Размеры каталогов:"
  du -sh "${TARGET_ASSETS}"/* 2>/dev/null || true
  if [[ "${#EXPORTED_IMAGES[@]}" -gt 0 ]]; then
    echo ""
    echo "Сохранённые образы (${#EXPORTED_IMAGES[@]}):"
    printf '  - %s\n' "${EXPORTED_IMAGES[@]}"
  fi
} >"${TARGET_ASSETS}/MANIFEST.txt"

if [[ "${TARGET_USER}" != "root" ]]; then
  chown -R "${TARGET_USER}:${TARGET_USER}" "${TARGET_ASSETS}"
fi
chmod -R a+rX "${TARGET_ASSETS}"

echo ""
echo "=============================================================================="
echo "[ГОТОВО] Локальный кэш собран в: ${TARGET_ASSETS}"
echo "Общий размер: $(du -sh "${TARGET_ASSETS}" | awk '{print $1}')"
echo "Подробности : cat ${TARGET_ASSETS}/MANIFEST.txt"
echo "Теперь скопируйте папку k8s-lab-scripts (вместе с assets/) в эталонную ВМ"
echo "до клонирования или подключите её через Общую папку VirtualBox."
echo "=============================================================================="
