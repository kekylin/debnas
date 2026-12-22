#!/bin/bash
# 功能：定时任务交互菜单（UI 层）
# 说明：lib/system/cron.sh 只保留 crontab/状态数据操作；本文件承载
#       ui_input / ui_menu 交互，由 lib/bootstrap.sh 的 UI 段加载
#       （cron 模式不加载 UI，也不应调用本文件函数）。
# 依赖：core/logging.sh、system/cron.sh、system/state.sh、
#       ui/menu.sh、ui/dialog.sh

set -euo pipefail
IFS=$'\n\t'

# 获取模块显示名（供 cron 管理函数内部使用）
_cron_display_name() {
  local module_name="$1"
  get_module_field "$module_name" "name" "$module_name" 2>/dev/null || echo "$module_name"
}

# 获取模块默认定时表达式（读取 @cron_schedule；缺失时回退 0 0 * * *）
# 参数：$1 - 模块名
# 输出：cron 表达式
_cron_module_default_schedule() {
  local module_name="${1:?_cron_module_default_schedule: 缺少模块名}"
  local schedule=""
  schedule=$(get_module_field "$module_name" "cron_schedule" "" 2>/dev/null) || schedule=""
  [[ -n "$schedule" ]] || schedule="0 0 * * *"
  printf '%s\n' "$schedule"
}

# 启用功能时使用的定时表达式：已有自定义表达式优先，否则取 @cron_schedule（缺省每天 00:00）
# 参数：$1 - 模块名
# 输出：cron 表达式
cron_resolve_schedule() {
  local module_name="${1:?cron_resolve_schedule: 缺少模块名}"
  local schedule=""
  schedule=$(cron_get_schedule "$module_name" 2>/dev/null) || schedule=""
  [[ -n "$schedule" ]] || schedule=$(_cron_module_default_schedule "$module_name")
  printf '%s\n' "$schedule"
}

# 启用功能时交互询问定时表达式（空输入/非法表达式回退默认值）
# 参数：$1 - 模块名
# 输出：cron 表达式
cron_prompt_schedule() {
  local module_name="${1:?cron_prompt_schedule: 缺少模块名}"
  local default_schedule input
  default_schedule=$(cron_resolve_schedule "$module_name")
  input=$(ui_input "请输入定时表达式（留空使用默认 $(cron_describe "$default_schedule")）" "$default_schedule")
  if [[ -z "$input" ]]; then
    printf '%s\n' "$default_schedule"
    return 0
  fi
  if cron_validate_schedule "$input"; then
    printf '%s\n' "$input"
    return 0
  fi
  log_warning "无效定时表达式：${input}，使用默认：${default_schedule}"
  printf '%s\n' "$default_schedule"
}

# 启用功能时选择定时表达式：交互终端询问用户，非交互/一键部署/cron 模式沿用已有或默认值
# 参数：$1 - 模块名
# 输出：cron 表达式
cron_select_schedule() {
  local module_name="${1:?cron_select_schedule: 缺少模块名}"
  if [[ "${DEBNAS_SOLUTION_MODE:-0}" != "1" && "${DEBNAS_CRON_MODE:-0}" != "1" && -t 0 && -t 1 ]]; then
    cron_prompt_schedule "$module_name"
  else
    cron_resolve_schedule "$module_name"
  fi
}

# 交互式启用定时任务：先询问时间，再自动补齐功能并注册
# 参数：$1 - 模块名
# 返回：0 成功，1 失败
cron_enable_interactive() {
  local module_name="${1:?cron_enable_interactive: 缺少模块名}"
  local default_cron input schedule
  default_cron=$(_cron_module_default_schedule "$module_name")

  input=$(ui_input "请输入定时表达式（留空使用默认$(cron_describe "$default_cron")）" "$default_cron")
  if [[ -z "$input" ]]; then
    schedule="$default_cron"
  elif cron_validate_schedule "$input"; then
    schedule="$input"
  else
    log_warning "无效定时表达式：${input}，使用默认：${default_cron}"
    schedule="$default_cron"
  fi

  if ! feature_enabled "$module_name"; then
    log_warning "$(_cron_display_name "$module_name") 功能未启用，将自动启用"
    # 用户已在上一行选好计划；让模块的非交互 enable 走默认分支，避免 auto-updates 再次提示，
    # 最终以用户刚才输入的计划调用 cron_register（显式计划优先）。
    if ! (unset _DEBNAS_BOOTSTRAPPED; trap - INT; bash "${DEBNAS_ROOT}/bin/module-runner.sh" "$module_name" enable) </dev/null; then
      log_error "自动启用 $(_cron_display_name "$module_name") 失败"
      return 1
    fi
  fi

  if cron_register "$module_name" "$schedule"; then
    log_success "已启用 $(_cron_display_name "$module_name") 定时任务：${schedule}（$(cron_describe "$schedule")）"
    module_mark_action
  else
    log_error "定时任务注册失败"
    return 1
  fi
  return 0
}

# 模块内“定时设置”统一菜单
# 参数：$1 - 模块名
# 返回：0 返回上级，1 失败
cron_settings_menu() {
  local module_name="${1:?cron_settings_menu: 缺少模块名}"
  local display_name
  display_name=$(_cron_display_name "$module_name")
  local default_cron
  default_cron=$(_cron_module_default_schedule "$module_name")
  local -a items=("启用定时任务（默认$(cron_describe "$default_cron")）" "禁用定时任务")

  while true; do
    local choice exit_code
    # 临时文件创建失败不能因 set -e 终止整个菜单模块，按失败返回
    UI_MENU_BLANK_BEFORE=1 UI_MENU_BACK_LABEL="← 返回上级" ui_menu_select choice "menu-result" "${display_name} 定时设置" "${items[@]}" || {
      exit_code=$?
      case $exit_code in
        1)   return 1 ;;   # 临时文件创建失败
        254) return 0 ;;   # Esc：返回上级
        255) return 0 ;;   # Q：退出
        *)   continue ;;
      esac
    }
    case "$choice" in
      0) cron_enable_interactive "$module_name" ;;
      1)
        if cron_unregister "$module_name"; then
          log_success "已禁用 ${display_name} 定时任务"
          module_mark_action
        else
          log_error "定时任务移除失败"
        fi
        ;;
    esac
  done
}
