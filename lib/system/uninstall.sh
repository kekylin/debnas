#!/bin/bash
# 功能：DebNAS 卸载（生成变更记录 + 移除 DebNAS 自有内容）
# 说明：仅移除 DebNAS 自身；系统配置、软件包、服务全部保留。变更记录在删除前生成，
#       记录保留项与移除项，供用户自行决定后续手动操作。
# 依赖：core/logging.sh、core/constants.sh、system/layout.sh、system/manifest.sh、
#       system/installer.sh（deploy_lock）

set -euo pipefail
IFS=$'\n\t'

# ==================== 内部函数 ====================

# 判断路径是否可安全删除
# 参数：$1 - 绝对路径
# 返回：0 安全，1 不安全
# 说明：拒绝空值、相对路径、根目录、尾斜杠、路径穿越、单层路径与挂载点；
#       符号链接由 _unins_remove_path 单独跳过（不跟随链接删除目标）
_unins_path_safe() {
  local path="${1:-}"
  [[ -n "$path" ]] || return 1
  [[ "$path" == /* ]] || return 1
  [[ "$path" != "/" ]] || return 1
  [[ "$path" != */ ]] || return 1
  [[ "$path" != *".."* ]] || return 1
  local rest="${path#/}"
  [[ "$rest" == */* ]] || return 1
  if command -v mountpoint &>/dev/null && mountpoint -q -- "$path" 2>/dev/null; then
    return 1
  fi
  return 0
}

# 判断全局命令是否是 DebNAS 生成的包装脚本
# 参数：$1 - 全局命令路径
# 返回：0 是，1 不是
_unins_wrapper_ok() {
  local file="$1" target=""
  if [[ -L "$file" ]]; then
    target=$(readlink -f -- "$file" 2>/dev/null) || target=""
    [[ "$target" == "${DEBNAS_OPT_DIR}/bin/debnas" ]]
    return
  fi
  [[ -f "$file" ]] || return 1
  # 只认 DebNAS 生成包装脚本的头部标记；不能用 `bin/debnas` 子串，
  # 否则管理员自己写一个提到该路径的 launcher 也会被误删。
  grep -qF 'DebNAS 全局命令入口' "$file" 2>/dev/null
}

# 统计卸载相关信息（只读）
# 参数：无
# 输出：无；写入 _UNINS_* 全局变量
# 返回：0
uninstall_collect_stats() {
  _UNINS_FILE_COUNT=0
  _UNINS_MODULE_COUNT=0
  _UNINS_CRON_COUNT=0
  _UNINS_PAM_COUNT=0
  _UNINS_REMOVED_COUNT=0
  _UNINS_FAILED_COUNT=0
  _UNINS_FAILED_ITEMS=""
  _UNINS_INSTALL_TIME="未知"
  _UNINS_RELEASE_TAG=""

  if [[ -f "${DEBNAS_MANIFEST_FILE:-}" ]]; then
    _UNINS_FILE_COUNT=$(awk -F'\t' '!seen[$1]++ { n++ } END { print n + 0 }' \
      "$DEBNAS_MANIFEST_FILE" 2>/dev/null) || _UNINS_FILE_COUNT=0
  fi

  if [[ -d "${DEBNAS_STATE_DIR:-}" ]]; then
    _UNINS_MODULE_COUNT=$(find "$DEBNAS_STATE_DIR" -maxdepth 1 -type f -name '*.state' \
      2>/dev/null | wc -l) || _UNINS_MODULE_COUNT=0
    _UNINS_MODULE_COUNT="${_UNINS_MODULE_COUNT//[[:space:]]/}"
  fi

  local cron_raw=""
  if cron_raw=$(crontab -l 2>/dev/null); then
    _UNINS_CRON_COUNT=$(printf '%s\n' "$cron_raw" | grep -cE '# DEBNAS-CRON: [A-Za-z0-9_][A-Za-z0-9_.-]*[[:space:]]*$' 2>/dev/null) || _UNINS_CRON_COUNT=0
  fi

  if [[ -f "${DEBNAS_PAM_SESSION_FILE:-}" ]]; then
    _UNINS_PAM_COUNT=$(grep -cE 'pam_exec\.so.*(login-notify\.sh)' \
      "$DEBNAS_PAM_SESSION_FILE" 2>/dev/null) || _UNINS_PAM_COUNT=0
  fi

  if [[ -f "${DEBNAS_OPT_DIR}/RELEASE" ]]; then
    _UNINS_INSTALL_TIME=$(stat -c '%y' "${DEBNAS_OPT_DIR}/RELEASE" 2>/dev/null) || _UNINS_INSTALL_TIME="未知"
    if declare -F installer_marker_get &>/dev/null; then
      _UNINS_RELEASE_TAG=$(installer_marker_get "$DEBNAS_OPT_DIR" tag 2>/dev/null) || _UNINS_RELEASE_TAG=""
    fi
  fi
  return 0
}

# 写一条报告内容
# 参数：$1 - 报告文件；其余 - printf 参数
# 返回：0
_unins_report_printf() {
  local report="$1"
  shift
  if ! printf "$@" >> "$report" 2>/dev/null; then
    _UNINS_REPORT_FAILED=1
    return 1
  fi
  return 0
}

# 生成变更记录（必须在删除任何文件之前调用）
# 参数：无
# 输出：无；写入 _UNINS_REPORT_PATH
# 返回：0 成功，1 无法写入
uninstall_report_write() {
  local ts report
  printf -v ts '%(%Y%m%d-%H%M%S)T' -1
  report="${DEBNAS_LOG_ROOT}/uninstall-report-${ts}.txt"
  _UNINS_REPORT_PATH=""
  _UNINS_REPORT_FAILED=0

  # 记录不能放在即将删除的目录里（日志目录不再删除，记录就写在其中）
  local target
  for target in "$DEBNAS_ETC_DIR" "$DEBNAS_VAR_DIR" \
    "$DEBNAS_OPT_DIR" "$DEBNAS_LIBEXEC_DIR"; do
    if [[ -n "$target" && "$report" == "$target"/* ]]; then
      log_error "变更记录不能位于将被删除的目录：${target}"
      return 1
    fi
  done

  # 日志目录本身不能位于将被删除的目录内，否则卸载记录会随目录一起消失
  for target in "$DEBNAS_ETC_DIR" "$DEBNAS_VAR_DIR" \
    "$DEBNAS_OPT_DIR" "$DEBNAS_LIBEXEC_DIR"; do
    if [[ -n "$target" && ( "$DEBNAS_LOG_ROOT" == "$target" || "$DEBNAS_LOG_ROOT" == "$target"/* ) ]]; then
      log_error "日志目录位于将被删除的目录：${target}"
      return 1
    fi
  done

  [[ "$DEBNAS_LOG_ROOT" == /* && "$DEBNAS_LOG_ROOT" != "/" && ! -L "$DEBNAS_LOG_ROOT" ]] || {
    log_error "日志目录不安全，无法写入变更记录：${DEBNAS_LOG_ROOT}"
    return 1
  }
  mkdir -p -- "${DEBNAS_LOG_ROOT}" 2>/dev/null || {
    log_error "无法创建日志目录：${DEBNAS_LOG_ROOT}"
    return 1
  }
  chmod 755 -- "${DEBNAS_LOG_ROOT}" 2>/dev/null || true
  : > "$report" 2>/dev/null || {
    log_error "无法写入变更记录：${report}"
    return 1
  }
  chmod 640 -- "$report" 2>/dev/null || true

  local version="${DEBNAS_VERSION:-未知}"
  local host os_name now
  host=$(hostname 2>/dev/null) || host="未知"
  os_name=$(get_system_codename 2>/dev/null) || os_name="未知"
  printf -v now '%(%Y-%m-%d %H:%M:%S)T' -1

  _unins_report_printf "$report" '%s\n' "DebNAS 卸载变更记录"
  _unins_report_printf "$report" '%s\n' "========================================"
  _unins_report_printf "$report" '生成时间：%s\n' "$now"
  _unins_report_printf "$report" 'DebNAS 版本：%s\n' "$version"
  _unins_report_printf "$report" '发布标记：%s\n' "${_UNINS_RELEASE_TAG:-无}"
  _unins_report_printf "$report" '安装标记时间：%s\n' "${_UNINS_INSTALL_TIME:-未知}"
  _unins_report_printf "$report" '主机名：%s\n' "$host"
  _unins_report_printf "$report" '系统代号：%s\n' "$os_name"
  _unins_report_printf "$report" '\n'

  _unins_report_printf "$report" '%s\n' "一、本次移除"
  _unins_report_printf "$report" '  %s\n' "${DEBNAS_BIN}"
  _unins_report_printf "$report" '  %s/\n' "${DEBNAS_OPT_DIR}"
  _unins_report_printf "$report" '  %s/\n' "${DEBNAS_ETC_DIR}"
  _unins_report_printf "$report" '  %s/\n' "${DEBNAS_VAR_DIR}"
  _unins_report_printf "$report" '  %s/\n' "${DEBNAS_LIBEXEC_DIR}"
  _unins_report_printf "$report" '  %s/\n' "${DEBNAS_TMP_BASE:-/run/debnas}"
  _unins_report_printf "$report" '  定时任务：%s 条（DEBNAS-CRON 标记）\n' "${_UNINS_CRON_COUNT:-0}"
  _unins_report_printf "$report" '  登录通知：%s 行（PAM）\n' "${_UNINS_PAM_COUNT:-0}"
  local cron_raw="" cron_line="" pam_line=""
  if cron_raw=$(crontab -l 2>/dev/null); then
    while IFS= read -r cron_line; do
      [[ "$cron_line" =~ \#\ DEBNAS-CRON:\ [A-Za-z0-9_][A-Za-z0-9_.-]*[[:space:]]*$ ]] || continue
      _unins_report_printf "$report" '    %s\n' "$cron_line"
    done <<< "$cron_raw"
  fi
  if [[ -f "${DEBNAS_PAM_SESSION_FILE:-}" ]]; then
    while IFS= read -r pam_line; do
      [[ "$pam_line" == *"login-notify.sh"* ]] || continue
      _unins_report_printf "$report" '    %s\n' "$pam_line"
    done < "$DEBNAS_PAM_SESSION_FILE"
  fi
  _unins_report_printf "$report" '\n'

  _unins_report_printf "$report" '%s\n' "二、保留的模块运行记录"
  if [[ -d "${DEBNAS_STATE_DIR:-}" ]]; then
    local state_file module_name result installed last_run found=0
    while IFS= read -r state_file; do
      [[ -n "$state_file" ]] || continue
      module_name="${state_file##*/}"
      module_name="${module_name%.state}"
      result=$(state_get "$module_name" last_result 2>/dev/null) || result=""
      installed=$(state_get "$module_name" installed_at 2>/dev/null) || installed=""
      last_run=$(state_get "$module_name" last_run 2>/dev/null) || last_run=""
      _unins_report_printf "$report" '  %-24s 结果=%-8s 安装=%s 最近=%s\n' \
        "$module_name" "${result:-未知}" "${installed:-未知}" "${last_run:-未知}"
      found=1
    done < <(find "$DEBNAS_STATE_DIR" -maxdepth 1 -type f -name '*.state' 2>/dev/null | LC_ALL=C sort)
    [[ "$found" -eq 1 ]] || _unins_report_printf "$report" '  （无模块运行记录）\n'
  else
    _unins_report_printf "$report" '  （无状态目录）\n'
  fi
  _unins_report_printf "$report" '\n'

  _unins_report_printf "$report" '%s\n' "三、DebNAS 修改过的系统文件"
  _unins_report_printf "$report" '说明：DebNAS 不保留配置原件，以下文件已被修改，请自行核对。\n'
  if [[ -s "${DEBNAS_MANIFEST_FILE:-}" ]]; then
    local path first source
    while IFS=$'\t' read -r path first source; do
      [[ -n "$path" ]] || continue
      _unins_report_printf "$report" '  %-44s 首次=%s 来源=%s\n' \
        "$path" "${first:-未知}" "${source:-未知}"
    done < <(awk -F'\t' '!seen[$1]++' "$DEBNAS_MANIFEST_FILE" 2>/dev/null | LC_ALL=C sort -t $'\t' -k1,1)
  else
    _unins_report_printf "$report" '  （无文件清单记录）\n'
  fi
  _unins_report_printf "$report" '\n'

  _unins_report_printf "$report" '%s\n' "四、保留的软件包变更历史"
  _unins_report_printf "$report" '说明：以下为 APT 历史记录，可能包含用户自行安装或删除的软件包；\n'
  _unins_report_printf "$report" '      DebNAS 不判断软件包归属，也不会自动卸载任何软件包。\n'
  if [[ -f /var/log/apt/history.log ]]; then
    local apt_line
    while IFS= read -r apt_line; do
      [[ -n "$apt_line" ]] || continue
      _unins_report_printf "$report" '  %s\n' "$apt_line"
    done < <(grep -E '^(Start-Date|Commandline):' /var/log/apt/history.log 2>/dev/null | tail -n 400)
  else
    _unins_report_printf "$report" '  （无 APT 历史记录）\n'
  fi
  _unins_report_printf "$report" '\n'

  _unins_report_printf "$report" '%s\n' "五、保留的其他位置"
  if [[ -d /var/log/history ]]; then
    _unins_report_printf "$report" '  /var/log/history/  命令历史审计目录（保留）\n'
  fi
  if [[ -d /var/lib/docker ]]; then
    _unins_report_printf "$report" '  /var/lib/docker/   Docker 数据目录（保留，请自行确认是否清理）\n'
  fi
  if [[ -d /var/lib/tailscale ]]; then
    _unins_report_printf "$report" '  /var/lib/tailscale/  Tailscale 状态目录（保留，可能需要先执行 tailscale logout）\n'
  fi
  _unins_report_printf "$report" '  %s/  日志与卸载记录（保留，可手动删除）\n' "${DEBNAS_LOG_ROOT}"
  _unins_report_printf "$report" '\n'

  _unins_report_printf "$report" '%s\n' "六、说明"
  _unins_report_printf "$report" '  1. 本次卸载只移除 DebNAS 自身内容，系统配置、软件包和服务均未改动。\n'
  _unins_report_printf "$report" '  2. 需要恢复或清理的项目，请按上表路径自行判断并手动操作。\n'
  _unins_report_printf "$report" '  3. ACL、防火墙自定义规则、用户组变更等未逐项记录，请按需检查。\n'
  _unins_report_printf "$report" '  4. 日志与卸载记录保留在 %s，确认无用后可手动删除该目录。\n' "${DEBNAS_LOG_ROOT}"
  _unins_report_printf "$report" '\n'

  if [[ "${_UNINS_REPORT_FAILED:-0}" -eq 1 ]]; then
    log_error "变更记录写入不完整：${report}"
    return 1
  fi
  [[ -s "$report" ]] || {
    log_error "变更记录内容为空：${report}"
    return 1
  }
  _UNINS_REPORT_PATH="$report"
  return 0
}

# 记录一个失败项
# 参数：$1 - 说明
_unins_record_failure() {
  local item="$1"
  _UNINS_FAILED_COUNT=$((_UNINS_FAILED_COUNT + 1))
  if [[ -n "${_UNINS_FAILED_ITEMS:-}" ]]; then
    _UNINS_FAILED_ITEMS+=$'\n'
  fi
  _UNINS_FAILED_ITEMS+="  - ${item}"
  return 0
}

# 移除 root crontab 中的 DebNAS 条目
# 返回：0 成功或无条目，1 失败
_unins_remove_cron() {
  if declare -F debnas_locked &>/dev/null && [[ -z "${_DEBNAS_LOCKS_HELD[cron]:-}" ]]; then
    debnas_locked cron _unins_remove_cron
    return
  fi
  local raw="" rc=0 filtered="" grep_rc=0
  raw=$(crontab -l 2>&1) || rc=$?
  if [[ "$rc" -ne 0 ]]; then
    if [[ "$raw" == *"no crontab"* ]]; then
      log_detail "root 没有 crontab，跳过"
      return 0
    fi
    log_warning "读取 crontab 失败：${raw}"
    _unins_record_failure "读取 root crontab 失败"
    return 1
  fi
  if [[ "$raw" != *"${CRON_MARKER:-# DEBNAS-CRON:}"* ]]; then
    log_detail "未发现 DebNAS 定时任务"
    return 0
  fi

  filtered=$(printf '%s\n' "$raw" | grep -vE '# DEBNAS-CRON: [A-Za-z0-9_][A-Za-z0-9_.-]*[[:space:]]*$') || grep_rc=$?
  if [[ "$grep_rc" -eq 0 ]]; then
    if [[ -z "$filtered" ]]; then
      if ! crontab -r 2>/dev/null; then
        log_warning "清理 DebNAS 定时任务失败，请手动检查 root crontab"
        _unins_record_failure "清理 root crontab"
        return 1
      fi
    elif ! printf '%s\n' "$filtered" | crontab - 2>/dev/null; then
      log_warning "清理 DebNAS 定时任务失败，请手动检查 root crontab"
      _unins_record_failure "写回 root crontab"
      return 1
    fi
  elif [[ "$grep_rc" -eq 1 ]]; then
    if ! crontab -r 2>/dev/null; then
      log_warning "清理 DebNAS 定时任务失败，请手动检查 root crontab"
      _unins_record_failure "移除 root crontab"
      return 1
    fi
  else
    log_warning "读取/过滤 crontab 失败，未修改定时任务"
    _unins_record_failure "过滤 root crontab"
    return 1
  fi
  log_info "已移除 DebNAS 定时任务"
  return 0
}

# 移除一个自有目录或文件
# 参数：$1 - 路径；$2 - 显示名（可选）
# 返回：0 已移除或不存在，1 失败或拒绝
_unins_remove_path() {
  local path="$1" label="${2:-$1}"
  if [[ -z "$path" ]]; then
    return 0
  fi
  if [[ ! -e "$path" && ! -L "$path" ]]; then
    log_detail "已不存在：${label}"
    return 0
  fi
  if ! _unins_path_safe "$path"; then
    log_warning "拒绝删除不安全的路径：${path}"
    _unins_record_failure "拒绝删除不安全路径 ${path}"
    return 1
  fi
  # 自有目录不跟随符号链接；删除链接本身会留下目标，按跳过处理
  if [[ -L "$path" ]]; then
    log_warning "跳过符号链接：${path}"
    _unins_record_failure "跳过符号链接 ${path}"
    return 1
  fi
  if [[ -d "$path" ]] && command -v findmnt &>/dev/null; then
    local nested_mount=""
    nested_mount=$(findmnt -rn -o TARGET 2>/dev/null | awk -v p="${path%/}/" 'index($0,p) == 1 { print; exit }')
    if [[ -n "$nested_mount" ]]; then
      log_warning "跳过包含嵌套挂载的目录：${path}（${nested_mount}）"
      _unins_record_failure "跳过包含嵌套挂载的目录 ${path}"
      return 1
    fi
  fi
  if rm -rf -- "$path" 2>/dev/null; then
    log_info "已移除：${label}"
    _UNINS_REMOVED_COUNT=$((_UNINS_REMOVED_COUNT + 1))
    return 0
  fi
  log_warning "未能移除：${label}"
  _unins_record_failure "未能移除 ${path}"
  return 1
}

# 把执行结果追加到变更记录
# 参数：无
_unins_report_finish() {
  local report="${_UNINS_REPORT_PATH:-}" now
  [[ -n "$report" && -f "$report" ]] || return 0
  printf -v now '%(%Y-%m-%d %H:%M:%S)T' -1
  _unins_report_printf "$report" '%s\n' "七、执行结果"
  _unins_report_printf "$report" '  完成时间：%s\n' "$now"
  _unins_report_printf "$report" '  已移除项目：%s\n' "${_UNINS_REMOVED_COUNT:-0}"
  _unins_report_printf "$report" '  失败项目：%s\n' "${_UNINS_FAILED_COUNT:-0}"
  if [[ -n "${_UNINS_FAILED_ITEMS:-}" ]]; then
    _unins_report_printf "$report" '%s\n' "$_UNINS_FAILED_ITEMS"
  fi
  _unins_report_printf "$report" '\n'
  if [[ "${_UNINS_REPORT_FAILED:-0}" -eq 1 ]]; then
    log_warning "变更记录执行结果写入失败：${report}"
    return 1
  fi
  return 0
}

# ==================== 公共接口 ====================

# 执行卸载
# 参数：无
# 返回：0 全部完成，1 有失败项或未生成记录
# 说明：调用前必须已执行 uninstall_report_write；系统配置与软件包不会被修改
uninstall_execute() {
  if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    log_error "卸载需要 root 权限"
    return 1
  fi
  if [[ -z "${_UNINS_REPORT_PATH:-}" || ! -f "${_UNINS_REPORT_PATH}" ]]; then
    log_error "变更记录未生成，已停止卸载"
    return 1
  fi
  : "${_UNINS_REMOVED_COUNT:=0}"
  : "${_UNINS_FAILED_COUNT:=0}"
  : "${_UNINS_FAILED_ITEMS:=}"

  if ! deploy_lock; then
    _unins_record_failure "获取更新锁失败（可能有其他安装/更新正在进行）"
    _unins_report_finish
    return 1
  fi

  _unins_remove_cron || true

  local pam_rc=0
  login_notify_pam_sync "" &>/dev/null || pam_rc=$?
  if [[ "$pam_rc" -eq 2 ]]; then
    log_warning "移除登录通知 PAM 配置失败，请手动检查 ${DEBNAS_PAM_SESSION_FILE}"
    _unins_record_failure "移除登录通知 PAM 配置"
  elif [[ "$pam_rc" -eq 0 ]]; then
    log_info "已移除登录通知配置"
  else
    log_detail "未发现登录通知配置"
  fi

  if [[ -n "${DEBNAS_LEGACY_NOTIFY_EMAIL_FILE:-}" && -L "${DEBNAS_LEGACY_NOTIFY_EMAIL_FILE}" ]]; then
    if rm -f -- "${DEBNAS_LEGACY_NOTIFY_EMAIL_FILE}" 2>/dev/null; then
      log_info "已移除通知邮箱兼容链接"
    else
      log_warning "未能移除通知邮箱兼容链接：${DEBNAS_LEGACY_NOTIFY_EMAIL_FILE}"
      _unins_record_failure "移除通知邮箱兼容链接"
    fi
  fi

  if [[ -n "${DEBNAS_LEGACY_LOGIN_NOTIFY_SCRIPT:-}" && -f "${DEBNAS_LEGACY_LOGIN_NOTIFY_SCRIPT}" ]]; then
    if rm -f -- "${DEBNAS_LEGACY_LOGIN_NOTIFY_SCRIPT}" 2>/dev/null; then
      log_info "已移除旧版登录通知脚本"
    else
      log_warning "未能移除旧版登录通知脚本：${DEBNAS_LEGACY_LOGIN_NOTIFY_SCRIPT}"
      _unins_record_failure "移除旧版登录通知脚本"
    fi
  fi

  if [[ -e "${DEBNAS_BIN}" || -L "${DEBNAS_BIN}" ]]; then
    if _unins_wrapper_ok "${DEBNAS_BIN}"; then
      if _unins_path_safe "${DEBNAS_BIN}"; then
        if rm -f -- "${DEBNAS_BIN}" 2>/dev/null; then
          log_info "已移除全局命令：${DEBNAS_BIN}"
          _UNINS_REMOVED_COUNT=$((_UNINS_REMOVED_COUNT + 1))
        else
          log_warning "未能移除全局命令：${DEBNAS_BIN}"
          _unins_record_failure "移除全局命令"
        fi
      else
        log_warning "拒绝删除不安全的全局命令路径：${DEBNAS_BIN}"
        _unins_record_failure "拒绝删除全局命令路径"
      fi
    else
      log_warning "全局命令不是 DebNAS 生成的包装脚本，已跳过：${DEBNAS_BIN}"
    fi
  fi

  _unins_remove_path "${DEBNAS_OPT_DIR}" "${DEBNAS_OPT_DIR}/" || true
  _unins_remove_path "${DEBNAS_OPT_DIR%/*}/.${DEBNAS_OPT_DIR##*/}.old" "部署残留 .old" || true
  _unins_remove_path "${DEBNAS_OPT_DIR%/*}/.${DEBNAS_OPT_DIR##*/}.new" "部署残留 .new" || true
  _unins_remove_path "${DEBNAS_ETC_DIR}" "${DEBNAS_ETC_DIR}/" || true
  _unins_remove_path "${DEBNAS_VAR_DIR}" "${DEBNAS_VAR_DIR}/" || true
  # 日志目录与卸载记录保留，由用户手动删除
  _unins_remove_path "${DEBNAS_LIBEXEC_DIR}" "${DEBNAS_LIBEXEC_DIR}/" || true
  if [[ -n "${DEBNAS_TMP_BASE:-}" ]]; then
    _unins_remove_path "${DEBNAS_TMP_BASE}" "${DEBNAS_TMP_BASE}/" || true
  fi
  if [[ "${DEBNAS_TMP_BASE:-}" != "/tmp/debnas" ]]; then
    _unins_remove_path "/tmp/debnas" "/tmp/debnas/（旧版临时目录）" || true
  fi

  _unins_report_finish
  deploy_unlock || true

  if [[ "${_UNINS_FAILED_COUNT:-0}" -ne 0 ]]; then
    log_warning "部分项目未能移除，请按变更记录手动检查"
    return 1
  fi
  log_success "DebNAS 已卸载"
  return 0
}
