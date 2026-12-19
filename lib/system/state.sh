#!/bin/bash
# 功能：模块状态追踪模块
# 说明：管理模块的安装状态、执行结果与功能启用开关，支持幂等性检查
# 状态文件路径：/var/lib/debnas/state/<module>.state

set -euo pipefail
IFS=$'\n\t'

# 依赖: core/logging.sh（由 bootstrap-core.sh 加载）

# ==================== 常量定义 ====================

# 状态目录（不设 readonly，允许测试 Mock）
DEBNAS_STATE_DIR="${DEBNAS_STATE_DIR:-${DEBNAS_VAR_DIR:-/var/lib/debnas}/state}"

# 状态值常量
STATE_SUCCESS="${STATE_SUCCESS:-success}"
STATE_FAIL="${STATE_FAIL:-fail}"

# 功能开关目录（复用状态目录，不设 readonly 以便测试 Mock）
DEBNAS_FEATURE_DIR="${DEBNAS_FEATURE_DIR:-${DEBNAS_STATE_DIR:-/var/lib/debnas/state}}"

# ==================== 内部函数 ====================

# 获取模块状态文件路径
# 参数：$1 - 模块名
# 输出：状态文件的绝对路径
# 返回：0 合法，1 模块名非法
# 说明：模块名会拼入状态文件路径；与 config.sh 使用同一规则并拒绝 ..，防止路径穿越
_state_file() {
  local module_name="${1:?_state_file: 缺少模块名}"
  [[ "$module_name" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*$ && "$module_name" != *..* ]] || {
    log_error "非法的模块名：${module_name}"
    return 1
  }
  echo "${DEBNAS_STATE_DIR}/${module_name}.state"
}

# 确保状态目录存在
# 参数：无
# 返回：0 成功，1 失败
_ensure_state_dir() {
  if [[ ! -d "$DEBNAS_STATE_DIR" ]]; then
    mkdir -p "$DEBNAS_STATE_DIR" 2>/dev/null || {
      log_error "无法创建状态目录：${DEBNAS_STATE_DIR}"
      return 1
    }
    chmod 755 "$DEBNAS_STATE_DIR"
  fi
  return 0
}

# ==================== 公共接口 ====================

# 读取模块状态中的指定键值
# 参数：$1 - 模块名
#       $2 - 键名（installed_version|installed_at|last_result|last_run）
# 输出：键对应的值（不存在则输出空字符串）
# 返回：0 找到，1 未找到
state_get() {
  local module_name="${1:?state_get: 缺少模块名}"
  local key="${2:?state_get: 缺少键名}"
  local state_file line
  state_file=$(_state_file "$module_name") || return 1

  if [[ ! -f "$state_file" || ! -r "$state_file" ]]; then
    return 1
  fi

  # 纯 bash 逐行匹配，取第一条 key=（状态文件只有几行；原 grep|head|cut 每次 3 个进程，调用频繁）
  while IFS= read -r line || [[ -n "$line" ]]; do
    if [[ "$line" == "${key}="* ]]; then
      line="${line#*=}"
      [[ -n "$line" ]] || return 1
      echo "$line"
      return 0
    fi
  done < "$state_file"
  return 1
}

# 设置模块状态中的指定键值
# 参数：$1 - 模块名
#       $2 - 键名
#       $3 - 键值
# 返回：0 成功，1 失败
state_set() {
  # 读改写状态文件期间持锁（并发写会丢更新、共用 .tmp 文件互相覆盖）
  if declare -F debnas_locked &>/dev/null && [[ -z "${_DEBNAS_LOCKS_HELD[state]:-}" ]]; then
    debnas_locked state state_set "$@"
    return
  fi
  local module_name="${1:?state_set: 缺少模块名}"
  local key="${2:?state_set: 缺少键名}"
  local value="${3:?state_set: 缺少键值}"
  local state_file
  [[ "$module_name" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*$ && "$module_name" != *..* ]] || {
    log_error "非法的模块名：${module_name}"
    return 1
  }
  # 键名会用于 grep/awk 匹配；限制字符集，避免正则元字符导致匹配不到
  [[ "$key" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*$ ]] || {
    log_error "非法的状态键：${key}"
    return 1
  }
  state_file=$(_state_file "$module_name") || return 1

  if ! _ensure_state_dir; then
    return 1
  fi

  # 如果文件不存在则创建
  if [[ ! -f "$state_file" ]]; then
    touch "$state_file" 2>/dev/null || {
      log_error "无法创建状态文件：${state_file}"
      return 1
    }
    chmod 644 "$state_file"
  fi

  # 值中的换行会注入额外的键值行（如 last_error 来自多行错误信息），统一替换为空格
  value="${value//$'\r'/ }"
  value="${value//$'\n'/ }"

  # 一次 awk 完成“替换第一条同名键或追加”：按字面键比较，避免 . 被 grep 当正则通配符。
  local tmp=""
  tmp=$(mktemp "${state_file}.XXXXXX" 2>/dev/null) || {
    log_error "无法创建状态临时文件：${state_file}"
    return 1
  }
  if ! _DEBNAS_STATE_KEY="$key" _DEBNAS_STATE_VAL="$value" awk '
      BEGIN { k = ENVIRON["_DEBNAS_STATE_KEY"]; v = ENVIRON["_DEBNAS_STATE_VAL"]; found = 0 }
      {
        if (!found && index($0, k"=") == 1) { print k"="v; found = 1; next }
        print
      }
      END { if (!found) print k"="v }
    ' "$state_file" > "$tmp"; then
    rm -f -- "$tmp"
    log_error "写入状态文件失败：${state_file}"
    return 1
  fi
  chmod --reference="$state_file" -- "$tmp" 2>/dev/null || chmod 644 -- "$tmp" 2>/dev/null || true
  if ! mv -f -- "$tmp" "$state_file"; then
    rm -f -- "$tmp"
    log_error "替换状态文件失败：${state_file}"
    return 1
  fi
  return 0
}

# 检查模块是否已成功安装
# 参数：$1 - 模块名
# 返回：0 已安装且成功，1 未安装或失败
state_is_installed() {
  local module_name="${1:?state_is_installed: 缺少模块名}"
  local last_result
  last_result=$(state_get "$module_name" "last_result" 2>/dev/null) || return 1

  [[ "$last_result" == "$STATE_SUCCESS" ]]
}

# 检查模块是否已配置（有状态记录即可）
# 参数：$1 - 模块名
# 返回：0 已配置，1 未配置
state_is_configured() {
  local module_name="${1:?state_is_configured: 缺少模块名}"
  local state_file
  state_file=$(_state_file "$module_name") || return 1

  [[ -f "$state_file" ]]
}

# 标记模块执行检查点（用于多步骤模块的进度记录）
# 参数：$1 - 模块名
#       $2 - 检查点名称
# 返回：0 成功，1 失败
state_mark_checkpoint() {
  local module_name="${1:?state_mark_checkpoint: 缺少模块名}"
  local checkpoint="${2:?state_mark_checkpoint: 缺少检查点名称}"

  state_set "$module_name" "last_checkpoint" "$checkpoint"
}

# 交互模块执行真实动作后调用，供 module-runner 判断是否记录状态与日志
# 写入非空内容：module-runner 用 mktemp 预建空标记文件，按"非空"（-s）判定执行过
module_mark_action() {
  [[ -n "${DEBNAS_ACTION_MARKER:-}" ]] && printf '1\n' > "$DEBNAS_ACTION_MARKER" 2>/dev/null || true
  return 0
}

# 获取模块最后一个检查点
# 参数：$1 - 模块名
# 输出：检查点名称（无则输出空）
state_get_checkpoint() {
  local module_name="${1:?state_get_checkpoint: 缺少模块名}"
  state_get "$module_name" "last_checkpoint" 2>/dev/null
}

# 记录模块执行成功
# 参数：$1 - 模块名
#       $2 - 版本号（可选）
# 返回：0 成功
state_mark_success() {
  if declare -F debnas_locked &>/dev/null && [[ -z "${_DEBNAS_LOCKS_HELD[state]:-}" ]]; then
    debnas_locked state state_mark_success "$@"
    return
  fi
  local module_name="${1:?state_mark_success: 缺少模块名}"
  local version="${2:-}"

  state_set "$module_name" "last_result" "$STATE_SUCCESS"
  state_set "$module_name" "last_run" "$(date '+%Y-%m-%dT%H:%M:%S%z')"

  if [[ -n "$version" ]]; then
    state_set "$module_name" "installed_version" "$version"
  fi

  # 首次安装时记录安装时间
  if ! state_get "$module_name" "installed_at" &>/dev/null; then
    state_set "$module_name" "installed_at" "$(date '+%Y-%m-%dT%H:%M:%S%z')"
  fi
}

# 记录模块执行失败
# 参数：$1 - 模块名
#       $2 - 失败原因（可选）
# 返回：0 成功
state_mark_fail() {
  if declare -F debnas_locked &>/dev/null && [[ -z "${_DEBNAS_LOCKS_HELD[state]:-}" ]]; then
    debnas_locked state state_mark_fail "$@"
    return
  fi
  local module_name="${1:?state_mark_fail: 缺少模块名}"
  local reason="${2:-unknown}"

  state_set "$module_name" "last_result" "$STATE_FAIL"
  state_set "$module_name" "last_run" "$(date '+%Y-%m-%dT%H:%M:%S%z')"
  state_set "$module_name" "last_error" "$reason"
}

# 清除模块状态与启用标记（用于卸载或重置；两者都清，避免留下“已启用但无状态”的幽灵）
# 参数：$1 - 模块名
# 返回：0 成功
state_clear() {
  if declare -F debnas_locked &>/dev/null && [[ -z "${_DEBNAS_LOCKS_HELD[state]:-}" ]]; then
    debnas_locked state state_clear "$@"
    return
  fi
  local module_name="${1:?state_clear: 缺少模块名}"
  local state_file feature_file
  state_file=$(_state_file "$module_name") || return 1
  feature_file=$(_feature_file "$module_name")

  if [[ -e "$state_file" ]] && ! rm -f -- "$state_file"; then
    log_error "删除状态文件失败：${state_file}"
    return 1
  fi
  if [[ -e "$feature_file" ]] && ! rm -f -- "$feature_file"; then
    log_error "删除功能启用标记失败：${feature_file}"
    return 1
  fi
  return 0
}

# 列出所有已安装模块
# 参数：无
# 输出：每行一个模块名
state_list_installed() {
  if [[ ! -d "$DEBNAS_STATE_DIR" ]]; then
    return 0
  fi

  local state_file module_name last_result
  for state_file in "${DEBNAS_STATE_DIR}"/*.state; do
    [[ -f "$state_file" ]] || continue
    module_name="${state_file##*/}"
    module_name="${module_name%.state}"
    last_result=$(state_get "$module_name" "last_result") || last_result=""
    if [[ "$last_result" == "$STATE_SUCCESS" ]]; then
      echo "$module_name"
    fi
  done
}

# ==================== 功能启用状态 ====================

# 获取模块功能状态文件路径
# 参数：$1 - 模块名
# 输出：状态文件绝对路径
_feature_file() {
  local module_name="${1:?_feature_file: 缺少模块名}"
  echo "${DEBNAS_FEATURE_DIR}/${module_name}.enabled"
}

# 校验模块名（会拼入状态文件路径，禁止路径穿越）
_feature_valid_name() {
  [[ "${1:-}" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*$ && "$1" != *..* ]]
}

# 检查模块功能是否已启用
# 参数：$1 - 模块名
# 返回：0 已启用，1 未启用
feature_enabled() {
  local module_name="${1:?feature_enabled: 缺少模块名}"
  _feature_valid_name "$module_name" || { log_error "非法的模块名：${module_name}"; return 1; }
  local feature_file value=""
  feature_file=$(_feature_file "$module_name")
  [[ -f "$feature_file" ]] || return 1
  value=$(<"$feature_file") || value=""
  [[ "$value" == "1" ]]
}

# 原子写入功能状态文件（临时文件 + rename，避免中断留下空文件）
# 参数：$1 - 文件路径，$2 - 内容
_feature_write() {
  local file="$1" value="$2" tmp=""
  tmp=$(mktemp "${file}.XXXXXX" 2>/dev/null) || return 1
  if ! printf '%s\n' "$value" > "$tmp" 2>/dev/null; then
    rm -f -- "$tmp" 2>/dev/null || true
    return 1
  fi
  if ! chmod --reference="$file" -- "$tmp" 2>/dev/null; then
    chmod 644 -- "$tmp" 2>/dev/null || {
      rm -f -- "$tmp" 2>/dev/null || true
      return 1
    }
  fi
  if mv -f -- "$tmp" "$file"; then
    return 0
  fi
  rm -f -- "$tmp" 2>/dev/null || true
  return 1
}

# 启用模块功能状态
# 参数：$1 - 模块名
# 返回：0 成功，1 失败
feature_enable() {
  local module_name="${1:?feature_enable: 缺少模块名}"
  _feature_valid_name "$module_name" || { log_error "非法的模块名：${module_name}"; return 1; }
  mkdir -p "${DEBNAS_FEATURE_DIR}" 2>/dev/null || return 1
  _feature_write "$(_feature_file "$module_name")" "1" || return 1
  return 0
}

# 禁用模块功能状态
# 参数：$1 - 模块名
# 返回：0 成功，1 失败
feature_disable() {
  local module_name="${1:?feature_disable: 缺少模块名}"
  _feature_valid_name "$module_name" || { log_error "非法的模块名：${module_name}"; return 1; }
  mkdir -p "${DEBNAS_FEATURE_DIR}" 2>/dev/null || return 1
  _feature_write "$(_feature_file "$module_name")" "0" || return 1
  return 0
}
