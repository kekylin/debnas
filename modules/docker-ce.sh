#!/bin/bash
# @module: docker-ce
# @name: 安装 Docker CE
# @category: 容器管理
# @depends: wget,curl
# @ready_service: docker
# @version: 1.0.0
# @order: 50
# 功能：安装 Docker CE 社区版

set -euo pipefail
IFS=$'\n\t'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${SCRIPT_DIR}/lib/bootstrap.sh"

# 可覆盖路径（测试时可注入临时目录）
DOCKER_KEYRINGS_DIR="${DOCKER_KEYRINGS_DIR:-/etc/apt/keyrings}"
DOCKER_SOURCES_DIR="${DOCKER_SOURCES_DIR:-/etc/apt/sources.list.d}"

# Docker 官方 APT 签名公钥指纹（https://docs.docker.com/engine/install/debian/）
# 无论从哪个镜像站下载 gpg 文件，都必须与此指纹一致才会被信任
DOCKER_GPG_FINGERPRINT="9DC858229FC7DD38854AE2D88D81803C0EBFCD88"

# ==================== 函数定义 ====================

# 从传统 sources.list 提取第一条 deb 行的 URI
# 输出：URI（可能为空）
_legacy_list_first_uri() {
  local legacy_file="${DOCKER_SOURCES_DIR%/*}/sources.list"
  [[ -f "$legacy_file" && -r "$legacy_file" ]] || return 0
  awk '
    /^[[:space:]]*deb[[:space:]]/ && !/^[[:space:]]*#/ {
      for (i = 2; i <= NF; i++) if ($i ~ /^https?:\/\//) { print $i; exit }
    }
  ' "$legacy_file" 2>/dev/null
}

# 从 debian.sources（DEB822）中提取镜像源基础 URL，不存在时回退传统 sources.list
# 输出：镜像源基础 URL（不含路径）
# 返回：0 成功，1 未找到
extract_mirror_from_sources() {
  local sources_file="${DOCKER_SOURCES_DIR}/debian.sources" first_uri=""

  if [[ -f "$sources_file" && -r "$sources_file" ]]; then
    first_uri=$(awk '
      /^[[:space:]]*URIs:[[:space:]]+/ && !/^[[:space:]]*#/ {
        sub(/^[[:space:]]*URIs:[[:space:]]+/, "")
        if ($1 ~ /^https?:\/\//) {
          print $1
          exit
        }
      }
    ' "$sources_file" 2>/dev/null)
  else
    first_uri=$(_legacy_list_first_uri)
  fi

  [[ "$first_uri" =~ ^(https?://[^/]+) ]] || return 1
  echo "${BASH_REMATCH[1]}"
}

# 检测是否为 Debian 官方源
# 参数：$1 - 镜像源基础 URL
# 返回：0 表示是官方源，非 0 表示不是官方源
is_official_debian_source() {
  [[ "${1:-}" =~ ^https?://(deb\.debian\.org|ftp\.debian\.org) ]]
}

# 获取 Docker 镜像源（顺序由来源决定：cn 国内优先，global 官方优先）
# 返回：Docker 镜像源完整 URL（标准输出），日志输出到标准错误
get_docker_mirror() {
  local base_mirror="" fallback region c
  local -a candidates=() uniq=()
  local -A seen=()

  resolve_release_context
  region="$_DEBNAS_RESOLVED_REGION"

  base_mirror=$(extract_mirror_from_sources) || base_mirror=""
  if [[ -n "$base_mirror" ]]; then
    if is_official_debian_source "$base_mirror"; then
      base_mirror=""
    else
      base_mirror="${base_mirror}/docker-ce/linux/debian"
    fi
  fi

  if [[ "$region" == "cn" ]]; then
    [[ -n "$base_mirror" ]] && candidates+=("$base_mirror")
    for fallback in "${DOCKER_FALLBACK_MIRRORS[@]}"; do
      candidates+=("${fallback}/docker-ce/linux/debian")
    done
    candidates+=("$DOCKER_OFFICIAL_MIRROR")
  else
    candidates+=("$DOCKER_OFFICIAL_MIRROR")
    [[ -n "$base_mirror" ]] && candidates+=("$base_mirror")
    for fallback in "${DOCKER_FALLBACK_MIRRORS[@]}"; do
      candidates+=("${fallback}/docker-ce/linux/debian")
    done
  fi

  for c in "${candidates[@]}"; do
    [[ -n "${seen[$c]:-}" ]] && continue
    seen[$c]=1
    uniq+=("$c")
  done

  for c in "${uniq[@]}"; do
    if probe_url "${c}/dists/"; then
      if [[ "$c" == "$DOCKER_OFFICIAL_MIRROR" ]]; then
        log_info "使用 Docker 官方软件源"
      else
        local base="${c%/docker-ce/linux/debian}" mirror_name
        mirror_name=$(get_mirror_name "$base")
        if [[ "$mirror_name" == "$base" ]]; then
          log_info "使用镜像站：自定义镜像（${base}）"
        else
          log_info "使用镜像站：${mirror_name}（${base}）"
        fi
      fi
      echo "$c"
      return 0
    fi
  done

  log_error "Docker 官方源和镜像站均不可用，无法继续安装"
  return 1
}

# 安装 Docker 前置依赖（ca-certificates、curl；gpg 用于校验 Docker 公钥指纹）
install_docker_prerequisites() {
  log_detail "安装系统依赖"
  if ! apt_install_packages ca-certificates curl; then
    log_error "安装 Docker 前置依赖失败"
    return 1
  fi
  if ! command -v gpg &>/dev/null && ! apt_install_packages gnupg; then
    log_error "安装 gnupg 失败"
    return 1
  fi
}

# 写入 Docker APT 软件源（DEB822 格式，幂等）
# 参数：$1 - Docker 镜像源 URL
write_docker_apt_source() {
  local docker_mirror="$1"

  log_info "配置 Docker 软件源"

  # 旧格式文件（sources.list 格式）与 DEB822 重复：改名为 APT 会忽略的 .bak
  local old_docker_list="${DOCKER_SOURCES_DIR}/docker.list"
  if [[ -f "$old_docker_list" ]]; then
    local ts
    ts=$(printf '%(%Y%m%d%H%M%S)T' -1)
    if mv -- "$old_docker_list" "${old_docker_list}.${ts}.bak" 2>/dev/null; then
      log_detail "旧源文件已停用：docker.list.${ts}.bak"
    else
      log_warning "旧源文件无法停用：${old_docker_list}"
    fi
  fi

  # 使用 DEB822 格式写入软件源配置（幂等：内容未变则跳过）
  local codename
  codename=$(get_system_codename)
  local docker_sources_content="Types: deb"$'\n'"URIs: ${docker_mirror}"$'\n'"Suites: ${codename}"$'\n'"Components: stable"$'\n'"Signed-By: ${DOCKER_KEYRINGS_DIR}/docker.asc"
  local rc=0
  write_file_if_changed "${DOCKER_SOURCES_DIR}/docker.sources" "$docker_sources_content" || rc=$?
  if [[ $rc -eq 2 ]]; then
    log_error "写入 Docker 软件源失败"
    exit "${ERROR_GENERAL}"
  fi

  apt_update_safe
}

# 安装 Docker 软件包（已装则升级，未装则全新安装）
install_docker_packages() {
  log_info "安装 Docker 组件"
  if command -v docker &>/dev/null; then
    log_detail "$(docker --version)"
    # 已安装，尝试升级；同时补齐 buildx/compose 插件，避免已有 Docker 缺插件
    apt_update_safe
    apt_install_safe docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
  else
    # 全新安装
    apt_install_packages docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
  fi
}

# 将第一个常规用户添加到 docker 组
# 参数：$1 - 用户名（空则跳过）
# 说明：可在启动前设 DEBNAS_ADD_USER_TO_DOCKER=0 关闭（默认 1）
add_user_to_docker_group() {
  local first_user="$1"

  if ! env_get_bool DEBNAS_ADD_USER_TO_DOCKER "${DEBNAS_DEFAULT_ADD_USER_TO_DOCKER:-1}"; then
    log_detail "DEBNAS_ADD_USER_TO_DOCKER=0，跳过 docker 组"
  elif [[ -n "$first_user" ]]; then
    if id -nG "$first_user" 2>/dev/null | tr ' ' '\n' | grep -qx docker; then
      log_detail "${first_user} 已在 docker 组"
    else
      usermod -aG docker "$first_user"
      log_warning "已将用户 ${first_user} 加入 docker 组：docker 组成员等同于 root 权限（可挂载宿主机任意目录）"
    fi
  else
    log_detail "无普通用户，跳过 docker 组"
  fi
}

# ==================== 只读探测契约（docs/ARCHITECTURE.md §4.5） ====================

# 当前状态：一行 "状态码|说明"（只读、不联网）
module_status() {
  if pkg_is_installed docker-ce; then
    local ver
    ver=$(dpkg-query -W -f='${Version}' docker-ce 2>/dev/null) || ver=""
    ver="${ver#*:}"
    ver="${ver%%[-~]*}"
    if systemctl is-active --quiet docker 2>/dev/null; then
      echo "running|Docker ${ver:-CE} 运行中"
    else
      echo "warn|Docker ${ver:-CE} 已安装，Docker 服务未运行"
    fi
  elif command -v docker &>/dev/null; then
    echo "partial|检测到非官方渠道安装的 Docker（如 Debian 自带版本），执行时会安装 Docker CE"
  else
    echo "absent|未安装"
  fi
}

# 预演：每行 "类型|目标|备注"（只读：不探测镜像站、不 apt update）
module_plan() {
  local IFS=$' \n\t'
  local -a want=(ca-certificates curl) missing=()
  local pkg region
  resolve_release_context
  region="$_DEBNAS_RESOLVED_REGION"
  command -v gpg &>/dev/null || want+=(gnupg)
  if command -v docker &>/dev/null; then
    echo "info|Docker 组件|已安装 Docker，执行时更新软件包列表后尝试升级"
  else
    want+=(docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin)
  fi
  for pkg in "${want[@]}"; do
    pkg_is_installed "$pkg" || missing+=("$pkg")
  done
  [[ ${#missing[@]} -gt 0 ]] && echo "pkg|${missing[*]}|使用 apt 安装"

  if [[ "$region" == "cn" ]]; then
    echo "info|镜像站|执行时按系统软件源/国内镜像顺序探测，最后回退 Docker 官方源（需联网）"
  else
    echo "info|镜像站|执行时优先 Docker 官方源，不可用再尝试国内镜像（需联网）"
  fi
  echo "write|${DOCKER_KEYRINGS_DIR}/docker.asc|下载签名公钥，指纹校验通过后原子替换（内容未变则跳过）"
  if [[ -f "${DOCKER_SOURCES_DIR}/docker.list" ]]; then
    echo "write|${DOCKER_SOURCES_DIR}/docker.list|旧格式软件源改名为同目录 .bak 停用"
  fi
  echo "write|${DOCKER_SOURCES_DIR}/docker.sources|新格式 Docker 软件源（内容未变则跳过），随后更新软件包列表"
  echo "service|Docker 服务|启动并设为开机自启"

  local first_user
  first_user=$(get_primary_user)
  if [[ -n "$first_user" ]] && env_get_bool DEBNAS_ADD_USER_TO_DOCKER "${DEBNAS_DEFAULT_ADD_USER_TO_DOCKER:-1}"; then
    echo "user|${first_user}|加入 docker 组"
    echo "risk|docker 组|docker 组成员等同 root 权限（可在执行前设 DEBNAS_ADD_USER_TO_DOCKER=0 跳过）"
  fi
  if systemctl is-active --quiet firewalld 2>/dev/null; then
    echo "risk|防火墙|容器发布的端口由 Docker 自行放行，不受防火墙 public 区限制"
  fi
}

# ==================== 主入口 ====================

main() {
  local docker_mirror
  docker_mirror=$(get_docker_mirror) || {
    log_error "无法获取 Docker 软件源"
    exit "${ERROR_DEPENDENCY}"
  }

  local first_user
  first_user=$(get_primary_user)

  install_docker_prerequisites

  log_info "检查软件源签名密钥"
  keyring_install_verified "${docker_mirror}/gpg" "$DOCKER_GPG_FINGERPRINT" "${DOCKER_KEYRINGS_DIR}/docker.asc" \
    --label Docker || exit "${ERROR_DEPENDENCY}"

  write_docker_apt_source "$docker_mirror"

  install_docker_packages

  service_ensure docker started
  service_ensure docker enabled

  add_user_to_docker_group "$first_user"

  local ver
  ver=$(docker --version 2>/dev/null) || ver=""
  [[ "$ver" =~ [0-9]+\.[0-9]+\.[0-9]+ ]] && ver="${BASH_REMATCH[0]}" || ver=""
  [[ -n "$ver" ]] && log_info "Docker 版本：${ver}"
}

# 契约守卫：DEBNAS_MODULE_ACTION=status|plan 时只加载函数供只读探测，不执行 main（docs/ARCHITECTURE.md §4.5）
if [[ "${DEBNAS_MODULE_ACTION:-run}" == "run" ]]; then main "$@"; fi
