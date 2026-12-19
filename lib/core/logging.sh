#!/bin/bash
# 功能：统一日志输出模块
# 说明：终端可见级别（INFO/WARN/ERROR/FATAL）+ 仅文件日志级别（DETAIL/DEBUG）
#       终端标签统一 7 字符宽度；文件日志按“时间 + 级别名 + 消息”记录
#       增强功能：支持文件日志输出（/var/log/debnas/）
#
# 日志等级使用指南：
#   INFO   — 用户关心的操作进度与结果
#            "开始：安装 X"、"安装软件包：X"、"已完成：安装 X"
#   DETAIL — 内部核对与幂等跳过，默认不在终端显示，只写文件日志
#            "依赖检查通过"、"配置文件未变更，跳过写入"、"已是最新，跳过"
#            DEBNAS_VERBOSE=1 或 DEBNAS_DEBUG=1 时在终端显示
#   WARN   — 非致命异常，系统可自行处理
#            "APT 更新失败，使用缓存继续"
#   ERROR  — 操作失败，需用户介入
#            "权限不足"、"下载失败"
#   FATAL  — 不可恢复，程序终止 (exit 1)
#            "核心依赖缺失"、"磁盘空间耗尽"
#   DEBUG  — 开发排障细节，仅 DEBNAS_DEBUG=1 时显示

set -euo pipefail
IFS=$'\n\t'

# 时间戳开关（测试可设为 0；生产默认开启，避免未定义变量参与条件判断）
LOG_TIMESTAMP="${LOG_TIMESTAMP:-1}"

# 依赖: core/colors.sh（由 bootstrap-core.sh 先行加载）

# ==================== 文件日志配置 ====================

# 文件日志目录（默认值，log_to_file 中可能回退到 /tmp）
# 未显式设置 DEBNAS_LOG_DIR 时继承 layout.sh 的 DEBNAS_LOG_ROOT，两个入口常量保持一致
DEBNAS_LOG_DIR="${DEBNAS_LOG_DIR:-${DEBNAS_LOG_ROOT:-/var/log/debnas}}"

# 当前日志文件路径（由 log_to_file 初始化）
declare -g _DEBNAS_LOG_FILE="${_DEBNAS_LOG_FILE:-}"

# 文件日志是否启用
declare -g _DEBNAS_FILE_LOGGING="${_DEBNAS_FILE_LOGGING:-${DEBNAS_FILE_LOGGING:-0}}"

# 是否已输出 ERROR/FATAL：退出码 1 的 EXIT 处理据此区分“有意失败”与 set -e 意外退出
declare -g _DEBNAS_ERROR_LOGGED="${_DEBNAS_ERROR_LOGGED:-0}"

# ==================== 核心函数 ====================

# 获取当前时间戳
get_timestamp() {
  if [[ "${LOG_TIMESTAMP:-1}" == "1" ]]; then
    date '+%Y-%m-%d %H:%M:%S'
  else
    echo ""
  fi
}

# 统一业务状态输出（终端）
log_status() {
  local status="$1"
  local message="$2"
  local color="$3"
  local ts
  ts=$(get_timestamp)
  # 供紧随其后的 _log_to_file 复用，避免每条日志 fork 两次 date
  _DEBNAS_LAST_TS="$ts"
  if [[ -n "$ts" ]]; then
    printf "%b%s%b  %s %s\n" "$color" "$status" "$COLOR_RESET" "$ts" "$message" >&2
  else
    printf "%b%s%b  %s\n" "$color" "$status" "$COLOR_RESET" "$message" >&2
  fi
}

# 写入日志到文件（无颜色代码）
# 参数：$1 - 级别标签（如 [INFO]）
#       $2 - 消息内容
_log_to_file() {
  local status="$1"
  local message="$2"

  if [[ "$_DEBNAS_FILE_LOGGING" != "1" ]] || [[ -z "$_DEBNAS_LOG_FILE" ]]; then
    return 0
  fi

  local ts="${_DEBNAS_LAST_TS:-}"
  [[ -n "$ts" ]] || ts=$(date '+%Y-%m-%d %H:%M:%S')
  # 终端标签为 7 字符宽（含尾部空格）；文件日志去掉补位后统一用 2 空格分隔
  printf '%s %s  %s\n' "$ts" "${status% }" "$message" >> "$_DEBNAS_LOG_FILE" 2>/dev/null || true
}

# ==================== 日志函数 ====================

# 标准 5 级日志等级：DEBUG=灰、INFO=青、WARN=黄、ERROR=红、FATAL=红
# log_success 是辅助标签（绿色 [DONE]），表示模块/操作的完成信号
# 标签统一 7 字符宽（左对齐不足补空格），标签与消息间固定 2 空格分隔（§4.4.2）
log_success() {
  log_status "[DONE] " "$1" "$COLOR_GREEN"
  _log_to_file "[DONE] " "$1"
}
log_warning() {
  log_status "[WARN] " "$1" "$COLOR_YELLOW"
  _log_to_file "[WARN] " "$1"
}
log_info() {
  log_status "[INFO] " "$1" "$COLOR_CYAN"
  _log_to_file "[INFO] " "$1"
}
# 细节日志：内部核对、幂等跳过等排障信息
# 默认只写文件日志，不在终端显示；DEBNAS_VERBOSE=1 或 DEBNAS_DEBUG=1 时以灰色 INFO 显示
log_detail() {
  if [[ "${DEBNAS_VERBOSE:-0}" == "1" ]] || [[ "${DEBNAS_DEBUG:-0}" == "1" ]]; then
    log_status "[INFO] " "$1" "$COLOR_DIM"
  else
    # 未经过 log_status：清空上一轮缓存，由 _log_to_file 取当前时间
    _DEBNAS_LAST_TS=""
  fi
  _log_to_file "[DETAIL]" "$1"
}
log_error() {
  _DEBNAS_ERROR_LOGGED=1
  log_status "[ERROR]" "$1" "$COLOR_RED"
  _log_to_file "[ERROR]" "$1"
}
# 公共 API：致命错误直接退出；库层请优先使用 log_fatal_return
log_fatal() {
  _DEBNAS_ERROR_LOGGED=1
  log_status "[FATAL]" "$1" "$COLOR_RED"
  _log_to_file "[FATAL]" "$1"
  exit 1
}

# 库层专用：记录 FATAL 日志并返回 1（不退出进程）
# 调用方负责决定是否 exit，入口层（bin/）通常 || exit 1
log_fatal_return() {
  _DEBNAS_ERROR_LOGGED=1
  log_status "[FATAL]" "$1" "$COLOR_RED"
  _log_to_file "[FATAL]" "$1"
  return 1
}

# 调试日志（仅 DEBNAS_DEBUG=1 时输出到终端，文件日志始终写入）
# 公共 API：调试日志（DEBNAS_DEBUG=1 时显示；保留给诊断/测试）
log_debug() {
  if [[ "${DEBNAS_DEBUG:-0}" == "1" ]]; then
    log_status "[DEBUG]" "$1" "$COLOR_DIM"
  else
    _DEBNAS_LAST_TS=""
  fi
  _log_to_file "[DEBUG]" "$1"
}

# ==================== 文件日志功能 ====================

# 清理过期模块日志（只处理目录内的普通 *.log，不跟随符号链接）
# 参数：$1 - 日志目录  $2 - 保留天数  $3 - 当前日志文件（不删除）
# 说明：legacy-* 为历史导入文件，不参与自动清理，由用户手动删除
log_prune_old_files() {
  local dir="${1:-}" days="${2:-30}" current="${3:-}"
  [[ "$days" =~ ^[0-9]+$ ]] || return 0
  [[ -n "$dir" && "$dir" == /* && "$dir" != "/" && -d "$dir" && ! -L "$dir" ]] || return 0
  find "$dir" -maxdepth 1 -type f -name '*.log' \
    ! -name 'legacy-*' ! -name "${current##*/}" -mtime +"$days" -delete 2>/dev/null || true
  return 0
}

# 初始化文件日志
# 参数：$1 - 模块名（用于日志文件命名）
# 返回：0 成功，1 失败
# 说明：日志文件路径 /var/log/debnas/run-<module>-<YYYYMMDD-HHMMSS>.log
log_to_file() {
  local module_name="${1:?log_to_file: 缺少模块名}"

  # 模块名会拼入日志文件路径，禁止路径分隔符与 ..
  if [[ "$module_name" == */* || "$module_name" == *..* ]]; then
    return 1
  fi

  # 尊重 DEBNAS_FILE_LOGGING=0（环境变量临时覆盖；未设置时默认启用）
  if [[ "${DEBNAS_FILE_LOGGING:-1}" == "0" ]]; then
    return 0
  fi

  # 确保日志目录存在
  if [[ ! -d "$DEBNAS_LOG_DIR" ]]; then
    if mkdir -p "$DEBNAS_LOG_DIR" 2>/dev/null; then
      chmod 750 "$DEBNAS_LOG_DIR" 2>/dev/null || true
    else
      # 无 root 权限时回退到按 UID 隔离的私有目录。
      # 固定的公共路径（如 /tmp/debnas-logs）可被其他用户预先创建或做成符号链接，
      # 因此必须用 mkdir -m 700 创建，并校验属主为当前用户且不是符号链接。
      DEBNAS_LOG_DIR="/tmp/debnas-logs-${EUID:-$(id -u)}"
      if [[ ! -e "$DEBNAS_LOG_DIR" && ! -L "$DEBNAS_LOG_DIR" ]]; then
        mkdir -m 700 "$DEBNAS_LOG_DIR" 2>/dev/null || return 1
      fi
      if [[ -L "$DEBNAS_LOG_DIR" || ! -d "$DEBNAS_LOG_DIR" || ! -O "$DEBNAS_LOG_DIR" ]]; then
        return 1
      fi
      chmod 700 "$DEBNAS_LOG_DIR" 2>/dev/null || return 1
    fi
  fi
  # 已存在的目录也要收紧；root 的运行日志含邮箱、主机、IP 等运维信息。
  if [[ "${EUID:-$(id -u)}" -eq 0 ]] && [[ ! -L "$DEBNAS_LOG_DIR" && -O "$DEBNAS_LOG_DIR" ]]; then
    chmod 750 "$DEBNAS_LOG_DIR" 2>/dev/null || true
  fi

  # 生成日志文件名：run-<模块>-<YYYYMMDD-HHMMSS>.log（字典序即时间序）
  local timestamp
  timestamp=$(date '+%Y%m%d-%H%M%S')
  _DEBNAS_LOG_FILE="${DEBNAS_LOG_DIR}/run-${module_name}-${timestamp}.log"

  # 创建日志文件
  touch "$_DEBNAS_LOG_FILE" 2>/dev/null || return 1
  chmod 640 "$_DEBNAS_LOG_FILE" 2>/dev/null || true

  # 启用文件日志
  _DEBNAS_FILE_LOGGING=1
  # 写入日志头
  if ! {
    echo "=== DebNAS 模块日志 ==="
    echo "模块: ${module_name}"
    echo "开始时间: $(date '+%Y-%m-%d %H:%M:%S')"
    echo "系统: $(uname -a)"
    echo "========================"
  } >> "$_DEBNAS_LOG_FILE" 2>/dev/null; then
    _DEBNAS_FILE_LOGGING=0
    _DEBNAS_LOG_FILE=""
    return 1
  fi
  # 模块由 module-runner 以子进程 bash 启动；导出后子进程的 log_* 才会写入同一文件
  export _DEBNAS_LOG_FILE _DEBNAS_FILE_LOGGING

  log_prune_old_files "$DEBNAS_LOG_DIR" \
    "${DEBNAS_LOG_KEEP_DAYS:-${DEBNAS_DEFAULT_LOG_KEEP_DAYS:-30}}" "$_DEBNAS_LOG_FILE"

  log_detail "文件日志已启用：${_DEBNAS_LOG_FILE}"
  return 0
}

# 停止文件日志
# 参数：无
# 返回：0 成功
log_stop_file() {
  if [[ "$_DEBNAS_FILE_LOGGING" == "1" ]] && [[ -n "$_DEBNAS_LOG_FILE" ]]; then
    echo "=== 日志结束 $(date '+%Y-%m-%d %H:%M:%S') ===" >> "$_DEBNAS_LOG_FILE" 2>/dev/null || true
    _DEBNAS_FILE_LOGGING=0
    _DEBNAS_LOG_FILE=""
  fi
  return 0
}

# 获取当前日志文件路径
# 参数：无
# 输出：日志文件路径（未启用则输出空）
get_log_file() {
  echo "$_DEBNAS_LOG_FILE"
}
