#!/bin/bash
# @module: docker-mirror
# @name: 配置镜像加速
# @category: 容器管理
# @depends: docker
# @depend_modules: docker-ce
# @version: 1.0.0
# @order: 51
# 功能：为 Docker 配置镜像加速地址（cn 来源多源合并；global 来源不追加国内默认值）

set -euo pipefail
IFS=$'\n\t'

# 加载公共模块，确保依赖函数和常量可用
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${SCRIPT_DIR}/lib/bootstrap.sh"

# 从统一配置库获取 Docker 镜像加速地址（cn 来源下的默认值）
DOCKER_REGISTRY_DEFAULTS=("${DOCKER_REGISTRY_MIRRORS[@]}")
# 本次生效的列表与来源：env（显式覆盖）| cn（默认国内加速）| global（不追加）
DM_MIRRORS=()
DM_MIRRORS_SOURCE=""
DM_REGION=""
DM_ENV_MIRRORS=()

DAEMON_JSON="/etc/docker/daemon.json"

# 解析 DEBNAS_DOCKER_REGISTRY_MIRRORS（逗号/空白分隔），逐项校验 http(s)
# 输出：DM_ENV_MIRRORS；返回：0 成功，1 含非法地址
_dm_env_mirrors() {
  local raw="${DEBNAS_DOCKER_REGISTRY_MIRRORS:-}" m
  local IFS=$' \t\n'
  local -a out=()
  raw="${raw//,/ }"
  for m in $raw; do
    if [[ ! "$m" =~ ^https?://[^/?#[:space:]]+(/[^[:space:]]*)?$ ]] \
      || [[ "$m" == *'"'* ]] || [[ "$m" == *"'"* ]] || [[ "$m" == *'\'* ]]; then
      log_error "DEBNAS_DOCKER_REGISTRY_MIRRORS 含非法地址：${m}"
      return 1
    fi
    out+=("$m")
  done
  DM_ENV_MIRRORS=("${out[@]}")
}

# 计算本次生效的镜像列表：显式环境变量 > cn 默认列表 > global 空列表
# 输出：DM_MIRRORS、DM_MIRRORS_SOURCE、DM_REGION；返回：0 成功，1 环境变量非法
_dm_effective_mirrors() {
  DM_MIRRORS=()
  DM_MIRRORS_SOURCE=""
  DM_REGION=""
  if [[ -n "${DEBNAS_DOCKER_REGISTRY_MIRRORS:-}" ]]; then
    _dm_env_mirrors || return 1
    DM_MIRRORS=("${DM_ENV_MIRRORS[@]}")
    DM_MIRRORS_SOURCE="env"
    return 0
  fi
  if declare -F resolve_release_context &>/dev/null; then
    resolve_release_context
    DM_REGION="$_DEBNAS_RESOLVED_REGION"
  else
    DM_REGION="${DEBNAS_REGION:-${DEBNAS_DEFAULT_REGION:-cn}}"
  fi
  if [[ "$DM_REGION" == "cn" ]]; then
    DM_MIRRORS=("${DOCKER_REGISTRY_DEFAULTS[@]}")
    DM_MIRRORS_SOURCE="cn"
  else
    DM_MIRRORS_SOURCE="global"
  fi
  return 0
}

# 转义 JSON 字符串中的反斜杠、双引号和控制字符。
_dm_json_escape() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  s="${s//$'\n'/\\n}"
  s="${s//$'\r'/\\r}"
  s="${s//$'\t'/\\t}"
  printf '%s' "$s"
}

# 将 Bash 数组转换为 JSON 数组字符串；所有值先做 JSON 字符串转义。
array_to_json_array() {
  local out="[" sep="" m
  for m in "$@"; do
    out+="${sep}"$'\n'"    \"$(_dm_json_escape "$m")\""
    sep=","
  done
  printf '%s\n  ]\n' "$out"
}

# daemon.json 是否"空"：不存在、为空或只含空白（按空对象处理，直接新建）
_dm_json_blank() {
  [[ ! -s "$DAEMON_JSON" ]] && return 0
  [[ -r "$DAEMON_JSON" ]] || return 1
  ! grep -q '[^[:space:]]' "$DAEMON_JSON" 2>/dev/null
}

# 合并并去重 registry-mirrors，优先保留已有配置，返回最终 JSON 内容
# 说明：
#   - 只合并 daemon.json 中 "registry-mirrors" 键，不再把 proxies 等其他 URL 误当镜像源
#   - 已有 daemon.json 一律用 jq 解析合并，保留 data-root 等其他配置项；
#     JSON 不合法或无法解析时返回失败，绝不整体覆盖用户配置
build_merged_daemon_json() {
  local new_mirrors=("$@")

  log_info "构建 Docker 镜像加速配置"

  if _dm_json_blank; then
    log_warning "配置文件 $DAEMON_JSON 不存在或为空（含只有空白），将创建新文件"
    local mirrors_json
    mirrors_json=$(array_to_json_array "${new_mirrors[@]}")
    printf '{\n  "registry-mirrors": %s\n}\n' "$mirrors_json"
    return 0
  fi

  if ! command -v jq &>/dev/null && ! apt_install_packages jq >&2; then
    log_error "缺少 jq，无法安全合并已有的 $DAEMON_JSON，已跳过（未修改）"
    return 1
  fi

  # 已有镜像在前、新镜像追加在后，按首次出现去重（不排序）
  if ! jq --indent 2 '
    if type != "object" then error("daemon.json 顶层不是对象") else . end
    | .["registry-mirrors"] = (((.["registry-mirrors"] // []) + $ARGS.positional)
        | reduce .[] as $m ([]; if index([$m]) != null then . else . + [$m] end))
  ' "$DAEMON_JSON" --args "${new_mirrors[@]}"; then
    log_error "$DAEMON_JSON 不是合法 JSON，已跳过（未修改），请手动修正后重试"
    return 1
  fi
}

# ==================== 只读探测契约（docs/ARCHITECTURE.md §4.5） ====================

# 输出 daemon.json 中已配置的 registry-mirrors（每行一个；无 jq 时按文本粗略提取）
_dm_configured_mirrors() {
  [[ -r "$DAEMON_JSON" ]] || return 0
  if command -v jq &>/dev/null; then
    jq -r '(.["registry-mirrors"] // [])[]? | strings' "$DAEMON_JSON" 2>/dev/null || true
  else
    tr -d '\n' < "$DAEMON_JSON" 2>/dev/null \
      | grep -o '"registry-mirrors"[[:space:]]*:[[:space:]]*\[[^]]*\]' \
      | grep -o '"[a-z]*://[^"]*"' | tr -d '"' || true
  fi
}

# daemon.json 是否为合法 JSON 对象；无 jq 时做粗略结构检查（首 { 尾 }），
# 默认不再把“无法判断”当成合法
_dm_json_valid() {
  if command -v jq &>/dev/null; then
    jq -e 'type == "object"' "$DAEMON_JSON" &>/dev/null
    return
  fi
  [[ -r "$DAEMON_JSON" ]] || return 1
  local content=""
  content=$(< "$DAEMON_JSON") || return 1
  [[ "$content" =~ ^[[:space:]]*\{ && "$content" =~ \}[[:space:]]*$ ]]
}

# DebNAS 加速源中尚未配置的（每行一个）
_dm_missing_mirrors() {
  local m
  local -A have=()
  while IFS= read -r m; do
    [[ -n "$m" ]] && have[$m]=1
  done < <(_dm_configured_mirrors)
  for m in "${DM_MIRRORS[@]}"; do
    [[ -n "${have[$m]:-}" ]] || printf '%s\n' "$m"
  done
}

# 当前状态：一行 "状态码|说明"
module_status() {
  local n_all=0 n_missing=0 total=0
  local -a configured=() missing=()
  if ! command -v docker &>/dev/null; then
    echo "absent|未安装 Docker"
    return 0
  fi
  if ! _dm_effective_mirrors; then
    echo "warn|DEBNAS_DOCKER_REGISTRY_MIRRORS 含非法地址"
    return 0
  fi
  total=${#DM_MIRRORS[@]}

  # 国际来源：不追加国内默认值，只报告用户已有配置
  if [[ "$DM_MIRRORS_SOURCE" == "global" ]]; then
    if _dm_json_blank || [[ ! -r "$DAEMON_JSON" ]]; then
      echo "absent|国际来源下未启用默认加速"
      return 0
    fi
    mapfile -t configured < <(_dm_configured_mirrors | grep .)
    n_all=${#configured[@]}
    if [[ $n_all -eq 0 ]]; then
      echo "absent|国际来源下未启用默认加速"
    else
      echo "applied|已保留用户配置的 ${n_all} 个镜像加速地址（国际来源不追加默认值）"
    fi
    return 0
  fi

  if _dm_json_blank; then
    echo "absent|未配置镜像加速（无 ${DAEMON_JSON} 或内容为空）"
    return 0
  fi
  if [[ ! -r "$DAEMON_JSON" ]]; then
    echo "unknown|无权限读取 ${DAEMON_JSON}"
    return 0
  fi
  if ! _dm_json_valid; then
    echo "error|${DAEMON_JSON} 不是合法 JSON 对象，执行时会跳过"
    return 0
  fi
  mapfile -t configured < <(_dm_configured_mirrors | grep .)
  mapfile -t missing < <(_dm_missing_mirrors)
  n_all=${#configured[@]}
  n_missing=${#missing[@]}
  local source_label="DebNAS 默认"
  [[ "$DM_MIRRORS_SOURCE" == "env" ]] && source_label="指定"
  if [[ $n_all -eq 0 ]]; then
    echo "absent|配置文件未含镜像加速地址"
  elif [[ $n_missing -eq 0 ]]; then
    echo "applied|已配置 ${n_all} 个镜像加速地址（含${source_label} ${total} 个）"
  else
    echo "partial|已有 ${n_all} 个镜像加速地址，缺少${source_label} ${n_missing}/${total} 个"
  fi
}

# 预演：每行 "类型|目标|备注"
module_plan() {
  local IFS=$' \n\t'
  local -a missing=()
  if ! command -v docker &>/dev/null; then
    echo "info|Docker|未安装 Docker，执行时会直接失败（请先运行 Docker CE 模块）"
    return 0
  fi
  if ! _dm_effective_mirrors; then
    echo "risk|DEBNAS_DOCKER_REGISTRY_MIRRORS|含非法地址，执行时会中止"
    return 0
  fi
  if [[ "$DM_MIRRORS_SOURCE" == "global" ]]; then
    echo "info|${DAEMON_JSON}|国际来源下不追加国内加速地址，现有配置保持不变"
    return 0
  fi
  if [[ ${#DM_MIRRORS[@]} -eq 0 ]]; then
    echo "info|${DAEMON_JSON}|未指定镜像加速地址，不改动"
    return 0
  fi
  if _dm_json_blank; then
    echo "write|${DAEMON_JSON}|新建，写入 registry-mirrors：${DM_MIRRORS[*]}"
  elif [[ ! -r "$DAEMON_JSON" ]]; then
    command -v jq &>/dev/null || echo "pkg|jq|合并已有 daemon.json 需要"
    echo "write|${DAEMON_JSON}|无权限预读；执行时 jq 合并 registry-mirrors（保留其他键），内容变化时原子写入"
  elif ! _dm_json_valid; then
    echo "risk|${DAEMON_JSON}|不是合法 JSON 对象，执行时跳过且模块报错，需先手动修正"
    return 0
  else
    command -v jq &>/dev/null || echo "pkg|jq|合并已有 daemon.json 需要"
    mapfile -t missing < <(_dm_missing_mirrors)
    if [[ ${#missing[@]} -eq 0 ]]; then
      echo "info|${DAEMON_JSON}|镜像加速地址均已配置，不改动、不重启 Docker"
      return 0
    fi
    echo "write|${DAEMON_JSON}|jq 合并追加 ${missing[*]}（保留已有镜像与其他键）"
  fi
  echo "service|Docker 服务|配置变化时重启 Docker"
  echo "risk|Docker 重启|运行中的容器会被停止，按各自 restart 策略恢复"
  echo "risk|第三方镜像加速服务|${DM_MIRRORS[*]} 为第三方服务，拉取的镜像内容由其提供"
  return 0
}

# 确认 Docker 服务实际在运行：配置未变时也要检查，避免 Docker 已停止却报告成功
# 返回：0 Docker 正在运行（或已成功启动），1 仍无法运行
_dm_ensure_docker_running() {
  service_is_active docker && return 0
  log_warning "Docker 服务未运行，尝试启动"
  if service_ensure docker started; then
    log_detail "Docker 服务已启动"
    return 0
  fi
  log_error "Docker 服务无法启动，镜像加速配置虽已就绪但 Docker 未运行，请手动检查"
  return 1
}

main() {
  # 检查依赖，确保 Docker 已安装
  if ! check_dependencies docker; then
    log_error "依赖缺失，请先安装 Docker"
    exit "${ERROR_DEPENDENCY}"
  fi

  # 主流程：构建配置、智能写入、按需重启
  local IFS=$' \n\t'
  _dm_effective_mirrors || exit "${ERROR_GENERAL}"
  if [[ "$DM_MIRRORS_SOURCE" == "global" ]]; then
    log_info "国际来源下不追加国内 Docker 加速地址（现有配置保持不变）"
    return 0
  fi
  if [[ ${#DM_MIRRORS[@]} -eq 0 ]]; then
    log_detail "未指定镜像加速地址，跳过"
    return 0
  fi
  log_warning "镜像加速地址为第三方服务（${DM_MIRRORS[*]}），拉取的镜像内容由其提供，请按需评估"
  local new_content rc=0 missing_list="" norm_new="" norm_old=""
  # DebNAS 加速源都已配置：直接判"未变"，不重写、不重启（紧凑写法/键顺序不同都不算变化）
  if ! _dm_json_blank && _dm_json_valid; then
    missing_list=$(_dm_missing_mirrors)
    if [[ -z "$missing_list" ]]; then
      log_detail "镜像加速配置未变（DebNAS 镜像加速地址均已配置）"
      _dm_ensure_docker_running || return "${ERROR_GENERAL}"
      return 0
    fi
  fi
  if ! new_content=$(build_merged_daemon_json "${DM_MIRRORS[@]}"); then
    exit "${ERROR_GENERAL}"
  fi

  # 语义相同（jq -S 规范化后一致）则不写、不重启
  if ! _dm_json_blank && command -v jq &>/dev/null; then
    norm_new=$(jq -S . <<< "$new_content" 2>/dev/null) || norm_new=""
    norm_old=$(jq -S . "$DAEMON_JSON" 2>/dev/null) || norm_old=""
    if [[ -n "$norm_new" && "$norm_new" == "$norm_old" ]]; then
      log_detail "镜像加速配置未变"
      _dm_ensure_docker_running || return "${ERROR_GENERAL}"
      return 0
    fi
  fi

  # 记录原配置，重启失败时回滚
  local old_content="" had_old=0
  if [[ -f "$DAEMON_JSON" ]]; then
    had_old=1
    old_content=$(cat -- "$DAEMON_JSON" 2>/dev/null) || old_content=""
  fi

  # daemon.json 变更只需重启 docker，无需 systemctl daemon-reload（未修改 unit 文件）
  write_file_if_changed "$DAEMON_JSON" "$new_content" || rc=$?
  case "$rc" in
    0)
      log_info "重启 Docker 服务以应用配置"
      if ! service_ensure docker restarted; then
        log_error "重启 Docker 服务失败，正在回滚 ${DAEMON_JSON}"
        local restore_rc=0
        if [[ $had_old -eq 1 ]]; then
          write_file_if_changed "$DAEMON_JSON" "$old_content" || restore_rc=$?
          [[ $restore_rc -eq 2 ]] && log_error "回滚 ${DAEMON_JSON} 失败"
        elif ! rm -f -- "${DAEMON_JSON:?}"; then
          log_error "删除新写入的 ${DAEMON_JSON} 失败"
        fi
        if service_ensure docker restarted; then
          log_warning "已恢复原配置并重启 Docker"
        else
          log_error "恢复原配置后 Docker 仍无法重启，请手动检查"
        fi
        exit "${ERROR_GENERAL}"
      fi
      log_detail "镜像加速已就绪"
      ;;
    1) log_detail "镜像加速配置未变" ;;
    *)
      log_error "写入 ${DAEMON_JSON} 失败"
      exit "${ERROR_GENERAL}"
      ;;
  esac
}

# 契约守卫：DEBNAS_MODULE_ACTION=status|plan 时只加载函数供只读探测，不执行 main（docs/ARCHITECTURE.md §4.5）
if [[ "${DEBNAS_MODULE_ACTION:-run}" == "run" ]]; then main "$@"; fi
