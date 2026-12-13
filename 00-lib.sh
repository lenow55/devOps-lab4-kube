#!/usr/bin/env bash
# ==============================================================================
# Общие вспомогательные функции для работы с локальным кэшем assets/
# (подключается автоматически из остальных скриптов через source).
# ==============================================================================

LOCAL_APT_LIST="/etc/apt/sources.list.d/k8s-lab-local.list"

fetch_url() {
  local url="$1"
  local out="${2:-}"
  if command -v curl >/dev/null 2>&1; then
    if [[ -n "${out}" ]]; then
      curl -fsSL "${url}" -o "${out}"
    else
      curl -fsSL "${url}"
    fi
  elif command -v wget >/dev/null 2>&1; then
    if [[ -n "${out}" ]]; then
      wget -qO "${out}" "${url}"
    else
      wget -qO- "${url}"
    fi
  else
    echo "[ОШИБКА] Не найдены ни curl, ни wget для загрузки ${url}" >&2
    return 1
  fi
}

has_local_apt() {
  [[ -n "${ASSETS_DIR:-}" && -s "${ASSETS_DIR}/apt-repo/Packages.gz" ]]
}

has_local_images() {
  [[ -n "${ASSETS_DIR:-}" && -s "${ASSETS_DIR}/images/k8s-all-images.tar" ]]
}

should_use_local_apt() {
  local mode="${CACHE_MODE:-auto}"
  case "${mode}" in
    online)
      return 1
      ;;
    offline)
      if ! has_local_apt; then
        echo "[ОШИБКА] Включён режим --offline, но локальный APT-репозиторий не найден: ${ASSETS_DIR}/apt-repo/Packages.gz" >&2
        echo "         Сначала соберите кэш скриптом ./00-build-assets.sh или укажите верный --assets-dir." >&2
        exit 1
      fi
      return 0
      ;;
    auto)
      has_local_apt
      return $?
      ;;
    *)
      echo "[ОШИБКА] Неизвестный режим CACHE_MODE='${mode}' (допустимо: auto, offline, online)." >&2
      exit 1
      ;;
  esac
}

apt_install_from_local_repo() {
  local repo_abs
  repo_abs="$(realpath "${ASSETS_DIR}/apt-repo")"
  echo "deb [trusted=yes] file://${repo_abs} ./" > "${LOCAL_APT_LIST}"

  export DEBIAN_FRONTEND=noninteractive
  # APT::Sandbox::User=root позволяет читать file:// даже из /home/<user> (0750) и VirtualBox Shared Folders
  apt-get \
    -o APT::Sandbox::User=root \
    -o Dir::Etc::sourcelist="sources.list.d/k8s-lab-local.list" \
    -o Dir::Etc::sourceparts="-" \
    -o APT::Get::List-Cleanup="0" \
    update -qq

  apt-get \
    -o APT::Sandbox::User=root \
    -o Dir::Etc::sourcelist="sources.list.d/k8s-lab-local.list" \
    -o Dir::Etc::sourceparts="-" \
    -o APT::Get::List-Cleanup="0" \
    install -y -qq "$@"
}

normalize_image() {
  local img="$1"
  # Убираем возможные пробелы и кавычки
  img="${img//\"/}"
  img="${img//\'/}"

  local result=""
  if [[ "${img}" != */* ]]; then
    result="docker.io/library/${img}"
  elif [[ "${img}" == docker.io/* ]]; then
    local rest="${img#docker.io/}"
    if [[ "${rest}" != */* ]]; then
      result="docker.io/library/${rest}"
    else
      result="${img}"
    fi
  else
    local first="${img%%/*}"
    if [[ "${first}" != *.* && "${first}" != *:* && "${first}" != "localhost" ]]; then
      result="docker.io/${img}"
    else
      result="${img}"
    fi
  fi

  # Добавляем :latest, если нет ни тега после последнего '/', ни digest (@sha256:...)
  local last_segment="${result##*/}"
  if [[ "${last_segment}" != *:* && "${last_segment}" != *@* ]]; then
    result="${result}:latest"
  fi

  printf '%s\n' "${result}"
}
