#!/bin/bash
# 功能：APT 操作封装模块
# 说明：提供安全的 apt update/install/remove 操作，内置锁等待和防重复机制

set -euo pipefail
IFS=$'\n\t'

# 依赖: core/logging.sh（由 bootstrap-core.sh 加载）

# ==================== 常量定义 ====================

# APT 锁文件路径
readonly _APT_LISTS_LOCK="/var/lib/apt/lists/lock"
readonly _APT_ARCHIVES_LOCK="/var/cache/apt/archives/lock"
readonly _APT_FRONTEND_LOCK="/var/lib/dpkg/lock-frontend"

# 锁等待超时（秒）；环境变量非法时回退默认值，避免算术求值报错
_apt_lock_timeout="${APT_LOCK_TIMEOUT:-300}"
[[ "$_apt_lock_timeout" =~ ^[0-9]+$ ]] || _apt_lock_timeout=300
readonly APT_LOCK_TIMEOUT="$_apt_lock_timeout"

# 软件源路径（测试可覆盖）：用于计算"源是否变化"的签名
readonly _APT_SOURCES_LIST="${DEBNAS_APT_SOURCES_LIST:-/etc/apt/sources.list}"
readonly _APT_SOURCES_DIR="${DEBNAS_APT_SOURCES_DIR:-/etc/apt/sources.list.d}"

# 本进程内最近一次成功 apt update 时的软件源签名（源文件变化后自动失效）
_DEBNAS_APT_UPDATED_SIG=""

# ==================== 内部函数 ====================

# 检查 APT 锁是否可用
# 参数：无
# 返回：0 表示可用，1 表示被锁定
_apt_lock_available() {
  if command -v fuser &>/dev/null; then
    # 使用 fuser 检查锁文件是否被占用
    if fuser "${_APT_LISTS_LOCK}" &>/dev/null || \
       fuser "${_APT_ARCHIVES_LOCK}" &>/dev/null || \
       fuser "${_APT_FRONTEND_LOCK}" &>/dev/null; then
      return 1
    fi
  else
    # 无 fuser 时不要用 flock 探测：apt/dpkg 用的是 fcntl 锁，flock 永远能拿到，
    # 会误判“锁可用”。改为直接放行，由 apt 的 DPkg::Lock::Timeout 兜底等待。
    return 0
  fi
  return 0
}

# ==================== 公共接口 ====================

# 等待 APT 锁释放
# 参数：$1 - 超时秒数（可选，默认 APT_LOCK_TIMEOUT）
# 返回：0 成功获取锁，1 超时
# shellcheck disable=SC2120  # 超时参数可选，库内调用用默认值
apt_wait_for_lock() {
  local timeout="${1:-$APT_LOCK_TIMEOUT}"
  local elapsed=0
  local interval=5

  if _apt_lock_available; then
    return 0
  fi

  log_info "正在等待 APT 锁（最长 ${timeout} 秒）"

  while (( elapsed < timeout )); do
    sleep "$interval"
    elapsed=$(( elapsed + interval ))

    if _apt_lock_available; then
      log_detail "APT 锁已释放"
      return 0
    fi

    if (( elapsed % 30 == 0 )); then
      log_info "仍在等待 APT 锁（已等待 ${elapsed} 秒）"
    fi
  done

  log_error "等待 APT 锁超时（${timeout} 秒）"
  return 1
}

# 软件源签名：文件路径 + cksum（校验和 + 字节数）；内容或文件集变化都会得到不同签名
# 输出：签名串（没有任何源文件时为空，此时不做进程内去重）
_apt_sources_sig() {
  local f sig=""
  for f in "$_APT_SOURCES_LIST" "$_APT_SOURCES_DIR"/*; do
    [[ -f "$f" ]] || continue
    sig+="${f}:$(cksum < "$f" 2>/dev/null);"
  done
  printf '%s' "$sig"
}

# 安全执行 apt update（跨进程互斥 + 锁等待 + 直接执行 + 进程内去重）
# 参数：无
# 返回：0 成功，1 失败
# 去重：同一进程内源文件未变化时跳过重复更新；源文件被改写（如本模块刚写入新源）后签名变化，会重新更新
# 并发：多个 DebNAS 定时任务（如 sys-patches 与 auto-updates）可能同时触发 apt update，
#       fuser 探测存在检查-启动竞态，先拿到锁的 apt 会让另一个直接报锁冲突失败；
#       因此整个更新过程在 DebNAS 的 flock 互斥锁（apt-update）内串行执行，后到者等待后继续。
apt_update_safe() {
  local sig lock_fd="" rc=0
  local -a apt_q=()
  sig=$(_apt_sources_sig)
  if [[ -n "$sig" && "$_DEBNAS_APT_UPDATED_SIG" == "$sig" ]]; then
    log_detail "软件包列表本进程内已更新，跳过"
    return 0
  fi

  if declare -F lock_acquire &>/dev/null; then
    if ! lock_acquire "apt-update" lock_fd --timeout "$APT_LOCK_TIMEOUT"; then
      log_error "等待 APT 更新互斥锁超时（${APT_LOCK_TIMEOUT} 秒）"
      return 1
    fi
  fi

  if ! apt_wait_for_lock; then
    rc=1
  else
    log_info "更新软件包列表"
    # 终端：-q 保留 Get/Hit 活动行（感知未卡住）；输出被重定向/写日志：-qq 保持日志干净
    apt_q=(-qq)
    [[ -t 2 ]] && apt_q=(-q)
    if DEBIAN_FRONTEND=noninteractive apt -o "DPkg::Lock::Timeout=${APT_LOCK_TIMEOUT}" update "${apt_q[@]}" >&2; then
      _DEBNAS_APT_UPDATED_SIG="$sig"
      log_detail "软件包列表已更新"
    else
      log_error "更新软件包列表失败"
      rc=1
    fi
  fi

  if declare -F lock_release &>/dev/null; then
    lock_release "$lock_fd"
  fi
  return "$rc"
}

# 智能安装软件包（过滤已装包 + apt update 去重 + 锁等待）
# 参数：$@ - 包名列表
# 返回：0 成功，1 失败
# 说明：先检测哪些包未安装，只安装缺失的包；全部已装则直接返回
apt_install_packages() {
  local IFS=' '  # 日志中 "${arr[*]}" 以空格连接包名（全局 IFS 首字符是换行）
  if [[ $# -eq 0 ]]; then
    return 0
  fi

  local -a to_install=()
  local pkg
  for pkg in "$@"; do
    # 只认 dpkg 状态 installed（仅剩配置文件/half-configured 不算已安装）
    if ! pkg_is_installed "$pkg"; then
      to_install+=("$pkg")
    fi
  done

  if [[ ${#to_install[@]} -eq 0 ]]; then
    log_detail "软件包已是最新：$*"
    return 0
  fi

  # 先刷新列表（短操作，一行提示），再安装（长操作，apt 进度整段透传）
  apt_update_safe || log_warning "软件包列表更新失败，使用现有缓存继续安装"
  log_info "安装软件包：${to_install[*]}"
  apt_install_safe "${to_install[@]}"
}

# 软件包是否已安装（只认 dpkg 状态 installed；已卸载仅剩配置文件的不算）
# 说明：只读查询，不打日志，供 module_status / module_plan 使用（替代各模块自写的 _xx_pkg_installed）
# 参数：$1 - 包名（单个）
# 返回：0 已安装，1 未安装或查询失败
pkg_is_installed() {
  local pkg="${1:?pkg_is_installed: 缺少包名}" status=""
  status=$(dpkg-query -W -f='${db:Status-Status}' "$pkg" 2>/dev/null) || return 1
  [[ "$status" == "installed" ]]
}

# 安全安装软件包（锁等待 + 错误提示）
# 参数：$@ - 包名列表
# 返回：0 成功，1 失败
apt_install_safe() {
  local IFS=' '  # 日志中 "${arr[*]}" 以空格连接包名（全局 IFS 首字符是换行）
  if [[ $# -eq 0 ]]; then
    log_error "未指定要安装的软件包"
    return 1
  fi

  local -a packages=("$@")
  local -a apt_opts=(-y)

  # 等待锁释放
  if ! apt_wait_for_lock; then
    return 1
  fi

  log_detail "执行：apt install ${packages[*]}"
  # 系统命令输出直接透传：安装可能需要数十秒，apt 的下载/解包进度必须实时可见
  if DEBIAN_FRONTEND=noninteractive apt -o "DPkg::Lock::Timeout=${APT_LOCK_TIMEOUT}" install "${apt_opts[@]}" "${packages[@]}" >&2; then
    log_detail "软件包已就绪：${packages[*]}"
    return 0
  fi
  log_error "${packages[*]} 安装失败"
  log_error "请检查软件源，或手动执行：apt install ${packages[*]}"
  return 1
}

# 安全卸载软件包（锁等待 + 清理）
# 参数：$@ - 包名列表
# 返回：0 成功，1 失败
# 选项：通过环境变量控制行为
#   APT_REMOVE_PURGE=1  同时清除配置文件（默认启用）
apt_remove_safe() {
  local IFS=' '  # 日志中 "${arr[*]}" 以空格连接包名（全局 IFS 首字符是换行）
  if [[ $# -eq 0 ]]; then
    log_error "未指定要卸载的软件包"
    return 1
  fi

  local -a packages=("$@")
  local action="remove"

  # 默认 purge 模式（清除配置文件）；非 0/1 的环境值回退为默认
  local purge="${APT_REMOVE_PURGE:-1}"
  [[ "$purge" =~ ^[01]$ ]] || purge=1
  if [[ "$purge" -eq 1 ]]; then
    action="purge"
  fi

  # 等待锁释放
  if ! apt_wait_for_lock; then
    return 1
  fi

  log_info "卸载软件包：${packages[*]}"
  if DEBIAN_FRONTEND=noninteractive apt -o "DPkg::Lock::Timeout=${APT_LOCK_TIMEOUT}" "${action}" -y "${packages[@]}" >&2; then
    log_success "${packages[*]} 已卸载"

    # 自动清理不再需要的依赖
    apt autoremove -y >/dev/null || true
    return 0
  else
    log_error "卸载失败：${packages[*]}"
    return 1
  fi
}

# ==================== 软件源（DEB822）渲染与写入 ====================

# 软件源文件路径（测试可覆盖）
readonly APT_DEB822_FILE="${DEBNAS_APT_DEB822_FILE:-${_APT_SOURCES_DIR}/debian.sources}"
readonly APT_LEGACY_LIST_FILE="${_APT_SOURCES_LIST}"

# 本次运行停用传统 sources.list 的记录（改名 .bak，调用方失败时据此恢复）
_APT_SOURCE_LEGACY_MOVED=0
_APT_SOURCE_LEGACY_BAK=""

# 系统跟随的套件类型：stable | testing | sid
# 参数：$1 - 系统代号
# 输出：stable|testing|sid
# 说明：testing 与 sid 的 os-release 都只写下一版代号（如 forky），代号本身区分不了；
#       <代号>/sid 表示开发版：现有源已指向 sid/unstable（或代号就是 sid）按 sid，否则按 testing
_apt_source_suite_kind() {
  local codename="${1:-}" version_file="${DEBNAS_DEBIAN_VERSION_FILE:-/etc/debian_version}" v=""
  case "$codename" in
    sid) echo "sid"; return 0 ;;
    testing) echo "testing"; return 0 ;;
  esac
  [[ -r "$version_file" ]] && { v=$(< "$version_file"); } 2>/dev/null
  v="${v%%$'\n'*}"
  if [[ "${v}" != */sid ]]; then
    echo "stable"
    return 0
  fi
  if grep -qsE '^[[:space:]]*Suites:.*(^|[[:space:]:])(sid|unstable)([[:space:]]|$)|^[[:space:]]*deb(-src)?[[:space:]].*[[:space:]](sid|unstable)([[:space:]]|$)' \
    "$APT_DEB822_FILE" "$APT_LEGACY_LIST_FILE"; then
    echo "sid"
  else
    echo "testing"
  fi
}

# 生成 DEB822 格式的软件源配置
# 参数：$1 - 镜像站根地址；$2 - 系统代号（可选，默认取当前系统）
# 输出：DEB822 配置内容（stdout）
# 返回：0 成功，1 无法识别系统代号
apt_source_render() {
  local mirror="${1:-}" codename="${2:-}" kind suites
  if [[ -z "$mirror" ]]; then
    log_error "apt_source_render: 缺少镜像站地址"
    return 1
  fi
  mirror="${mirror%/}"
  [[ -n "$codename" ]] || codename=$(get_system_codename 2>/dev/null) || codename=""
  if [[ -z "$codename" ]]; then
    log_error "无法识别系统代号，无法生成软件源"
    return 1
  fi
  kind=$(_apt_source_suite_kind "$codename")
  case "$kind" in
    sid) suites="sid" ;;
    testing) suites="${codename} ${codename}-updates" ;;
    *) suites="${codename} ${codename}-updates ${codename}-backports" ;;
  esac

  cat <<EOF
# Standard Repository
Types: deb
URIs: ${mirror}/debian
Suites: ${suites}
Components: main contrib non-free non-free-firmware
Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg
EOF

  # sid 无安全更新仓库；testing 有 -security
  [[ "${kind}" != "sid" ]] || return 0

  cat <<EOF

# Security Repository
Types: deb
URIs: ${mirror}/debian-security
Suites: ${codename}-security
Components: main contrib non-free non-free-firmware
Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg
EOF
}

# 停用传统 sources.list（与 DEB822 重复会导致 APT 重复拉取）
# 返回：0 已停用（改名 .bak，APT 忽略该后缀），1 失败（原件保留）
_apt_source_disable_legacy() {
  local file="$APT_LEGACY_LIST_FILE" dest
  [[ -f "$file" ]] || return 0
  dest="${file}.$(printf '%(%Y%m%d%H%M%S)T' -1).bak"
  if mv -- "$file" "$dest"; then
    _APT_SOURCE_LEGACY_MOVED=1
    _APT_SOURCE_LEGACY_BAK="$dest"
    log_detail "已停用 ${file} 并改名为 ${dest}"
    return 0
  fi
  log_error "无法停用 ${file}"
  return 1
}

# 写入软件源（幂等）并停用重复的传统 sources.list
# 参数：$1 - 镜像站根地址；$2 - 系统代号（可选）
# 返回：0 已写入，1 内容未变化，2 写入或停用旧源失败
apt_source_write() {
  local mirror="${1:-}" codename="${2:-}" content="" rc=0 legacy_moved=0
  if [[ -z "$mirror" ]]; then
    log_error "apt_source_write: 缺少镜像站地址"
    return 2
  fi
  content=$(apt_source_render "$mirror" "$codename") || return 2
  write_file_if_changed "$APT_DEB822_FILE" "$content" || rc=$?
  case "$rc" in
    0|1) ;;
    *) return 2 ;;
  esac
  if [[ -f "$APT_LEGACY_LIST_FILE" ]]; then
    _apt_source_disable_legacy || return 2
    legacy_moved=1
  fi
  # DEB822 内容未变但本次停用了旧源，也算发生了实际变更，调用方需要刷新包列表。
  if [[ "$rc" -eq 1 && "$legacy_moved" -eq 1 ]]; then
    return 0
  fi
  return "$rc"
}

# DEB822 文件第一个启用段落的指定字段值（跳过注释与 Enabled: no 的段落）
# 参数：$1 - 字段名（小写）；$2 - 文件（可选）
apt_source_deb822_field() {
  local key="${1:-}" file="${2:-$APT_DEB822_FILE}"
  [[ -n "$key" && -r "$file" ]] || return 0
  awk -v k="$key" '
    function flush() {
      if (!done && inblock && !disabled && value != "") { print value; done = 1; exit }
    }
    /^[[:space:]]*#/ { next }
    /^[[:space:]]*$/ { flush(); inblock = 0; disabled = 0; value = ""; next }
    {
      low = tolower($0)
      if (!inblock) { inblock = 1; disabled = 0; value = "" }
      if (low ~ /^enabled:[[:space:]]*no([[:space:]]|$)/) { disabled = 1; next }
      if (index(low, k ":") == 1) {
        line = $0
        sub(/^[^:]*:[[:space:]]*/, "", line)
        value = line
      }
    }
    END { flush() }' "$file" 2>/dev/null || true
}

# 传统 sources.list 中第一条生效 deb 行的 URI（无则输出空）
# 参数：$1 - 文件（可选）
apt_source_legacy_uri() {
  local file="${1:-$APT_LEGACY_LIST_FILE}"
  [[ -r "$file" ]] || return 0
  awk '/^[[:space:]]*deb[[:space:]]/ {
         for (i = 2; i <= NF; i++) if ($i ~ /^[a-z]+:\/\//) { print $i; exit }
       }' "$file" 2>/dev/null || true
}

# 判断当前 DEB822 主软件源是否已满足模块默认配置（供依赖就绪判定）：
# 首个启用的源段落包含 URIs 与 Suites，套件包含当前系统代号；stable 还需包含 ${codename}-backports
# （Cockpit 347+ 依赖 backports），sid 接受 sid/unstable，testing 只需系统代号。
# 参数：$1 - DEB822 文件路径（可选，默认 APT_DEB822_FILE）
# 返回：0 已就绪，1 未就绪或无法读取
apt_source_ready() {
  local file="${1:-${APT_DEB822_FILE:-}}"
  [[ -n "$file" && -r "$file" ]] || return 1
  declare -F apt_source_deb822_field &>/dev/null || return 1
  declare -F get_system_codename &>/dev/null || return 1
  local uri suites codename kind suite has_base=0 has_backports=0
  uri=$(apt_source_deb822_field uris "$file" 2>/dev/null) || uri=""
  [[ -n "$uri" ]] || return 1
  suites=$(apt_source_deb822_field suites "$file" 2>/dev/null) || suites=""
  [[ -n "$suites" ]] || return 1
  codename=$(get_system_codename 2>/dev/null) || codename=""
  [[ -n "$codename" ]] || return 1
  kind=$(_apt_source_suite_kind "$codename")
  local -a tokens=()
  # 全局 IFS 是换行/制表符；套件列表以空格分隔，必须显式按空格拆分
  IFS=' ' read -ra tokens <<< "$suites"
  if [[ "$kind" == "sid" ]]; then
    for suite in "${tokens[@]}"; do
      [[ "$suite" == "sid" || "$suite" == "unstable" ]] && return 0
    done
    return 1
  fi
  for suite in "${tokens[@]}"; do
    [[ "$suite" == "$codename" ]] && has_base=1
    [[ "$suite" == "${codename}-backports" ]] && has_backports=1
  done
  [[ "$has_base" -eq 1 ]] || return 1
  [[ "$kind" != "stable" || "$has_backports" -eq 1 ]]
}

# 当前生效的镜像站根地址（去掉 /debian 与 /debian-security 后缀），未配置时输出空
apt_source_current_mirror() {
  local uri=""
  uri=$(apt_source_deb822_field uris "$APT_DEB822_FILE")
  [[ -n "$uri" ]] || uri=$(apt_source_legacy_uri "$APT_LEGACY_LIST_FILE")
  [[ -n "$uri" ]] || return 0
  uri="${uri%% *}"
  uri="${uri%/}"
  uri="${uri%/debian-security}"
  uri="${uri%/debian}"
  printf '%s' "$uri"
}

# 镜像站显示名：接受镜像根地址或带 /debian、/debian-security 的 URI
# 参数：$1 - URI 或根地址
apt_source_mirror_label() {
  local uri="${1:-}" base name
  uri="${uri%/}"
  [[ -n "$uri" ]] || return 0
  base="${uri%/debian-security}"
  base="${base%/debian}"
  name=$(get_mirror_name "$base" 2>/dev/null) || name="$base"
  if [[ "$base" == "$APT_OFFICIAL_MIRROR" || "$base" == "http://deb.debian.org" ]]; then
    name="$APT_OFFICIAL_MIRROR_NAME"
  fi
  printf '%s' "${name:-$uri}"
}
