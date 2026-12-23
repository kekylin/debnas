#!/bin/bash
# 功能：交互菜单系统
# 说明：Phase 2 — 方向键导航 + ">" 光标指示 + 局部刷新
# 交互菜单入口

set -euo pipefail
IFS=$'\n\t'

# 获取项目根目录
_DEBNAS_SCRIPT="$(readlink -f "${BASH_SOURCE[0]}")"
_DEBNAS_ROOT="$(cd "${_DEBNAS_SCRIPT%/*}/.." && pwd)"  # readlink -f 输出绝对路径，参数展开取目录

# 加载统一库
source "${_DEBNAS_ROOT}/lib/bootstrap.sh"

# ==================== 部署方案 ====================

declare -a SOLUTION_NAMES=()
declare -a SOLUTION_DISPLAY_NAMES=()

# 加载部署方案（config/solutions/*.list）
load_solutions() {
  SOLUTION_NAMES=()
  SOLUTION_DISPLAY_NAMES=()
  local solutions_dir="${_DEBNAS_ROOT}/config/solutions"
  [[ -d "$solutions_dir" ]] || return 0

  local solution_file name display_name
  for solution_file in "$solutions_dir"/*.list; do
    [[ -f "$solution_file" ]] || continue
    name="${solution_file##*/}"; name="${name%.list}"
    display_name=$(sed -n '1s/^#[[:space:]]*//p' "$solution_file" 2>/dev/null)
    [[ -z "$display_name" ]] && display_name="$name"
    SOLUTION_NAMES+=("$name")
    SOLUTION_DISPLAY_NAMES+=("$display_name")
  done
}

# 菜单内运行模块时的 stderr 目标。
# 模块日志（log_*）写 stderr；若 stderr 不是终端（被重定向/被外层捕获），
# 而菜单仍显示在终端，日志会全部“消失”。此时把模块日志送到菜单所在终端。
# 结果写入 _MENU_MODULE_ERR_FD_RESULT。
# 注意：不能用 $(...) 调用——命令替换会让函数内的 stdout 变成管道，-t 1 失真。
# _MENU_MODULE_ERR_FD 仅供测试覆盖。
_menu_module_err_fd() {
  _MENU_MODULE_ERR_FD_RESULT=2
  if [[ -n "${_MENU_MODULE_ERR_FD:-}" ]]; then
    _MENU_MODULE_ERR_FD_RESULT="${_MENU_MODULE_ERR_FD}"
  elif [[ ! -t 2 ]]; then
    if [[ "${_UI_OUT_FD:-1}" -ne 1 ]] && [[ -t "${_UI_OUT_FD}" ]]; then
      _MENU_MODULE_ERR_FD_RESULT="${_UI_OUT_FD}"
    elif [[ -t 1 ]]; then
      _MENU_MODULE_ERR_FD_RESULT=1
    fi
  fi
  return 0
}

# 执行部署方案（按序逐模块调用 module-runner.sh）
execute_solution() {
  local solution_name="$1"
  local solution_file="${_DEBNAS_ROOT}/config/solutions/${solution_name}.list"

  [[ -f "$solution_file" ]] || {
    log_error "方案文件不存在: $solution_file"
    return 1
  }

  local failed=0 module_name err_fd=2
  if declare -F _menu_module_err_fd &>/dev/null; then
    _menu_module_err_fd
    err_fd="${_MENU_MODULE_ERR_FD_RESULT:-2}"
  fi
  # 使用 fd 3 读取方案文件，避免 stdin 被重定向污染子进程
  # （否则交互式模块如 mail-account 的 read 会读到方案文件的下一行模块名）
  while IFS= read -r line <&3 || [[ -n "$line" ]]; do
    [[ -z "$line" || "$line" =~ ^[[:space:]]*# ]] && continue
    module_name="${line#"${line%%[![:space:]]*}"}"
    module_name="${module_name%"${module_name##*[![:space:]]}"}"
    [[ -n "$module_name" ]] || continue

    # 一键部署模式：交互式模块通常按 DEBNAS_SOLUTION_MODE 执行默认动作并返回；
    # mail-account 是例外，会暂停等待人工配置邮件账户，成功后才返回继续下一步
    if ! (unset _DEBNAS_BOOTSTRAPPED; trap - INT; DEBNAS_SOLUTION_MODE=1 bash "${_DEBNAS_ROOT}/bin/module-runner.sh" "$module_name") 2>&"${err_fd}"; then
      log_error "模块 \"$module_name\" 执行失败，已中断部署方案"
      failed=1
      break
    fi
  done 3< "$solution_file"

  [[ $failed -eq 0 ]] && log_success "部署完成"
  return $failed
}

# ==================== 自动发现模式菜单 ====================

# 构建当前有效分类列表
declare -a ACTIVE_CATEGORIES=()

build_active_categories() {
  ACTIVE_CATEGORIES=()
  local -A seen_categories=()
  local category module_name
  for category in "${CATEGORY_ORDER[@]}"; do
    seen_categories["$category"]=1
    if [[ "$category" == "一键部署" ]]; then
      # 部署分类：有方案文件即有内容
      [[ ${#SOLUTION_NAMES[@]} -gt 0 ]] && ACTIVE_CATEGORIES+=("$category")
    else
      local -a modules
      mapfile -t modules < <(get_modules_by_category "$category" 2>/dev/null)
      [[ ${#modules[@]} -gt 0 ]] && ACTIVE_CATEGORIES+=("$category")
    fi
  done
  # @category 拼写错误或不在 CATEGORY_ORDER 的模块归入“未分类”，不能从菜单消失
  for module_name in "${_DISCOVERED_MODULES[@]}"; do
    category="${_MODULE_REGISTRY["${module_name}.category"]:-未分类}"
    [[ -n "${seen_categories[$category]:-}" ]] && continue
    seen_categories["$category"]=1
    ACTIVE_CATEGORIES+=("$category")
  done
  # 无模块也无一键方案时不显示“关于项目”，让空分类保护真正生效
  [[ ${#ACTIVE_CATEGORIES[@]} -gt 0 ]] && ACTIVE_CATEGORIES+=("关于项目")
  return 0  # 确保函数始终返回 0（避免 set -e 下因最后一个 [[ 失败而退出）
}

# 执行自动发现模式选择的模块
execute_auto_modules() {
  local -a selected_modules=("$@")
  local err_fd=2
  if declare -F _menu_module_err_fd &>/dev/null; then
    _menu_module_err_fd
    err_fd="${_MENU_MODULE_ERR_FD_RESULT:-2}"
  fi

  for module_name in "${selected_modules[@]}"; do
    local display_name
    get_module_field_var display_name "$module_name" "name" "$module_name" || true
    if ! (unset _DEBNAS_BOOTSTRAPPED; trap - INT; bash "${_DEBNAS_ROOT}/bin/module-runner.sh" "$module_name") 2>&"${err_fd}"; then
      log_error "模块 \"$display_name\" 执行失败，已中断"
      break
    fi
  done
}

# ═══════════════════════════════════════════════════════════════
# Phase 2 新菜单循环 — 方向键导航
# ═══════════════════════════════════════════════════════════════

# 关于项目 → 项目简介：打印概况
show_project_intro() {
  local c_reset="${COLOR_RESET:-}" c_cyan="${COLOR_CYAN:-}" c_dim="${COLOR_DIM:-}"
  local separator
  separator=$(printf '%*s' 46 '' | tr ' ' '-')
  printf '\n'
  printf '    项目简介\n'
  printf '%b%s%b\n' "$c_dim" "$separator" "$c_reset"
  printf '\n'
  printf '    %s\n' "一个将 Debian 系统快速配置成准 NAS 系统的脚本。"
  printf '\n'
  printf '    作者：%b%s%b\n' "$c_cyan" "kekylin" "$c_reset"
  printf '    地址：%b%s%b\n' "$c_cyan" "https://github.com/kekylin/debnas" "$c_reset"
  printf '    当前版本：%b%s%b\n' "$c_cyan" "${DEBNAS_VERSION:-未知}" "$c_reset"
  printf '\n'
  printf '%b%s%b\n' "$c_dim" "$separator" "$c_reset"
  printf '\n'
}

# 关于项目 → 更新脚本：只读检查最新版本号，确认后按当前通道更新
# 检查逻辑与 debnas check-update / debnas update 共用 release_check_latest
handle_script_update() {
  local install_dir region
  resolve_release_context
  install_dir="$_DEBNAS_RESOLVED_INSTALL_DIR"
  region="$_DEBNAS_RESOLVED_REGION"

  # 固定版本/分支也允许手动检测更新；升级时按原通道处理，不自动切换
  local channel transport branch=""
  channel=$(installer_installed_channel "$install_dir")
  if [[ "$channel" == "branch" ]]; then
    branch=$(installer_marker_get "$install_dir" "branch")
  fi
  if [[ "$region" == "cn" ]]; then transport="gitee"; else transport="github"; fi

  local tmp_dir
  tmp_dir=$(create_temp_dir "menu-update") || { log_error "无法创建临时目录"; return 1; }

  log_info "检查更新"
  local rel_rc=0
  # 面向普通用户：不输出回退来源、主备源切换等内部诊断，只保留最终结论
  _RELEASE_QUIET=1
  release_check_latest "$install_dir" "$tmp_dir" "$region" "$transport" || rel_rc=$?
  _RELEASE_QUIET=0
  rm -rf -- "${tmp_dir:?}"

  local current="${_REL_INSTALLED_TAG:-${DEBNAS_VERSION:-未知}}"
  local latest="${_REL_LATEST_TAG:-}"

  # 版本号属于状态信息，统一带 [INFO] 标识，不直接裸行展示
  log_info "当前版本：${current}"
  if [[ -n "$latest" ]]; then
    log_info "最新版本：${latest}"
  fi

  case "$rel_rc" in
    0)
      log_info "已是最新版本（${current}）"
      return 0
      ;;
    1)
      log_warning "发现新版本：${latest}"
      ;;
    *)
      # 只用面向用户的一句话结论（内部原因见 debnas check-update 的详细输出）
      if [[ "${_REL_ERROR:-}" == "older" ]]; then
        log_warning "$(release_check_user_text "$_REL_ERROR")"
      else
        log_error "$(release_check_user_text "${_REL_ERROR:-}")"
      fi
      return 0
      ;;
  esac

  local update_hint="debnas update"
  local -a update_args=(update)
  local confirm_prompt="更新到 ${latest}？"
  case "$channel" in
    pinned)
      update_hint="debnas update --tag ${latest}"
      update_args+=(--tag "$latest")
      confirm_prompt="更新到 ${latest}（保持固定版本）？"
      ;;
    branch)
      update_hint="debnas update --branch ${branch}"
      update_args+=(--branch "$branch")
      confirm_prompt="更新分支 ${branch}？"
      ;;
  esac

  # 非交互环境：只报告，不擅自更新
  if [[ ! -t 0 ]]; then
    log_info "非交互环境，仅检查不更新；如需更新请执行：${update_hint}"
    return 0
  fi

  local answer desc
  local c_reset="${COLOR_RESET:-}" c_cyan="${COLOR_CYAN:-}" c_dim="${COLOR_DIM:-}"
  desc=""
  desc+="${c_reset}当前版本：${c_cyan}${current}${c_reset}"$'\n'
  desc+="${c_reset}最新版本：${c_cyan}${latest}${c_reset}"$'\n\n'
  case "$channel" in
    pinned) desc+="${c_dim}当前为固定版本安装，确认后将更新到 ${latest} 并保持固定版本。${c_reset}"$'\n' ;;
    branch) desc+="${c_dim}当前为分支安装，确认后将重新下载分支 ${branch}（不做完整性校验）。${c_reset}"$'\n' ;;
    *) desc+="${c_dim}将下载发布包并校验 SHA256，更新过程中请勿关闭终端。${c_reset}"$'\n' ;;
  esac
  answer=$(ui_confirm "$confirm_prompt" "$desc")
  if [[ "$answer" != "0" ]]; then
    log_info "已取消更新"
    return 0
  fi

  log_info "开始更新到 ${latest}"
  if bash "${_DEBNAS_ROOT}/bin/debnas" "${update_args[@]}"; then
    update_check_cache_clear
    _UI_UPDATE_HINT=""
    log_info "更新完成，重新进入 DebNAS 后使用新版本"
  else
    log_error "更新失败，详见上方输出"
  fi
  return 0
}

# 来源显示名：菜单与提示统一使用“国内 cn / 国际 global”
_region_display_name() {
  case "${1:-}" in
    cn) printf '国内 cn' ;;
    global) printf '国际 global' ;;
    *) printf '%s' "${1:-未知}" ;;
  esac
}

# 关于项目 → 下载来源：切换 cn/global，只写 RELEASE，不改已配置的系统源
handle_region_toggle() {
  local install_dir persisted current target answer env_override=0 origin_mode
  local current_label target_label
  resolve_release_context
  install_dir="$_DEBNAS_RESOLVED_INSTALL_DIR"
  current="$_DEBNAS_RESOLVED_REGION"
  persisted=$(installer_marker_get "$install_dir" "region")
  origin_mode="${_DEBNAS_REGION_ORIGIN:-}"
  case "$origin_mode" in
    env) env_override=1 ;;
    release|default) ;;
    *)
      if [[ -n "${DEBNAS_REGION:-}" && "${DEBNAS_REGION}" != "${persisted:-${DEBNAS_DEFAULT_REGION:-cn}}" ]]; then
        env_override=1
      fi
      ;;
  esac
  if [[ "$current" == "cn" ]]; then
    target="global"
  else
    target="cn"
  fi
  current_label=$(_region_display_name "$current")
  target_label=$(_region_display_name "$target")
  if [[ "$install_dir" != "${DEBNAS_OPT_DIR:-/opt/debnas}" || ! -f "${install_dir}/RELEASE" ]]; then
    log_error "未找到 DebNAS 安装目录或 RELEASE：${install_dir}"
    return 1
  fi

  local desc
  local c_reset="${COLOR_RESET:-}" c_cyan="${COLOR_CYAN:-}" c_dim="${COLOR_DIM:-}"
  desc=""
  desc+="${c_reset}当前：${c_cyan}${current_label}${c_reset}"$'\n'
  desc+="${c_reset}切换后：${c_cyan}${target_label}${c_reset}"$'\n\n'
  desc+="${c_dim}只修改以后选源的策略；已配置的 APT/Docker 源不会立即改写。${c_reset}"$'\n\n'
  desc+="${c_dim}下次更新检查、软件源、Docker 安装源与加速按 ${target_label} 执行。${c_reset}"
  answer=$(ui_confirm "切换下载来源到 ${target_label}？" "$desc")
  if [[ "$answer" != "0" ]]; then
    log_info "已取消切换"
    return 0
  fi

  deploy_lock || return 1
  if ! installer_region_set "$install_dir" "$target"; then
    deploy_unlock
    log_error "下载来源切换失败"
    return 1
  fi
  deploy_unlock
  update_check_cache_clear
  _UI_UPDATE_HINT=""

  log_success "下载来源已切换为 ${target_label}"
  if (( env_override )) && [[ "${DEBNAS_REGION:-}" != "$target" ]]; then
    log_warning "环境变量 DEBNAS_REGION=${DEBNAS_REGION} 优先，本次运行仍按 $(_region_display_name "${DEBNAS_REGION}")"
    log_info "下次不设置该环境变量时，按新的持久来源 ${target_label} 执行"
  else
    # 同步当前菜单进程的导出值，让本次会话后续的模块子进程也按新来源执行
    export DEBNAS_REGION="$target"
    export _DEBNAS_REGION_ORIGIN="release"
    log_info "本次会话及下次更新检查/软件源/Docker 操作按 ${target_label} 选源；已配置的系统源不会立即改写"
  fi
  return 0
}

# 关于项目 → 卸载脚本：仅移除 DebNAS 自身，保留系统配置与软件包
# 说明：卸载前先生成变更记录；记录生成失败则中止，不删除任何文件
handle_uninstall_menu() {
  _UNINSTALL_PERFORMED=0

  if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    log_error "卸载需要 root 权限，请使用 root 用户运行 DebNAS"
    return 0
  fi

  uninstall_collect_stats

  local answer="" desc=""
  local c_reset="${COLOR_RESET:-}" c_cyan="${COLOR_CYAN:-}" c_dim="${COLOR_DIM:-}"
  local c_green="${COLOR_GREEN:-}" c_yellow="${COLOR_YELLOW:-}" c_red="${COLOR_RED:-}"
  local force_saved="${DEBNAS_FORCE_YES:-0}"

  desc+="${c_reset}版本：${c_cyan}${DEBNAS_VERSION:-未知}${c_reset}"$'\n'
  desc+="${c_reset}安装标记：${c_cyan}${_UNINS_INSTALL_TIME:-未知}${c_reset}"$'\n\n'
  desc+="${c_reset}将移除："$'\n'
  desc+="  ${c_reset}DebNAS 程序与数据"$'\n'
  desc+="  ${c_reset}全局命令：${c_cyan}${DEBNAS_BIN}${c_reset}"$'\n'
  desc+="  ${c_reset}定时任务：${c_cyan}${_UNINS_CRON_COUNT:-0}${c_reset} 条"$'\n'
  desc+="  ${c_reset}登录通知：${c_cyan}${_UNINS_PAM_COUNT:-0}${c_reset} 行"$'\n\n'
  desc+="${c_reset}将保留："$'\n'
  desc+="  ${c_reset}系统文件记录：${c_cyan}${_UNINS_FILE_COUNT:-0}${c_reset} 个"$'\n'
  desc+="  ${c_reset}模块运行记录：${c_cyan}${_UNINS_MODULE_COUNT:-0}${c_reset} 个"$'\n'
  desc+="  ${c_reset}日志与卸载记录：${c_cyan}${DEBNAS_LOG_ROOT}${c_reset}（可手动删除）"$'\n'
  desc+="  ${c_reset}软件包、系统服务与全部系统配置"$'\n\n'
  desc+="${c_reset}变更记录将保存到："$'\n'
  desc+="  ${c_cyan}${DEBNAS_LOG_ROOT}/uninstall-report-<时间>.txt${c_reset}"$'\n\n'
  desc+="${c_yellow}卸载后 debnas 命令将不可用。${c_reset}"

  # 卸载始终需要人工确认，不受 DEBNAS_FORCE_YES 影响
  DEBNAS_FORCE_YES=0
  answer=$(ui_confirm "卸载脚本" "$desc")
  DEBNAS_FORCE_YES="$force_saved"
  if [[ "$answer" != "0" ]]; then
    log_info "已取消卸载"
    return 0
  fi

  if ! uninstall_report_write; then
    log_error "无法生成变更记录，未删除任何文件"
    return 0
  fi

  # 卸载不再删除日志目录；停止写文件日志，避免卸载过程继续追加日志
  _DEBNAS_FILE_LOGGING=0
  DEBNAS_FILE_LOGGING=0
  export DEBNAS_FILE_LOGGING

  log_info "变更记录：${_UNINS_REPORT_PATH}"
  uninstall_execute || true

  # 卸载完成后直接输出摘要并退出，不再等待二次确认
  local result_title="卸载完成" result_color="$c_green"
  if [[ "${_UNINS_FAILED_COUNT:-0}" -ne 0 ]]; then
    result_title="卸载完成，部分项目失败"
    result_color="$c_yellow"
  fi
  printf '\n    %b%s%b\n\n' "$result_color" "$result_title" "$c_reset"
  printf '    %b变更记录：%b%b%s%b\n' "$c_reset" "$c_cyan" "${_UNINS_REPORT_PATH}" "$c_reset"
  printf '    %b已移除：%b%b%s%b 项\n' "$c_reset" "$c_cyan" "${_UNINS_REMOVED_COUNT:-0}" "$c_reset"
  printf '    %b失败：%b%b%s%b 项\n' "$c_reset" "$c_red" "${_UNINS_FAILED_COUNT:-0}" "$c_reset"
  if [[ -n "${_UNINS_FAILED_ITEMS:-}" ]]; then
    printf '%b%s%b\n' "$c_red" "$_UNINS_FAILED_ITEMS" "$c_reset"
  fi
  printf '\n    %b系统配置、软件包与服务均已保留。%b\n' "$c_green" "$c_reset"
  printf '    %b日志与卸载记录保留在 %s（可手动删除）。%b\n' "$c_dim" "${DEBNAS_LOG_ROOT}" "$c_reset"
  printf '    %b请按变更记录自行决定后续手动操作。%b\n' "$c_dim" "$c_reset"

  _UNINSTALL_PERFORMED=1
  return 0
}

# 关于项目二级菜单：项目简介 / 更新脚本 / 下载来源 / 卸载脚本
handle_about_sub_menu() {
  local -a items=("项目简介" "更新脚本" "下载来源" "卸载脚本")
  ui_screen_switch  # 清 L1 菜单区 + 渲染 L2 Header
  # 计算旧 L2 区域总行数（与 layout 共用同一公式）
  local _old_area
  _old_area=$(_ui_menu_area_height "${#items[@]}")

  local choice exit_code
  while true; do
    UI_MENU_BACK_LABEL="← 返回上级" ui_menu_select choice "menu-result" "关于项目" "${items[@]}" || {
      exit_code=$?
      case $exit_code in
        254) return 0 ;;   # Esc：返回一级菜单
        255) ui_cursor_show; log_info "用户退出 DebNAS"; exit 0 ;;
        *)   return 0 ;;
      esac
    }

    # 清除子菜单 → 打印快照（留在 scrollback）→ 内容输出追加在快照下方
    ui_clear_menu_area "$_old_area"
    declare -f _ui_print_menu_snapshot &>/dev/null && _ui_print_menu_snapshot

    case "$choice" in
      0) show_project_intro ;;
      1) handle_script_update ;;
      2) handle_region_toggle ;;
      3) handle_uninstall_menu ;;
    esac

    # 卸载会删除程序目录：完成后退出菜单，取消则留在当前页
    if [[ "${_UNINSTALL_PERFORMED:-0}" -eq 1 ]]; then
      ui_cursor_show
      exit 0
    fi

    # 在输出末尾重绘 Header + L2 菜单
    ui_screen_init
  done
}

# 部署方案子菜单（新）
handle_solution_sub_menu() {
  ui_screen_switch  # 清 L1 菜单区 + 渲染 L2 Header
  # 计算旧 L2 区域总行数（与 layout 共用同一公式）
  local _old_area
  _old_area=$(_ui_menu_area_height "${#SOLUTION_DISPLAY_NAMES[@]}")

  local choice exit_code
  while true; do
    UI_MENU_BACK_LABEL="← 返回上级" ui_menu_select choice "menu-result" "一键部署" "${SOLUTION_DISPLAY_NAMES[@]}" || {
      exit_code=$?
      case $exit_code in
        254) return 0 ;;   # Esc：返回上级
        255) ui_cursor_show; log_info "用户退出 DebNAS"; exit 0  ;;
        *)   return 0 ;;
      esac
    }

    # 清除旧菜单 → 打印快照（留在 scrollback）→ 模块输出追加在快照下方
    ui_clear_menu_area "$_old_area"
    declare -f _ui_print_menu_snapshot &>/dev/null && _ui_print_menu_snapshot

    # 方案失败时 execute_solution 返回 1（已输出错误），不能让 set -e 直接退出整个菜单
    execute_solution "${SOLUTION_NAMES[$choice]}" || true

    # 在日志末尾重绘 Header + L2 菜单
    ui_screen_init
  done
}

# 自动发现模式子菜单处理（新）
handle_auto_sub_menu() {
  local category="$1"
  local -a modules
  mapfile -t modules < <(get_modules_by_category "$category" 2>/dev/null)

  # 构建显示名称数组
  local -a display_names=()
  local module_name display_name
  for module_name in "${modules[@]}"; do
    get_module_field_var display_name "$module_name" "name" "$module_name" || true
    display_names+=("$display_name")
  done

  local choice exit_code
  ui_screen_switch  # 清 L1 菜单区 + 渲染 L2 Header
  # 计算旧 L2 区域总行数（与 layout 共用同一公式）
  local _old_area
  _old_area=$(_ui_menu_area_height "${#modules[@]}")

  while true; do
    UI_MENU_BACK_LABEL="← 返回上级" ui_menu_select choice "menu-result" "$category" "${display_names[@]}" || {
      exit_code=$?
      case $exit_code in
        254) return 0 ;;   # Esc：返回上级
        255) ui_cursor_show; log_info "用户退出 DebNAS"; exit 0  ;;
        *)   return 0 ;;
      esac
    }

    # 清除旧菜单 → 打印快照（留在 scrollback）→ 模块输出追加在快照下方
    ui_clear_menu_area "$_old_area"
    declare -f _ui_print_menu_snapshot &>/dev/null && _ui_print_menu_snapshot

    # 执行单个选中模块
    execute_auto_modules "${modules[$choice]}"

    # 在日志末尾重绘 Header + L2 菜单
    ui_screen_init
  done
}

# ==================== 首页新版本提示 ====================
# 一级菜单 footer 的绿点：缓存有效期内直接显示；缺失/过期时后台补一次（结果下次启动生效）
_UI_UPDATE_HINT=""

update_hint_init() {
  _UI_UPDATE_HINT=""
  local install_dir region
  resolve_release_context
  install_dir="$_DEBNAS_RESOLVED_INSTALL_DIR"
  region="$_DEBNAS_RESOLVED_REGION"

  # 固定版本/分支安装不提示发布版更新
  if [[ "$(installer_installed_channel "$install_dir")" != "stable" ]]; then
    return 0
  fi

  if update_check_cache_read && update_check_cache_fresh; then
    if [[ "${_UC_STATE:-}" == "newer" && -n "${_UC_LATEST:-}" ]]; then
      _UI_UPDATE_HINT="$_UC_LATEST"
    fi
    return 0
  fi

  # 缓存缺失/过期：后台静默检查，不阻塞首屏
  update_check_spawn "$region" "$install_dir"
  return 0
}

# 主菜单循环（新）
main_menu_loop() {
  # Ctrl+C 由 UI 会话的信号处理恢复终端后按原信号退出（130），不再伪装成 Q/EOF。

  build_active_categories
  update_hint_init

  # 空分类保护：无模块也无方案时直接退出
  if [[ ${#ACTIVE_CATEGORIES[@]} -eq 0 ]]; then
    log_error "未发现任何可用模块，请检查 modules/ 目录"
    ui_cursor_show
    exit "${ERROR_MODULE_NOT_FOUND}"
  fi

  local choice exit_code
  local first_entry=1
  while true; do
    if [[ $first_entry -eq 1 ]]; then
      ui_screen_init    # 首次：无旧菜单需清除
      first_entry=0
    else
      ui_screen_switch  # 从子菜单返回：清子菜单区 + 渲染 L1
    fi
    UI_MENU_QUIT=1 ui_menu_select choice "menu-result" "" "${ACTIVE_CATEGORIES[@]}" || {
      exit_code=$?
      case $exit_code in
        254) continue ;;   # Esc（主菜单无上级，忽略）
        255) break   ;;   # Q：退出程序
        *)   break   ;;
      esac
    }

    local category="${ACTIVE_CATEGORIES[$choice]}"
    if [[ "$category" == "关于项目" ]]; then
      handle_about_sub_menu
    elif [[ "$category" == "一键部署" ]]; then
      handle_solution_sub_menu
    else
      handle_auto_sub_menu "$category"
    fi
  done

  # 当前菜单已保留在屏幕上，退出日志直接追加在菜单下方，避免重复快照
  ui_cursor_show
  log_info "用户退出 DebNAS"
  exit 0
}

# ==================== 环境设置 ====================

# 设置临时目录（复用 tempfile.sh 集中管理，不再覆盖 EXIT/INT trap）
setup_environment() {
  init_temp_dir
  _MENU_TMP_DIR=$(create_temp_dir "menu")
}

# ==================== 主入口 ====================

main() {
  # 终端宽度与文本截断依赖 UTF-8 locale（C/POSIX 下中文按字节截断）
  ui_ensure_utf8_locale

  # 交互界面：经典菜单（debnas-v2 样式），ui_menu 方向键导航
  ui_screen_clear

  setup_environment

  # install.sh --uninstall 转交：直接进入卸载页面，不走主菜单
  if [[ "${DEBNAS_MENU_UNINSTALL:-0}" == "1" ]]; then
    handle_uninstall_menu
    ui_cursor_show
    exit 0
  fi

  # 系统检查：不清空 stderr，verify_system_support 通过 log_error 输出的原因
  # 需要在清屏后、退出前展示给用户
  if ! verify_system_support; then
    exit "${ERROR_UNSUPPORTED_OS}"
  fi

  # 发现模块并使用自动发现模式
  discover_modules 2>/dev/null
  load_solutions

  main_menu_loop
}

main "$@"
