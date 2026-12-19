#!/bin/bash
# threat-ips: 定时更新逻辑模块

set -euo pipefail
IFS=$'\n\t'

# ==================== 并发控制 ====================
# 定时任务与手动操作互斥，避免两个进程同时增删 IPSet
# 锁统一由 tempfile.sh 的 lock_acquire 管理（属主/符号链接校验）
_THREAT_LOCK_FD=""
# 参数：$1 - 等待秒数（0 表示不等待）
acquire_update_lock() {
  local wait_seconds="${1:-0}"
  _THREAT_LOCK_FD=""
  [[ "$wait_seconds" =~ ^[0-9]+$ ]] || wait_seconds=0
  if [[ "$wait_seconds" -gt 0 ]]; then
    lock_acquire "threat-ips" _THREAT_LOCK_FD --timeout "$wait_seconds" --required
  else
    lock_acquire "threat-ips" _THREAT_LOCK_FD --nonblock --required
  fi
}

release_update_lock() {
  lock_release "${_THREAT_LOCK_FD:-}"
  _THREAT_LOCK_FD=""
}

# ==================== 自动更新管理 ====================

# 是否在启用时交互确认定时规则：stdin 是终端，且非一键部署 / cron 模式
# 返回：0 询问，1 直接使用当前规则或默认值
_threat_cron_prompt_enabled() {
  [[ -t 0 ]] || return 1
  [[ "${DEBNAS_SOLUTION_MODE:-0}" != "1" ]] || return 1
  [[ "${DEBNAS_CRON_MODE:-0}" != "1" ]] || return 1
  return 0
}

enable_auto_update() {
  local threat_level input schedule default_schedule rule_input

  print_prompt "请输入威胁等级（0-100，留空使用默认：${DEFAULT_THREAT_LEVEL}）："
  read -r input || true
  threat_level="${input:-${DEFAULT_THREAT_LEVEL}}"
  if ! [[ "${threat_level}" =~ ^(0|[1-9][0-9]?|100)$ ]] \
    || [[ "${threat_level}" -lt 0 ]] || [[ "${threat_level}" -gt 100 ]]; then
    log_warning \
      "无效威胁等级：${threat_level}，使用默认：${DEFAULT_THREAT_LEVEL}"
    threat_level=${DEFAULT_THREAT_LEVEL}
  fi
  THREAT_LEVEL=${threat_level}
  export THREAT_LEVEL

  # 定时规则默认沿用当前已注册规则，未注册时取模块默认值
  default_schedule=$(cron_get_schedule "threat-ips" 2>/dev/null) || default_schedule=""
  [[ -n "${default_schedule}" ]] || default_schedule="${DEFAULT_UPDATE_CRON}"

  if _threat_cron_prompt_enabled; then
    print_prompt "请输入定时更新规则（留空使用 ${default_schedule}）："
    read -r rule_input || true
    if [[ -z "${rule_input}" ]]; then
      schedule="${default_schedule}"
    elif cron_validate_schedule "${rule_input}"; then
      schedule="${rule_input}"
    else
      log_warning "无效定时规则：${rule_input}，使用默认：${default_schedule}"
      schedule="${default_schedule}"
    fi
  else
    schedule="${default_schedule}"
  fi

  init_data_dir
  if [[ ! -d "${LOG_DIR}" ]]; then
    log_detail "创建日志目录：${LOG_DIR}"
    mkdir -p "${LOG_DIR}" || {
      log_error "创建日志目录失败：${LOG_DIR}"
      return 1
    }
    chmod 755 "${LOG_DIR}"
  fi

  printf "THREAT_LEVEL=%s\n" "${threat_level}" > "${CONFIG_FILE}" || {
    log_error "写入配置文件失败：${CONFIG_FILE}"
    return 1
  }
  chmod 644 "${CONFIG_FILE}" 2>/dev/null

  # 先落功能状态：失败时不注册定时任务，避免留下会执行却未启用的条目
  if ! feature_enable "threat-ips"; then
    log_error "保存功能状态失败，威胁 IP 未启用"
    return 1
  fi

  # 定时任务写入失败不阻断启用：封禁仍可手动更新
  local cron_written=1
  if ! cron_register "threat-ips" "${schedule}"; then
    cron_written=0
    log_warning "定时任务写入失败，封禁已启用但不会自动更新"
  fi

  if ! update_threat_ips "${threat_level}"; then
    if [[ "${cron_written}" -eq 1 ]]; then
      log_warning \
        "首次更新失败，但自动更新已启用（将在下次定时任务时重试）"
    else
      log_warning \
        "首次更新失败，且定时任务未生效；请手动更新或重新启用"
    fi
  fi
  if [[ "${cron_written}" -eq 1 ]]; then
    log_info "威胁 IP 封禁已启用（等级 ${threat_level}）"
  else
    log_info "封禁已启用（定时更新未生效）"
  fi
  module_mark_action
}

disable_auto_update() {
  local fw_lock_fd=""
  if ! acquire_update_lock 300; then
    log_error "另一个威胁 IP 更新任务仍在运行，请稍后重试"
    return 1
  fi

  # 与 firewall 模块共用 firewalld 锁：清理 IPSet 期间不允许另一个进程改写防火墙
  if ! lock_acquire firewalld fw_lock_fd --timeout 30 --required; then
    release_update_lock
    log_error "等待 firewalld 锁超时，另一个防火墙操作正在进行，请稍后重试"
    return 1
  fi

  # 先清理防火墙：清理失败时不改功能/定时任务，避免“已禁用但封禁仍在”
  if ! remove_all_ips; then
    lock_release "$fw_lock_fd"
    release_update_lock
    log_error "防火墙封禁清理未完成，威胁 IP 未禁用；请确认 Firewalld 正常运行后重试"
    return 1
  fi
  lock_release "$fw_lock_fd"
  if ! feature_disable "threat-ips"; then
    release_update_lock
    log_error "保存功能状态失败，威胁 IP 未完全禁用"
    return 1
  fi
  if ! cron_unregister "threat-ips"; then
    release_update_lock
    log_error "移除定时任务失败，威胁 IP 未完全禁用"
    return 1
  fi

  if [[ -f "${CONFIG_FILE}" ]]; then
    log_detail "删除配置文件：${CONFIG_FILE}"
    rm -f "${CONFIG_FILE}" || {
      log_error "删除配置文件失败：${CONFIG_FILE}"
      exit "${ERROR_GENERAL}"
    }
  fi
  # CRON_SCRIPT_PATH 清理（兼容旧版安装残留的文件）
  if [[ -f "${CRON_SCRIPT_PATH}" ]]; then
    log_detail "删除旧版脚本文件：${CRON_SCRIPT_PATH}"
    rm -f "${CRON_SCRIPT_PATH}" 2>/dev/null || true
  fi
  if [[ -d "${DATA_DIR}" ]]; then
    if [[ -z "$(ls -A "${DATA_DIR}" 2>/dev/null)" ]]; then
      log_detail "删除数据目录：${DATA_DIR}"
      rmdir "${DATA_DIR}" 2>/dev/null || true
    else
      log_warning "数据目录 ${DATA_DIR} 非空，保留目录"
    fi
  fi

  release_update_lock
  log_success "威胁 IP 已禁用"
  module_mark_action
}

# 写入本地应用状态文件（诊断用途，不参与"是否需要写入防火墙"的判断）
# 参数：$1 - 威胁等级；$2/$3 - 最终 IPv4/IPv6 列表文件
# 返回：恒为 0；写入失败只告警，不影响已成功应用的防火墙结果（设计 §6.3）
write_applied_state() {
  local threat_level="${1:-}" v4_file="${2:-}" v6_file="${3:-}"
  local state_file="${STATE_FILE:-${DATA_DIR}/applied.state}"
  local c4 c6 digest applied_at content rc=0

  if [[ -z "${state_file}" || ! -r "${v4_file}" || ! -r "${v6_file}" ]]; then
    log_warning "跳过应用状态写入（参数无效）：${state_file:-<空>}"
    return 0
  fi

  if ! c4=$(LC_ALL=C awk 'END { print NR + 0 }' "${v4_file}") \
    || ! c6=$(LC_ALL=C awk 'END { print NR + 0 }' "${v6_file}") \
    || ! digest=$(cat -- "${v4_file}" "${v6_file}" | sha256sum | LC_ALL=C awk '{ print $1 }'); then
    log_warning "生成应用状态失败（不影响本次封禁）：${state_file}"
    return 0
  fi
  applied_at=$(date -Iseconds 2>/dev/null) || applied_at=$(date '+%Y-%m-%dT%H:%M:%S%z')

  content="ipv4_entries=${c4}"$'\n'"ipv6_entries=${c6}"$'\n'"content_sha256=${digest}"$'\n'"threat_level=${threat_level}"$'\n'"applied_at=${applied_at}"
  write_file_if_changed "${state_file}" "${content}" "644" 1 || rc=$?
  # 0 已写入、1 内容未变均视为成功；其余只告警，不改变已应用的封禁结果
  if [[ ${rc} -ne 0 && ${rc} -ne 1 ]]; then
    log_warning "写入应用状态文件失败（诊断文件，不影响本次封禁）：${state_file}"
  fi
  return 0
}

# 更新威胁 IP 封禁：校验等级 → 加锁 → 载入快照 → 下载 → 解析 → 确保结构 → 应用 → 登记 → 写状态
# 失败路径一律释放锁并返回 1；下载/解析/查询失败发生在任何写入之前，现有封禁保持不变
update_threat_ips() {
  local threat_level="${1:-${THREAT_LEVEL:-${DEFAULT_THREAT_LEVEL}}}"
  local temp_gz temp_txt temp_file_ipv4 temp_file_ipv6
  local state_rc=0 count4=0 count6=0 fw_lock_fd=""

  if ! [[ "${threat_level}" =~ ^(0|[1-9][0-9]?|100)$ ]] \
    || [[ "${threat_level}" -lt 0 || "${threat_level}" -gt 100 ]]; then
    log_warning \
      "无效威胁等级：${threat_level}，使用默认：${DEFAULT_THREAT_LEVEL}"
    threat_level=${DEFAULT_THREAT_LEVEL}
  fi

  if ! acquire_update_lock 0; then
    log_warning "另一个威胁 IP 更新任务正在运行，跳过本次更新"
    return 1
  fi

  temp_gz=$(create_temp_file "threat" ".gz") || { release_update_lock; return 1; }
  temp_txt=$(create_temp_file "threat" ".txt") || { release_update_lock; return 1; }
  temp_file_ipv4=$(create_temp_file "valid_ips_ipv4" ".txt") || { release_update_lock; return 1; }
  temp_file_ipv6=$(create_temp_file "valid_ips_ipv6" ".txt") || { release_update_lock; return 1; }

  if ! download_threat_list "${threat_level}" "${temp_gz}" "${temp_txt}"; then
    log_error "下载威胁 IP 列表失败，终止更新"
    release_update_lock
    return 1
  fi

  if ! process_ip_list "${temp_txt}" "${temp_file_ipv4}" "${temp_file_ipv6}"; then
    log_error "处理 IP 列表失败，保留现有封禁并终止更新"
    release_update_lock
    return 1
  fi

  # 最终列表行数（应用前后的用户可读汇总都以此为准）
  count4=$(_fw_state_count "${temp_file_ipv4}") || count4=0
  count6=$(_fw_state_count "${temp_file_ipv6}") || count6=0
  log_info "正在更新防火墙规则：IPv4 ${count4} 条、IPv6 ${count6} 条…"

  # 与 firewall 模块共用 firewalld 锁：两者都会用 firewall-cmd 改写同一份永久配置
  if ! lock_acquire firewalld fw_lock_fd --timeout 30 --required; then
    log_error "等待 firewalld 锁超时，另一个防火墙操作正在进行，终止更新"
    release_update_lock
    return 1
  fi

  # 取得 firewalld 锁之后再读取快照，避免下载/解析期间其他 firewall 操作已改动区域/IPSet 后仍用旧状态。
  fw_state_invalidate
  state_rc=0
  fw_state_load || state_rc=$?
  if [[ ${state_rc} -ne 0 ]]; then
    log_error "无法查询防火墙状态（Firewalld 未运行或无权限），终止更新"
    lock_release "$fw_lock_fd"
    release_update_lock
    return 1
  fi

  if ! fw_ensure_structure; then
    log_error "确保 IPSet 结构失败，终止更新"
    lock_release "$fw_lock_fd"
    release_update_lock
    return 1
  fi

  # 记录本次是否真正写入防火墙，用于结尾提示“已更新”还是“无变化”
  _FW_SYNC_CHANGED=0

  if ! fw_apply_family IPv4 "${temp_file_ipv4}"; then
    log_error "IPv4 封禁应用失败，终止更新"
    lock_release "$fw_lock_fd"
    release_update_lock
    return 1
  fi
  if ! fw_apply_family IPv6 "${temp_file_ipv6}"; then
    log_error "IPv6 封禁应用失败，终止更新"
    lock_release "$fw_lock_fd"
    release_update_lock
    return 1
  fi

  register_threat_manifest
  # 状态文件仅诊断用途：写入失败只告警，不改变已成功的封禁结果
  write_applied_state "${threat_level}" "${temp_file_ipv4}" "${temp_file_ipv6}"

  lock_release "$fw_lock_fd"
  release_update_lock
  if [[ "${_FW_SYNC_CHANGED:-0}" -eq 1 ]]; then
    log_info "威胁 IP 列表已更新：IPv4 ${count4} 条、IPv6 ${count6} 条"
  else
    log_info "威胁 IP 列表无变化，未改动防火墙"
  fi
  return 0
}
