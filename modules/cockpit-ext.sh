#!/bin/bash
# @module: cockpit-ext
# @name: Cockpit 外网访问
# @category: 管理面板
# @depends:
# @depend_modules: cockpit
# @version: 1.0.0
# @order: 32
# @interactive: true
# 功能：配置 Cockpit 外网访问（启用/禁用）

set -euo pipefail
IFS=$'\n\t'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${SCRIPT_DIR}/lib/bootstrap.sh"

# ==================== 只读探测契约（docs/ARCHITECTURE.md §4.5） ====================

_COCKPIT_EXT_CONF="/etc/cockpit/cockpit.conf"

# 读取未注释的 Origins 值（无则空）；返回 2 表示无权读取
_cockpit_ext_origins() {
  [[ -e "$_COCKPIT_EXT_CONF" ]] || return 0
  [[ -r "$_COCKPIT_EXT_CONF" ]] || return 2
  sed -nE '/^[[:space:]]*Origins[[:space:]]*=/{s/^[[:space:]]*Origins[[:space:]]*=[[:space:]]*//p;q;}' "$_COCKPIT_EXT_CONF" 2>/dev/null || true
}

_cockpit_ext_installed() {
  pkg_is_installed cockpit-ws || pkg_is_installed cockpit
}

# 当前状态：一行 "状态码|说明"
module_status() {
  if ! _cockpit_ext_installed; then
    echo "absent|未安装 Cockpit"
    return 0
  fi
  local origins="" rc=0 hosts=""
  origins=$(_cockpit_ext_origins) || rc=$?
  if [[ $rc -eq 2 ]]; then
    echo "unknown|${_COCKPIT_EXT_CONF} 需 root 查看"
    return 0
  fi
  if [[ -z "$origins" ]]; then
    echo "absent|未配置外网访问（无外网来源）"
    return 0
  fi
  # 只展示 https:// 来源的主机部分
  local o
  local IFS=$' \t'
  for o in $origins; do
    [[ "$o" == https://* ]] && hosts+="${hosts:+, }${o#https://}"
  done
  if ! service_is_active cockpit.socket && ! service_is_active cockpit; then
    echo "warn|已配置外网来源（${hosts:-$origins}），但 Cockpit 未运行"
  else
    echo "applied|外网访问已配置：${hosts:-$origins}"
  fi
}

# 预演：每行 "类型|目标|备注"（交互式模块：列出各菜单动作可能的影响）
module_plan() {
  local IFS=$' \n\t'
  local origins="" rc=0
  echo "info|Cockpit 外网访问|交互式菜单：启用（输入外网域名[:端口]）/ 禁用，按选择执行"
  if ! _cockpit_ext_installed; then
    echo "risk|Cockpit|未安装 Cockpit，请先执行 Cockpit 面板模块"
  fi
  origins=$(_cockpit_ext_origins) || rc=$?
  if [[ $rc -eq 2 ]]; then
    echo "info|${_COCKPIT_EXT_CONF}|当前配置需 root 查看"
  elif [[ -n "$origins" ]]; then
    echo "info|当前外网来源|${origins}"
  else
    echo "info|当前外网来源|未配置"
  fi
  echo "write|${_COCKPIT_EXT_CONF}|启用：设置 [WebService] Origins = https://<域名> wss://<域名> https://<内网IP>:9090；禁用：删除 Origins 行；内容未变则跳过"
  echo "service|Cockpit 服务|配置变更后重启（当前 Cockpit 会话会断开）"
  echo "risk|外网暴露|Origins 只校验跨域来源、不是访问控制；对公网开放 Cockpit 登录页前建议启用 Fail2ban 并限制来源"
  return 0
}

# ==================== 启用/禁用逻辑 ====================

enable_cockpit_ext() {
  local -a required_cmds=(hostname awk sed systemctl)
  local domain internal_ip origins_line current_config new_config=""
  local config_file="/etc/cockpit/cockpit.conf"
  if ! check_dependencies "${required_cmds[@]}"; then
    log_error "依赖缺失，请先安装 hostname、awk、sed、systemctl"
    return 1
  fi

  # EOF 时 read 返回非零，不能让 set -e 直接退出整个工具
  read -r -p "Cockpit 外网访问地址（如 baidu.com 或 baidu.com:9090）：" domain || domain=""
  domain="${domain#http://}"
  domain="${domain#https://}"
  domain="${domain%%/*}"

  if [[ -z "$domain" ]]; then
    log_error "域名不能为空，请重新执行并输入有效地址"
    return 1
  fi
  if [[ ! "$domain" =~ ^[][a-zA-Z0-9._:-]+$ ]]; then
    log_error "域名格式无效：${domain}，仅允许字母、数字、点、连字符、冒号和方括号"
    return 1
  fi
  # 裸 IPv6 地址（含两个及以上冒号且无方括号）需加方括号才能构成合法 URL
  if [[ "$domain" == *:*:* && "$domain" != \[* ]]; then
    domain="[${domain}]"
  fi

  internal_ip=$(hostname -I 2>/dev/null | awk '{print $1}') || internal_ip=""
  if [[ "$internal_ip" == *:* ]]; then
    internal_ip="[${internal_ip}]"
  fi
  log_info "配置 Cockpit 外网访问地址：$domain"

  origins_line="Origins = https://$domain wss://$domain${internal_ip:+ https://$internal_ip:9090}"

  if [[ -f "$config_file" ]]; then
    current_config=$(cat "$config_file")
    # 只认未注释的 Origins 配置行，注释行不算已配置
    if grep -qE '^[[:space:]]*Origins[[:space:]]*=' <<< "$current_config"; then
      new_config=$(sed -E "s#^[[:space:]]*Origins[[:space:]]*=.*#$origins_line#" <<< "$current_config")
    else
      if grep -q '\[WebService\]' <<< "$current_config"; then
        new_config=$(sed "/\[WebService\]/a $origins_line" <<< "$current_config")
      else
        new_config="$current_config

[WebService]
$origins_line"
      fi
    fi
  else
    new_config="[WebService]
$origins_line"
  fi

  local wrc=0
  write_file_if_changed "$config_file" "$new_config" || wrc=$?
  if [[ "$wrc" -eq 0 ]]; then
    log_info "外网访问地址配置已更新"
    if service_ensure "cockpit" "restarted"; then
      log_success "外网访问已启用"
    else
      log_error "Cockpit 服务重启失败，外网访问配置未生效"
      return 1
    fi
  elif [[ "$wrc" -eq 2 ]]; then
    log_error "写入 ${config_file} 失败"
    return 1
  else
    log_detail "配置未变更，跳过重启"
  fi

  log_info "访问地址：https://$domain"
  module_mark_action
}

disable_cockpit_ext() {
  local -a required_cmds=(sed systemctl)
  local config_file="/etc/cockpit/cockpit.conf" config_changed=0 current_config new_config
  if ! check_dependencies "${required_cmds[@]}"; then
    log_error "依赖缺失，请先安装 sed、systemctl"
    return 1
  fi

  if [[ -f "$config_file" ]]; then
    current_config=$(cat "$config_file")
    # 只删除未注释的 Origins 配置行，保留注释与其他段落
    new_config=$(sed -E '/^[[:space:]]*Origins[[:space:]]*=/d' <<< "$current_config")
    if [[ -z "$new_config" ]]; then
      # 只剩 Origins 时保留空的 [WebService] 段，避免生成空文件
      new_config="[WebService]"
    fi
    local wrc=0
    write_file_if_changed "$config_file" "$new_config" || wrc=$?
    if [[ "$wrc" -eq 0 ]]; then
      config_changed=1
      log_success "已删除 Cockpit 外网访问配置"
    elif [[ "$wrc" -eq 2 ]]; then
      log_error "写入 ${config_file} 失败"
      return 1
    else
      log_detail "未检测到外网访问参数，跳过操作"
    fi
  else
    log_detail "未检测到 Cockpit 配置文件，跳过操作"
  fi

  if [[ "$config_changed" -eq 1 ]]; then
    if service_ensure "cockpit" "restarted"; then
      log_success "已移除外网域名的来源白名单（经反向代理或不同域名的访问将被拒绝）"
      module_mark_action
    else
      log_error "Cockpit 服务重启失败，外网访问配置未能生效"
      return 1
    fi
  fi
  # Origins 只校验跨域来源：路由器端口映射直连 9090 属于同源访问，删除 Origins 拦不住
  log_warning "如通过路由器端口映射直接访问 9090，请同时删除路由器上的端口映射，或在防火墙中限制 Cockpit 的来源网段"
}

main() {
  ensure_module_deps "cockpit-ext" || return 1

  register_temp_cleanup
  local -a items=("启用外网访问" "禁用外网访问")
  local action_failed=0
  while true; do
    local choice exit_code
    UI_MENU_BLANK_BEFORE=1 UI_MENU_BACK_LABEL="← 返回上级" ui_menu_select choice "cockpit-ext-menu" "Cockpit 外网访问" "${items[@]}" || {
      exit_code=$?
      case $exit_code in
        254) return "$action_failed" ;;   # Esc：返回上级
        255) return "$action_failed" ;;   # Q：退出
        *)   continue ;;
      esac
    }
    case "$choice" in
      0) enable_cockpit_ext || action_failed=1 ;;    # 失败只提示，退出菜单时返回非 0
      1) disable_cockpit_ext || action_failed=1 ;;
    esac
  done
}

# 契约守卫：DEBNAS_MODULE_ACTION=status|plan 时只加载函数供只读探测，不执行 main（docs/ARCHITECTURE.md §4.5）
if [[ "${DEBNAS_MODULE_ACTION:-run}" == "run" ]]; then main "$@"; fi
