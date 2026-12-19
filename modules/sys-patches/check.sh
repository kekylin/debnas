#!/bin/bash
# sys-patches: 更新检查与邮件通知逻辑
set -euo pipefail
IFS=$'\n\t'

# apt-get upgrade -s 模拟执行的超时秒数（0 关闭；timeout 命令不可用时自动回退为直接执行）
SYSPATCH_UPGRADE_SIM_TIMEOUT="${SYSPATCH_UPGRADE_SIM_TIMEOUT:-60}"

# 带超时执行 apt-get upgrade -s：cron 场景下 apt 锁被占用或软件源卡住时避免无限挂起
_apt_upgrade_simulate() {
  local tmo="${SYSPATCH_UPGRADE_SIM_TIMEOUT:-60}"
  if [[ "$tmo" =~ ^[0-9]+$ ]] && (( 10#$tmo > 0 )) && command -v timeout &>/dev/null; then
    timeout "$tmo" apt-get upgrade -s
  else
    apt-get upgrade -s
  fi
}

# 解析 Inst 行并格式化为"包名  旧版 → 新版"
# 行格式：Inst <pkg> [<旧版>] (<新版> <来源> [<架构>])
#         Inst <pkg> (<新版> <来源> [<架构>])      # 无旧版本的新装包
# 注：只用 POSIX awk 语法（Debian 默认 mawk 不支持 gawk 的三参数 match 函数）
format_inst_lines() {
  awk '
  /^Inst / {
    if ($3 ~ /^\[[^]]+\]$/ && $4 ~ /^\(/) {
      n++; pkg[n]=$2
      oldv[n]=substr($3, 2, length($3) - 2)
      newv[n]=substr($4, 2)
    } else if ($3 ~ /^\(/) {
      n++; pkg[n]=$2
      oldv[n]=""
      newv[n]=substr($3, 2)
    }
    next
  }
  END {
    for (i=1;i<=n;i++) {
      if (oldv[i] == "") printf "%s\n   新版本 %s\n\n", pkg[i], newv[i];
      else printf "%s\n   版本 %s 到 %s\n\n", pkg[i], oldv[i], newv[i];
    }
  }'
}

# 生成报告内容
build_report_content() {
  local security_update_list="$1" security_update_count="$2" regular_update_list="$3" regular_update_count="$4"
  local total=$((security_update_count + regular_update_count))
  mail_section "摘要"
  printf "总更新：%s ｜ 安全：%s ｜ 常规：%s\n\n" "${total}" "${security_update_count}" "${regular_update_count}"

  mail_section "安全更新（${security_update_count}）"
  if [[ "${apt_index_stale:-0}" -eq 1 ]]; then
    printf "警告：软件包列表刷新失败（apt update），以下结果可能已过期\n\n"
  fi
  if [[ ${security_update_count} -gt 0 ]]; then
    printf '%b\n' "${security_update_list}" | format_inst_lines
  else
    printf '无\n'
  fi
  mail_blank
  mail_section "常规更新（${regular_update_count}）"
  if [[ ${regular_update_count} -gt 0 ]]; then
    printf '%b\n' "${regular_update_list}" | format_inst_lines
  else
    printf '无\n'
  fi
  mail_blank
  mail_section "检测时间"
  printf "%s\n" "$(date +'%Y-%m-%d %H:%M:%S')"
  mail_footer
}

# 执行更新检测并生成报告
run_update_check() {
  log_info "检测系统更新"
  # 刷新列表（使用跨进程去重）；失败时不中止，但明确标记结果可能过期并写入报告
  declare -g apt_index_stale=0
  if ! apt_update_safe; then
    apt_index_stale=1
    log_warning "软件包列表刷新失败，检测结果可能已过期"
  fi
  local full_update_list
  if ! full_update_list=$(_apt_upgrade_simulate 2>/dev/null); then
    log_error "读取可更新软件包列表失败（apt-get upgrade -s）"
    return 1
  fi
  declare -g security_update_list regular_update_list security_update_count regular_update_count report_content
  # 无匹配时 grep 返回 1，结果按空列表 / 0 处理
  security_update_list=$(grep -E '^Inst' <<<"$full_update_list" | grep -i 'Debian-Security') || true
  security_update_count=$(grep -c "^Inst" <<<"$security_update_list") || true
  regular_update_list=$(grep -E '^Inst' <<<"$full_update_list" | grep -vi 'Debian-Security') || true
  regular_update_count=$(grep -c "^Inst" <<<"$regular_update_list") || true
  report_content=$(build_report_content "$security_update_list" "$security_update_count" "$regular_update_list" "$regular_update_count")
}

# 执行检测并在屏幕输出结果，有更新时尝试发送邮件
execute_update_check() {
  run_update_check

  local total=$((security_update_count + regular_update_count))
  if [[ $total -gt 0 ]]; then
    # 始终在屏幕输出检测结果
    echo ""
    printf '%b\n' "$report_content"
    echo ""
    log_info "检测完成：共 ${total} 个可用更新（安全 ${security_update_count}，常规 ${regular_update_count}）"
    # 邮件通知（可选，失败不阻断）
    send_email_notification || true
  elif [[ "${apt_index_stale:-0}" -eq 1 ]]; then
    # 列表刷新失败时不能断言“已是最新”，否则把“未知”报成了“无更新”
    log_warning "软件包列表刷新失败，无法确认是否有可用更新（结果可能已过期）"
  else
    log_info "系统已是最新状态，无可用更新"
  fi
  sleep 2
}

# ==================== 邮件通知 ====================

# 发送邮件通知
# 注：format_inst_lines()、build_report_content()、run_update_check() 定义在本文件中
# shellcheck disable=SC2154  # 以下变量由本文件的 run_update_check() 通过 declare -g 赋值
send_email_notification() {
  local notify_email
  # 收件邮箱由 lib/system/layout.sh 统一读取（/etc/debnas/notify_email，旧位置回退）
  notify_email=$(notify_email_get) || {
    log_warning "邮件未配置"
    return 0
  }
  local total_count=$((security_update_count + regular_update_count))
  local subject="更新通知：发现 ${total_count} 个可用更新"

  log_info "发送更新通知邮件到 ${notify_email}"
  # exim4 -oi：正文中单独一行 "." 不会被当作消息结束
  if ! printf '%b\n' "$report_content" | mail_send_t "$notify_email" "$subject"; then
    log_warning "更新通知邮件发送失败"
  fi
  return 0
}
