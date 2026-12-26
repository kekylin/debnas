#!/bin/bash
# @module: auto-updates
# @name: 自动安全更新
# @category: 安全防护
# @depends:
# @version: 1.3.1
# @order: 41
# @interactive: true
# @cron: true
# @cron_schedule: 15 1 * * *
# 功能：按 DebNAS 定时任务自动安装 Debian 安全更新，并发送更新/重启通知（独立开关）

set -euo pipefail
IFS=$'\n\t'

# 加载公共模块，确保依赖函数和常量可用
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${SCRIPT_DIR}/lib/bootstrap.sh"

REQUIRED_CMDS=(grep awk)

# 由本模块管理的 APT 配置：启用时写入仅安全源策略，禁用时写入显式停用策略
_AU_POLICY_FILE="/etc/apt/apt.conf.d/52debnas-security-updates"
_AU_MARKER="// DebNAS 自动安全更新"
_AU_ENABLED_MARKER="// DebNAS 自动安全更新：已启用"
_AU_DISABLED_MARKER="// DebNAS 自动安全更新：已禁用"
# 旧版 security 模块写入的同一路径文件标识（用于迁移识别）
_AU_LEGACY_MARKER="// DebNAS：仅自动安装 Debian 安全更新"

# 使用 DebNAS cron 时关闭 Debian 自带的 APT 定时器，避免两套调度重复
_AU_TIMERS=(apt-daily.timer apt-daily-upgrade.timer)

# 启用策略：定时由 DebNAS cron 控制，系统 APT 定时器不自动升级
# Debian 内置邮件由 DebNAS 统一更新报告替代，不再写入 Unattended-Upgrade::Mail
_au_policy_enabled_content() {
  cat <<'APTEOF'
// DebNAS 自动安全更新：已启用（由 auto-updates 模块管理）
// 定时由 DebNAS cron 控制；系统 APT 定时器不自动升级
APT::Periodic::Update-Package-Lists "0";
APT::Periodic::Download-Upgradeable-Packages "0";
APT::Periodic::Unattended-Upgrade "0";
#clear Unattended-Upgrade::Origins-Pattern;
Unattended-Upgrade::Origins-Pattern {
    "origin=Debian,codename=${distro_codename},label=Debian-Security";
    "origin=Debian,codename=${distro_codename}-security,label=Debian-Security";
    };
Unattended-Upgrade::Automatic-Reboot "false";
Unattended-Upgrade::Remove-Unused-Dependencies "false";
Unattended-Upgrade::SyslogEnable "true";
DPkg::Options { "--force-confold"; };
APTEOF
}

# 禁用策略：显式覆盖旧配置（包括 20auto-upgrades 中的 1），不自动安装安全更新
_au_policy_disabled_content() {
  cat <<'APTEOF'
// DebNAS 自动安全更新：已禁用（由 auto-updates 模块管理）
APT::Periodic::Update-Package-Lists "0";
APT::Periodic::Download-Upgradeable-Packages "0";
APT::Periodic::Unattended-Upgrade "0";
APTEOF
}

# 配置是否由 DebNAS 管理（新标记或旧 security 模块标记）
_au_is_managed() {
  [[ -f "$_AU_POLICY_FILE" ]] || return 1
  grep -qF "$_AU_MARKER" "$_AU_POLICY_FILE" 2>/dev/null && return 0
  grep -qF "$_AU_LEGACY_MARKER" "$_AU_POLICY_FILE" 2>/dev/null && return 0
  return 1
}

# 当前策略是否为启用状态
_au_is_enabled() {
  [[ -f "$_AU_POLICY_FILE" ]] || return 1
  grep -qF "$_AU_ENABLED_MARKER" "$_AU_POLICY_FILE" 2>/dev/null
}

# 当前策略是否为禁用状态
_au_is_disabled() {
  [[ -f "$_AU_POLICY_FILE" ]] || return 1
  grep -qF "$_AU_DISABLED_MARKER" "$_AU_POLICY_FILE" 2>/dev/null
}

# 通知邮箱状态：0 已配置；1 未配置；2 需 root 查看
_au_mail_state() {
  local mail_file="" mail=""
  mail_file=$(notify_email_file 2>/dev/null) || mail_file=""
  if [[ -n "$mail_file" && -e "$mail_file" && ! -r "$mail_file" ]]; then
    return 2
  fi
  mail=$(notify_email_get 2>/dev/null) || mail=""
  [[ -n "$mail" ]] || return 1
  return 0
}

# 读取并校验通知邮箱；非法时输出空并告警
# 计算启用时要使用的定时表达式：已有自定义表达式优先，否则使用 @cron_schedule
_au_resolve_schedule() {
  local schedule=""
  schedule=$(cron_get_schedule "auto-updates" 2>/dev/null) || schedule=""
  if [[ -z "$schedule" ]]; then
    schedule=$(get_module_field "auto-updates" "cron_schedule" "15 1 * * *" 2>/dev/null) || schedule=""
  fi
  [[ -n "$schedule" ]] || schedule="15 1 * * *"
  printf '%s' "$schedule"
}

# 启用时询问运行频率；空输入或非法表达式回退默认值
_au_prompt_schedule() {
  local default_schedule="" input=""
  default_schedule=$(_au_resolve_schedule)
  input=$(ui_input "请输入定时表达式（留空使用默认 $(cron_describe "$default_schedule")）" "$default_schedule")
  if [[ -z "$input" ]]; then
    printf '%s' "$default_schedule"
    return 0
  fi
  if cron_validate_schedule "$input"; then
    printf '%s' "$input"
  else
    log_warning "无效定时表达式：${input}，使用默认：${default_schedule}"
    printf '%s' "$default_schedule"
  fi
}

# 确保 Debian 自带的 APT 定时器处于停用状态；仅在需要变更时逐项操作
_au_keep_system_timers_disabled() {
  local timer rc=0 changed=0
  for timer in "${_AU_TIMERS[@]}"; do
    if ! systemctl is-enabled --quiet "$timer" 2>/dev/null \
      && ! systemctl is-active --quiet "$timer" 2>/dev/null; then
      continue
    fi
    changed=1
    service_ensure "$timer" stopped || { log_warning "停止 ${timer} 失败"; rc=1; }
    service_ensure "$timer" disabled || { log_warning "禁用 ${timer} 失败"; rc=1; }
  done
  if [[ "$changed" -eq 0 ]]; then
    log_info "系统自带 APT 定时器保持停用"
  else
    log_info "系统自带 APT 定时器已停止并禁用"
  fi
  return "$rc"
}

# 启用失败时恢复启用前的策略文件（不把半启用状态留给用户）
# 参数：$1 - 之前是否存在（0/1）  $2 - 原内容
_au_restore_policy_after_failed_enable() {
  local existed="$1" content="$2"
  if [[ "$existed" -eq 1 ]]; then
    write_file_if_changed "$_AU_POLICY_FILE" "$content" "" 1 \
      || { log_error "回滚启用前策略失败：${_AU_POLICY_FILE}"; return 1; }
  else
    rm -f -- "$_AU_POLICY_FILE" \
      || { log_error "回滚新写入的策略失败：${_AU_POLICY_FILE}"; return 1; }
  fi
  return 0
}

# 启用自动安全更新：写策略、记录功能状态、注册 DebNAS 定时任务
module_enable_feature() {
  log_info "启用自动安全更新"

  local schedule=""
  if [[ "${DEBNAS_SOLUTION_MODE:-0}" != "1" && -t 0 && -t 1 ]]; then
    schedule=$(_au_prompt_schedule)
  else
    schedule=$(_au_resolve_schedule)
  fi

  apt_install_packages unattended-upgrades || {
    log_error "安装 unattended-upgrades 失败"
    log_warning "请先运行「配置软件源」，或手动执行 apt install unattended-upgrades"
    return 1
  }

  local mail="" content="" wrc=0
  mail=$(notify_email_get 2>/dev/null) || mail=""
  if [[ -z "$mail" ]]; then
    log_warning "未配置通知邮箱，自动更新结果不会发送邮件（请先运行「配置邮件账户」）"
  fi
  content=$(_au_policy_enabled_content)
  local old_policy_existed=0 old_policy_content=""
  if [[ -f "$_AU_POLICY_FILE" ]]; then
    old_policy_existed=1
    if ! old_policy_content=$(<"$_AU_POLICY_FILE"); then
      log_error "无法读取现有更新策略，拒绝覆盖：${_AU_POLICY_FILE}"
      return 1
    fi
  fi

  write_file_if_changed "$_AU_POLICY_FILE" "$content" || wrc=$?
  case "$wrc" in
    0) log_success "已写入安全更新策略（仅安全源）" ;;
    1) log_detail "安全更新策略未变更" ;;
    *) log_error "写入 ${_AU_POLICY_FILE} 失败"; return 1 ;;
  esac

  if command -v apt-config >/dev/null 2>&1; then
    if ! apt-config dump 2>/dev/null | grep -qF 'Unattended-Upgrade::Automatic-Reboot "false"'; then
      log_warning "apt 配置校验未通过：未检测到 Automatic-Reboot=false"
    fi
  fi

  feature_enable "auto-updates" || {
    log_error "记录功能状态失败"
    _au_restore_policy_after_failed_enable "$old_policy_existed" "$old_policy_content" \
      || log_warning "策略回滚未完成，请检查 ${_AU_POLICY_FILE}"
    return 1
  }

  if ! cron_register "auto-updates" "$schedule"; then
    log_error "注册定时任务失败"
    feature_disable "auto-updates" || true
    _au_restore_policy_after_failed_enable "$old_policy_existed" "$old_policy_content" \
      || log_warning "策略回滚未完成，请检查 ${_AU_POLICY_FILE}"
    return 1
  fi

  # 功能状态与 DebNAS cron 都就绪后，再关闭 Debian 自带 APT 定时器，避免两套调度；
  # 前面的步骤失败时不会留下“系统原生定时器已停但 DebNAS 未启用”的半状态。
  _au_keep_system_timers_disabled || log_warning "部分系统 APT 定时器未能关闭；策略已设为不升级，不会重复安装"

  log_success "自动安全更新已启用（定时：${schedule}，$(cron_describe "$schedule")）"
  if [[ -n "$mail" ]]; then
    log_success "更新报告将发送至 ${mail}"
  fi
  if declare -F module_mark_action >/dev/null 2>&1; then
    module_mark_action
  fi
  return 0
}

# 禁用自动安全更新：停用功能、写停用策略、移除定时任务
module_disable_feature() {
  log_info "禁用自动安全更新"
  if [[ -f "$_AU_POLICY_FILE" ]] && ! _au_is_managed; then
    log_error "${_AU_POLICY_FILE} 不是 DebNAS 管理的配置，拒绝覆盖"
    return 1
  fi

  feature_disable "auto-updates" || { log_error "记录功能状态失败"; return 1; }

  local content="" wrc=0 rc=0
  content=$(_au_policy_disabled_content)
  write_file_if_changed "$_AU_POLICY_FILE" "$content" || wrc=$?
  case "$wrc" in
    0) log_success "已写入停用策略（不再安装安全补丁）" ;;
    1) log_detail "停用策略未变更" ;;
    *) log_error "写入 ${_AU_POLICY_FILE} 失败"; rc=1 ;;
  esac

  if ! cron_unregister "auto-updates"; then
    log_warning "移除定时任务失败；功能已停用，定时执行会自行跳过"
    rc=1
  fi

  # 保持 Debian 自带 APT 定时器停用；若已被外部重新启用，则重新停止
  _au_keep_system_timers_disabled || { log_warning "部分系统 APT 定时器未能停用"; rc=1; }

  if [[ "$rc" -eq 0 ]]; then
    log_success "自动安全更新已禁用"
    if declare -F module_mark_action >/dev/null 2>&1; then
      module_mark_action
    fi
  fi
  return "$rc"
}

# 是否存在系统重启要求（由 Debian 软件包维护脚本写入）
_au_reboot_required() {
  [[ -e /run/reboot-required ]]
}

# 输出触发系统重启要求的软件包（每行一个，转换为空格分隔）
_au_reboot_packages() {
  local file=""
  for file in /run/reboot-required.pkgs /var/run/reboot-required.pkgs; do
    [[ -r "$file" ]] || continue
    tr '\n' ' ' < "$file" | sed 's/[[:space:]]*$//'
    return 0
  done
  return 1
}

# 采集已安装软件包的“包名+版本”快照
_au_pkg_snapshot() {
  local out="$1"
  [[ -n "$out" ]] || return 1
  dpkg-query -W -f='${db:Status-Status}\t${Package}\t${Version}\n' 2>/dev/null \
    | LC_ALL=C awk -F'\t' '$1 == "installed" { print $2 "\t" $3 }' \
    | LC_ALL=C sort > "$out" || return 1
  return 0
}

# 比较两个快照，输出 “包名<TAB>旧版本<TAB>新版本”；新增包旧版本为“未安装”
_au_pkg_changes() {
  local before="$1" after="$2"
  [[ -r "$before" && -r "$after" ]] || return 1
  LC_ALL=C awk -F'\t' '
    NR == FNR { old[$1] = $2; next }
    {
      if (!($1 in old)) {
        print $1 "\t未安装\t" $2
      } else if (old[$1] != $2) {
        print $1 "\t" old[$1] "\t" $2
      }
    }
  ' "$before" "$after"
}

# 格式化软件包变更列表（与 sys-patches 通知一致：包名 + 版本变化）
_au_format_changes() {
  local changes="$1" total=0 i=0 line pkg old_ver new_ver
  local -a lines=()
  [[ -n "$changes" ]] && mapfile -t lines <<< "$changes"
  total=${#lines[@]}
  for ((i = 0; i < total && i < 100; i++)); do
    line="${lines[i]}"
    IFS=$'\t' read -r pkg old_ver new_ver <<< "$line"
    printf '%s\n' "$pkg"
    if [[ "$old_ver" == "未安装" ]]; then
      printf '   新版本 %s\n\n' "$new_ver"
    else
      printf '   版本 %s 到 %s\n\n' "$old_ver" "$new_ver"
    fi
  done
  if (( total > 100 )); then
    printf '其余 %d 项详见日志\n' "$((total - 100))"
  fi
  return 0
}

# 更新报告主题（与项目其他通知一致：<事件>通知：<摘要>）
_au_report_subject() {
  local result="$1" count="$2" reboot="$3"
  case "$result" in
    failure) printf '安全更新通知：执行失败' ;;
    unknown) printf '安全更新通知：执行完成（变更清单不可用）' ;;
    *)
      if [[ "$reboot" -eq 1 ]]; then
        printf '安全更新通知：已安装 %s 个安全更新，需要系统重启' "$count"
      else
        printf '安全更新通知：已安装 %s 个安全更新，无需系统重启' "$count"
      fi
      ;;
  esac
}

# 更新报告正文（沿用项目通知的分节与结尾格式）
_au_report_body() {
  local result="$1" rc="$2" count="$3" changes_text="$4" reboot="$5"
  local reboot_pkgs="$6" error_tail="$7" now="" status=""

  now=$(date '+%Y-%m-%d %H:%M:%S')
  case "$result" in
    failure) status="失败" ;;
    unknown) status="成功（变更清单不可用）" ;;
    *) status="成功" ;;
  esac

  mail_section '摘要'
  mail_field '执行结果' "$status"
  if [[ "$result" == "failure" ]]; then
    mail_field '退出码' "$rc"
  fi
  mail_field '执行时间' "$now"
  mail_field '安全更新包' "${count} 个"

  if [[ -n "$error_tail" ]]; then
    mail_blank
    mail_section '失败摘要'
    printf '%s\n' "$error_tail"
  fi

  mail_blank
  mail_section "安全更新包变更（${count}）"
  if [[ -n "$changes_text" ]]; then
    printf '%s\n' "$changes_text"
  elif [[ "$result" == "failure" ]]; then
    printf '本次未生成变更清单\n'
  elif [[ "$result" == "unknown" ]]; then
    printf '变更清单不可用\n'
  else
    printf '无\n'
  fi

  mail_blank
  mail_section '重启信息'
  if [[ "$reboot" -eq 1 ]]; then
    mail_field '需要重启' '是'
    if [[ -n "$reboot_pkgs" ]]; then
      mail_field '触发软件包' "$reboot_pkgs"
    else
      mail_field '触发软件包' '系统未提供清单'
    fi
    mail_blank
    mail_section '操作提示'
    printf '本任务不执行系统重启；请由系统管理员在维护窗口手动执行。\n'
  else
    mail_field '需要重启' '否'
  fi

  mail_blank
  mail_section '执行日志'
  printf '/var/log/unattended-upgrades/\n'
  mail_footer
}

# 发送统一的 DebNAS 自动更新报告
_au_send_update_report() {
  local result="$1" rc="$2" count="$3" changes_text="$4" reboot="$5"
  local reboot_pkgs="$6" error_tail="$7"
  local mail="" subject="" body=""

  mail=$(notify_email_get 2>/dev/null) || mail=""
  if [[ -z "$mail" ]]; then
    log_detail "未配置通知邮箱，跳过自动更新报告"
    return 0
  fi
  if [[ "$mail" == *'"'* || "$mail" == *$'\n'* || "$mail" == *[[:space:]]* ]]; then
    log_warning "通知邮箱格式异常，跳过自动更新报告"
    return 0
  fi

  subject=$(_au_report_subject "$result" "$count" "$reboot")
  body=$(_au_report_body "$result" "$rc" "$count" "$changes_text" "$reboot" "$reboot_pkgs" "$error_tail")
  if ! printf '%s\n' "$body" | mail_send_t "$mail" "$subject"; then
    log_warning "自动更新报告发送失败"
  fi
  return 0
}

# 迁移旧策略：停用 unattended-upgrades 内置邮件，改由 DebNAS 统一发送
_au_migrate_policy() {
  _au_is_enabled || return 0
  grep -qF 'Unattended-Upgrade::Mail' "$_AU_POLICY_FILE" 2>/dev/null || return 0

  log_info "迁移自动安全更新策略：停用 unattended-upgrades 内置邮件，改由 DebNAS 发送统一报告"
  local content="" wrc=0
  content=$(_au_policy_enabled_content)
  write_file_if_changed "$_AU_POLICY_FILE" "$content" || wrc=$?
  if [[ "$wrc" -eq 2 ]]; then
    log_warning "策略迁移失败，可能仍会收到 unattended-upgrades 内置邮件"
    return 1
  fi
  log_success "已迁移为 DebNAS 统一更新报告"
}

# 定时任务模式：执行一次安全更新安装并发送统一报告
_au_run_cron() {
  if ! feature_enabled "auto-updates" 2>/dev/null; then
    log_info "自动安全更新未启用，跳过定时执行"
    return 0
  fi
  if ! _au_is_enabled; then
    log_warning "安全更新策略不是启用状态，跳过定时执行"
    return 0
  fi
  if ! command -v unattended-upgrade >/dev/null 2>&1; then
    log_error "未安装 unattended-upgrade，无法执行自动安全更新"
    return 1
  fi

  _au_migrate_policy || true

  local before="" after="" snapshot_ok=1 output="" rc=0
  local changes="" change_count=0 changes_text="" reboot=0 reboot_pkgs="" error_tail=""

  before=$(create_temp_file "auto-updates-pkgs-before" 2>/dev/null) || before=""
  after=$(create_temp_file "auto-updates-pkgs-after" 2>/dev/null) || after=""
  if [[ -z "$before" || -z "$after" ]] || ! _au_pkg_snapshot "$before"; then
    snapshot_ok=0
  fi

  if ! apt_update_safe; then
    _au_reboot_required && reboot=1
    reboot_pkgs=$(_au_reboot_packages) || reboot_pkgs=""
    _au_send_update_report failure 1 0 "" "$reboot" "$reboot_pkgs" "软件包列表更新失败，未执行安全更新" \
      || log_warning "自动更新失败报告发送失败"
    [[ -n "$before" ]] && rm -f -- "$before"
    [[ -n "$after" ]] && rm -f -- "$after"
    log_error "软件包列表刷新失败，本次自动更新跳过"
    return 1
  fi

  output=$(unattended-upgrade 2>&1) || rc=$?
  [[ -n "$output" ]] && printf '%s\n' "$output"

  if [[ "$snapshot_ok" -eq 1 ]] && ! _au_pkg_snapshot "$after"; then
    snapshot_ok=0
  fi
  if [[ "$snapshot_ok" -eq 1 ]]; then
    if ! changes=$(_au_pkg_changes "$before" "$after"); then
      snapshot_ok=0
      changes=""
    elif [[ -n "$changes" ]]; then
      change_count=$(printf '%s\n' "$changes" | grep -c . || true)
      changes_text=$(_au_format_changes "$changes")
    fi
  fi

  reboot=0
  _au_reboot_required && reboot=1
  reboot_pkgs=$(_au_reboot_packages) || reboot_pkgs=""

  if [[ "$rc" -ne 0 ]]; then
    error_tail=$(printf '%s\n' "$output" | tail -n 20)
    _au_send_update_report failure "$rc" "$change_count" "$changes_text" "$reboot" "$reboot_pkgs" "$error_tail" \
      || log_warning "自动更新失败报告发送失败"
    log_error "unattended-upgrade 执行失败（退出码 ${rc}）"
    [[ -n "$before" ]] && rm -f -- "$before"
    [[ -n "$after" ]] && rm -f -- "$after"
    return 1
  fi

  if [[ "$snapshot_ok" -eq 0 ]]; then
    _au_send_update_report unknown 0 0 "" "$reboot" "$reboot_pkgs" "" \
      || log_warning "自动更新报告发送失败"
    log_warning "安全更新包变更清单不可用，已发送包含重启信息的执行报告"
  elif [[ -n "$changes" ]]; then
    _au_send_update_report success 0 "$change_count" "$changes_text" "$reboot" "$reboot_pkgs" "" \
      || log_warning "自动更新报告发送失败"
  else
    log_detail "本次无安全更新包变更，不发送自动更新报告"
  fi

  [[ -n "$before" ]] && rm -f -- "$before"
  [[ -n "$after" ]] && rm -f -- "$after"
  log_success "自动安全更新执行完成"
  return 0
}

# ==================== 菜单 ====================

main_menu() {
  local -a items=("启用自动安全更新" "禁用自动安全更新")
  while true; do
    local choice exit_code
    _au_status_fields
    UI_MENU_BLANK_BEFORE=1 UI_MENU_BACK_LABEL="← 返回上级" ui_menu_select choice "auto-updates-menu" "自动安全更新" "${items[@]}" || {
      exit_code=$?
      case $exit_code in
        1)   return 1 ;;   # 临时文件创建失败
        254) return 0 ;;   # Esc：返回上级
        255) return 0 ;;   # Q：退出
        *)   continue ;;
      esac
    }
    case "$choice" in
      0) module_enable_feature ;;
      1) module_disable_feature ;;
    esac
  done
}

# ==================== 只读状态探测 ====================

# 采集状态：_AU_S_* 全局变量
_au_status_collect() {
  local package_ok=0
  _AU_S_PKG=0
  _AU_S_FEATURE=0
  _AU_S_POLICY=0
  _AU_S_CRON="off"
  _AU_S_SCHEDULE=""
  _AU_S_MAIL_ST=1
  _AU_S_MAIL=""

  pkg_is_installed unattended-upgrades && package_ok=1
  _AU_S_PKG=$package_ok
  feature_enabled "auto-updates" 2>/dev/null && _AU_S_FEATURE=1

  if [[ -f "$_AU_POLICY_FILE" ]]; then
    if _au_is_enabled; then
      _AU_S_POLICY=1
    elif _au_is_disabled; then
      _AU_S_POLICY=2
    elif _au_is_managed; then
      _AU_S_POLICY=3
    else
      _AU_S_POLICY=4
    fi
  fi

  _AU_S_CRON=$(cron_state "auto-updates" 2>/dev/null) || _AU_S_CRON="off"
  if [[ "$_AU_S_CRON" == "on" ]]; then
    _AU_S_SCHEDULE=$(cron_get_schedule "auto-updates" 2>/dev/null) || _AU_S_SCHEDULE=""
  fi

  _AU_S_MAIL_ST=0
  _au_mail_state || _AU_S_MAIL_ST=$?
  _AU_S_MAIL=$(notify_email_get 2>/dev/null) || _AU_S_MAIL=""
  return 0
}

# 根据采集结果生成展示值：_AU_V_* 全局变量
_au_status_values() {
  _au_status_collect

  _AU_V_CODE="absent"
  _AU_V_STATUS="未启用自动安全更新"
  _AU_V_STATE="未启用"
  _AU_V_RANGE="不自动安装安全更新"
  _AU_V_MAIL="—"
  _AU_V_CRON="—"
  _AU_V_CONFIG="（未创建）"
  _AU_V_HINT="可在本菜单启用自动安全更新。"

  [[ -f "$_AU_POLICY_FILE" ]] && _AU_V_CONFIG="$_AU_POLICY_FILE"

  if [[ "$_AU_S_PKG" -eq 0 ]]; then
    _AU_V_STATE="未安装 unattended-upgrades"
    _AU_V_RANGE="—"
    _AU_V_HINT="启用时会自动安装 unattended-upgrades。"
    if [[ "$_AU_S_FEATURE" -eq 1 ]]; then
      _AU_V_CODE="partial"
      _AU_V_STATUS="已启用，但未安装 unattended-upgrades"
    fi
  elif [[ "$_AU_S_FEATURE" -eq 0 ]]; then
    _AU_V_STATE="已禁用"
    if [[ "$_AU_S_POLICY" -eq 1 || "$_AU_S_POLICY" -eq 3 ]]; then
      _AU_V_HINT="配置仍为启用状态；重新启用可修复。"
    else
      _AU_V_HINT="当前不会自动安装安全更新；可在本菜单启用。"
    fi
  elif [[ "$_AU_S_POLICY" -ne 1 ]]; then
    _AU_V_CODE="partial"
    _AU_V_STATUS="已启用，但安全更新策略不完整"
    _AU_V_STATE="配置不完整"
    _AU_V_RANGE="—"
    _AU_V_HINT="重新启用可修复配置。"
  else
    _AU_V_CODE="running"
    _AU_V_STATUS="已启用"
    _AU_V_STATE="已启用"
    _AU_V_RANGE="仅 Debian 安全更新（安全源）"
    _AU_V_HINT="可在本菜单禁用。"

    case "$_AU_S_CRON" in
      on)
        if [[ -n "$_AU_S_SCHEDULE" ]]; then
          _AU_V_CRON="$(cron_describe "$_AU_S_SCHEDULE")（${_AU_S_SCHEDULE}）"
          _AU_V_STATUS="已启用（定时：$(cron_describe "$_AU_S_SCHEDULE")）"
        else
          _AU_V_CRON="已设置"
        fi
        ;;
      off)
        _AU_V_CRON="未设置定时任务"
        _AU_V_CODE="partial"
        _AU_V_STATUS="已启用，未设置定时任务"
        _AU_V_HINT="请重新启用并选择运行频率以注册定时任务。"
        ;;
      *)
        _AU_V_CRON="需 root 查看"
        _AU_V_STATUS="已启用（定时任务需 root 查看）"
        ;;
    esac

    case "$_AU_S_MAIL_ST" in
      0) _AU_V_MAIL="$_AU_S_MAIL" ;;
      2) _AU_V_MAIL="需 root 查看" ;;
      *)
        _AU_V_MAIL="未配置（不会发送邮件）"
        if [[ "$_AU_V_CODE" != "partial" ]]; then
          _AU_V_CODE="partial"
          if [[ -n "$_AU_S_SCHEDULE" ]]; then
            _AU_V_STATUS="已启用（定时：$(cron_describe "$_AU_S_SCHEDULE")）；未配置通知邮箱"
          else
            _AU_V_STATUS="已启用；未配置通知邮箱"
          fi
        fi
        ;;
    esac
  fi
  return 0
}

# 人类可读的状态详情（纯文本，供测试与 Pipe 场景）
_au_status_detail_text() {
  _au_status_values
  printf '状态：%s\n' "$_AU_V_STATE"
  printf '更新范围：%s\n' "$_AU_V_RANGE"
}

# 菜单进入时展示的状态字段（与威胁 IP 封禁一致，使用日志流输出）
_au_status_fields() {
  _au_status_values
  log_info "状态：${_AU_V_STATE}"
  log_info "更新范围：${_AU_V_RANGE}"
}

# CLI status 使用的状态展示
_au_show_status() {
  _au_status_fields
}

# 当前状态：一行 "状态码|说明"（供 --probe 与菜单契约使用）
module_status() {
  _au_status_values
  echo "${_AU_V_CODE}|${_AU_V_STATUS}"
}

# 预演：每行 "类型|目标|备注"（无副作用；交互式模块，列出菜单动作的影响范围）
module_plan() {
  local IFS=$' \n\t'
  local cron="" schedule="" mail_st=0
  echo "info|动作范围|交互菜单：进入时显示状态，仅提供启用/禁用；启用时询问运行频率；debnas run auto-updates enable|disable 可直接执行"
  if ! pkg_is_installed unattended-upgrades; then
    echo "pkg|unattended-upgrades|使用 apt 安装（Debian 官方自动更新工具）"
  fi
  echo "write|${_AU_POLICY_FILE}|启用：仅 Debian Security 源、不自动删除依赖；禁用：写入显式停用策略"
  echo "cron|auto-updates|启用时询问运行频率并注册 DebNAS 定时任务（默认每天 01:15）；禁用时移除"
  echo "service|apt-daily.timer apt-daily-upgrade.timer|启用时停止并禁用系统 APT 定时器；禁用时保持停用"
  echo "risk|自动安全更新|部分安全更新（如内核）需要系统重启后生效；本定时任务不执行系统重启，系统重启须由系统管理员在维护窗口手动执行"
  cron=$(cron_state "auto-updates" 2>/dev/null) || cron="off"
  if [[ "$cron" == "on" ]]; then
    schedule=$(cron_get_schedule "auto-updates" 2>/dev/null) || schedule=""
    if [[ -n "$schedule" ]]; then
      echo "info|定时任务|已启用：${schedule}（$(cron_describe "$schedule")）"
    else
      echo "info|定时任务|已启用（表达式需 root 查看）"
    fi
  fi
  mail_st=0
  _au_mail_state || mail_st=$?
  if [[ "$mail_st" -eq 1 ]]; then
    echo "info|更新通知|未配置通知邮箱时不会发送邮件；可先运行「配置邮件账户」"
  elif [[ "$mail_st" -eq 2 ]]; then
    echo "info|更新通知|通知邮箱文件需 root 读取；配置存在时更新结果经邮件发送"
  fi
  return 0
}

main() {
  check_dependencies "${REQUIRED_CMDS[@]}" || { log_error "依赖缺失，请先安装必备命令：${REQUIRED_CMDS[*]}"; exit "${ERROR_DEPENDENCY}"; }

  case "${1:-}" in
    enable)
      module_enable_feature
      return $?
      ;;
    disable)
      module_disable_feature
      return $?
      ;;
    status)
      _au_show_status
      return 0
      ;;
  esac

  if [[ "${DEBNAS_CRON_MODE:-0}" -eq 1 ]]; then
    _au_run_cron
    return $?
  fi

  if [[ "${DEBNAS_SOLUTION_MODE:-0}" == "1" ]] || [[ ! -t 1 ]]; then
    module_enable_feature
    return $?
  fi

  main_menu
}

# 契约守卫：DEBNAS_MODULE_ACTION=status|plan 时只加载函数供只读探测，不执行 main（docs/ARCHITECTURE.md §4.5）
if [[ "${DEBNAS_MODULE_ACTION:-run}" == "run" ]]; then main "$@"; fi
