#!/bin/bash
# 功能：统一 URL 配置库
# 说明：统一管理软件源、镜像站、服务端点等 URL 配置，供各模块引用
# 依赖：Bash 4.0 或更高版本（需要关联数组支持）

set -euo pipefail
IFS=$'\n\t'

# 防重复 source：下方数组为 readonly，重复执行会在 set -e 下失败
if [[ -n "${_DEBNAS_URLS_LOADED:-}" ]]; then
  return 0
fi
_DEBNAS_URLS_LOADED=1

# ==================== 通用镜像站配置（基础数据） ====================

# 预置镜像站按来源分类：URL=中文名称
# 排序规则（菜单展示顺序）：
#   1. 分类顺序：Debian 官方源 → 高校/教育网源 → 商业源
#   2. 分类内按镜像站名称的汉语拼音升序排列；拼音相同时按名称全角字符顺序
#   3. 数组顺序即展示顺序，运行期不重新排序（新增条目须按拼音插入）
# 其它说明：
#   - 使用 = 作为分隔符而非 |，避免与 URL 查询参数中的 | 字符冲突
#   - 清单内的镜像站均同时提供 Debian 与 docker-ce 仓库（2026-11-27 实测），
#     手动指定 apt 镜像后 docker-ce 仍能跟随同一镜像站（见 modules/docker-ce.sh）
readonly -a APT_MIRROR_ACADEMIC=(
  "https://mirrors.pku.edu.cn=北京大学开源镜像站"
  "https://mirrors.bfsu.edu.cn=北京外国语大学开源镜像站"
  "https://mirrors.hust.edu.cn=华中科技大学开源镜像站"
  "https://mirrors.sustech.edu.cn=南方科技大学开源镜像站"
  "https://mirrors.nju.edu.cn=南京大学开源镜像站"
  "https://mirrors.tuna.tsinghua.edu.cn=清华大学开源软件镜像站"
  "https://mirrors.sjtug.sjtu.edu.cn=上海交通大学开源镜像站"
  "https://mirrors.cernet.edu.cn=校园网联合镜像站"
  "https://mirrors.zju.edu.cn=浙江大学开源镜像站"
  "https://mirrors.ustc.edu.cn=中国科学技术大学开源软件镜像站"
)
readonly -a APT_MIRROR_COMMERCIAL=(
  "https://mirrors.aliyun.com=阿里云开源镜像站"
  "https://mirrors.huaweicloud.com=华为云开源镜像站"
  "https://mirrors.cloud.tencent.com=腾讯云开源镜像站"
  "https://mirrors.163.com=网易开源镜像站"
)

# 自动探测候选（顺序固定）：一键部署按此顺序探测，全部提供 Debian 与 docker-ce 仓库
# shellcheck disable=SC2034  # 被 modules/sources.sh、modules/sys-check.sh 使用
readonly -a APT_MIRRORS=(
  "https://mirrors.cernet.edu.cn"
  "https://mirrors.tuna.tsinghua.edu.cn"
  "https://mirrors.ustc.edu.cn"
  "https://mirrors.aliyun.com"
  "https://mirrors.huaweicloud.com"
)

# 初始化镜像站数据结构（幂等：重复调用直接返回，避免 readonly 重复赋值）
# 设计说明：将分类清单解析为数组和关联数组，实现 O(1) 时间复杂度的 URL 到名称映射
init_mirror_data() {
  local mirror_entry mirror_url mirror_name

  [[ -n "${_DEBNAS_MIRRORS_READY:-}" ]] && return 0
  declare -g -A MIRROR_NAMES=()
  declare -g -a MIRRORS=()

  for mirror_entry in "${APT_MIRROR_ACADEMIC[@]}" "${APT_MIRROR_COMMERCIAL[@]}"; do
    mirror_url="${mirror_entry%%=*}"
    mirror_name="${mirror_entry#*=}"
    MIRRORS+=("$mirror_url")
    MIRROR_NAMES["$mirror_url"]="$mirror_name"
  done
  readonly -a MIRRORS
  readonly -A MIRROR_NAMES
  _DEBNAS_MIRRORS_READY=1
}

# 顶层初始化：只构建内存数组、不写文件（MIRROR_NAMES 依赖它）
init_mirror_data

# ==================== Debian APT 镜像源配置 ====================

# shellcheck disable=SC2034  # 被 modules/sources.sh、modules/sys-check.sh 使用
readonly APT_OFFICIAL_MIRROR="https://deb.debian.org"
# shellcheck disable=SC2034  # 被 modules/sources.sh、modules/sys-check.sh 使用
readonly APT_OFFICIAL_MIRROR_NAME="Debian 官方"

# ==================== Docker 镜像源配置 ====================

# Docker 官方下载地址（用于安装 Docker）
# shellcheck disable=SC2034  # 被 modules/docker-ce.sh 使用
readonly DOCKER_OFFICIAL_MIRROR="https://download.docker.com/linux/debian"
# 兜底镜像站（与 apt 自动候选一致，全部提供 docker-ce 仓库）
# shellcheck disable=SC2034  # 被 modules/docker-ce.sh 使用
readonly -a DOCKER_FALLBACK_MIRRORS=("${APT_MIRRORS[@]}")

# Docker 镜像加速地址（用于配置 daemon.json 的 registry-mirrors）
# shellcheck disable=SC2034  # 被 modules/docker-mirror.sh 使用
readonly -a DOCKER_REGISTRY_MIRRORS=(
  "https://docker.m.ixdev.cn"
  "https://docker.1ms.run"
  "https://docker.1panel.live"
)

# ==================== 公共接口函数 ====================

# 根据镜像站 URL 获取中文名称
# 设计说明：使用关联数组实现 O(1) 查找，性能优于循环遍历
get_mirror_name() {
  local mirror_url="$1"
  printf '%s\n' "${MIRROR_NAMES[$mirror_url]:-$mirror_url}"
}

# ==================== 网络探测函数 ====================

# 探测 URL 连通性（通用函数）
# 参数：$1 - 探测目标 URL
# 返回：0 表示可达，1 表示不可达
probe_url() {
  local target_url="$1"
  [[ "$target_url" =~ ^https?://[^/?#[:space:]]+ ]] || return 1

  if command -v curl &>/dev/null; then
    curl -fsSL --head --max-time 5 --connect-timeout 5 \
      -o /dev/null -- "${target_url}" 2>/dev/null
  elif command -v wget &>/dev/null; then
    wget --spider --quiet --timeout=5 --tries=1 \
      -- "${target_url}" 2>/dev/null
  else
    return 1
  fi
}
