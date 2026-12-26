#!/bin/bash
# @module: threat-ips
# @name: 威胁 IP 封禁
# @category: 安全防护
# @depends: firewall-cmd,wget
# @depend_modules: firewall
# @interactive: true
# @version: 2.0.1
# @order: 43
# @cron: true
# @cron_schedule: 15 0 * * *
# 功能：Firewalld-IPThreat 自动化威胁情报更新系统（目录模块入口）

set -euo pipefail
IFS=$'\n\t'

# PATH 由 bootstrap-core.sh 统一补全（只追加缺失目录，不覆盖调用方顺序）

# ==================== 公共库加载 ====================
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
MODULE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/lib/bootstrap.sh"

# ==================== 加载子模块 ====================
source "${MODULE_DIR}/config/ipthreat.conf.default"
source "${MODULE_DIR}/download.sh"
source "${MODULE_DIR}/firewall.sh"
source "${MODULE_DIR}/cron.sh"

# ==================== 核心功能 ====================
check_services() {
  local rc=0
  # firewalld：已安装但未运行时自动启动
  if service_is_active firewalld; then
    log_detail "Firewalld 服务已在运行"
  elif command -v firewall-cmd &>/dev/null; then
    log_info "Firewalld 已安装但未运行，正在自动启动"
    service_ensure firewalld started || rc=1
  else
    log_error "Firewalld 未安装，请先运行防火墙模块"
    rc=1
  fi
  # cron：已安装但未运行时自动启动
  # 用 pkg_is_installed 判断：dpkg -l 对"已知但未安装"（un/rc 状态）的包也返回 0，云镜像（无 cron）上会去启动不存在的服务而中止启用
  if service_is_active cron; then
    log_detail "Cron 服务已在运行"
  elif command -v cron &>/dev/null || pkg_is_installed cron; then
    log_info "Cron 已安装但未运行，正在自动启动"
    service_ensure cron started || rc=1
  else
    log_warning "Cron 未安装，定时任务功能可能不可用"
  fi
  return "${rc}"
}


# ==================== 初始化函数 ====================
init_data_dir() {
  if [[ ! -d "${DATA_DIR}" ]]; then
    log_info "创建数据目录：${DATA_DIR}"
    mkdir -p "${DATA_DIR}" || {
      log_error "创建数据目录失败：${DATA_DIR}"
      return 1
    }
    chmod 755 "${DATA_DIR}"
  fi
}

init_manual() {
  THREAT_LEVEL=${DEFAULT_THREAT_LEVEL}
}

init_cron() {
  # 文件日志由 module-runner 在模块 main 执行前统一初始化

  # 未经 debnas update 升级（如重跑 install.sh）时旧数据目录可能还没迁移：就地补做一次（幂等）
  if [[ ! -f "${CONFIG_FILE}" ]] && [[ -d "${DEBNAS_LEGACY_THREAT_IPS_DIR:-}" ]] \
    && declare -F migration_layout_threat_ips &>/dev/null; then
    DEBNAS_MANIFEST_SOURCE="migration" migration_layout_threat_ips || true
  fi

  init_data_dir || return 1

  if [[ ! -f "${CONFIG_FILE}" ]]; then
    log_error "配置文件不存在：${CONFIG_FILE}"
    return 1
  fi
  while IFS='=' read -r key value; do
    case "${key}" in
      THREAT_LEVEL)
        if [[ "${value}" =~ ^[0-9]+$ ]] \
          && [[ "${value}" -ge 0 ]] && [[ "${value}" -le 100 ]]; then
          THREAT_LEVEL="${value}"
        else
          log_warning \
            "配置文件中的威胁等级无效：${value}，使用默认值"
          THREAT_LEVEL=${DEFAULT_THREAT_LEVEL}
        fi
        ;;
    esac
  done < <(grep -E '^THREAT_LEVEL=' "${CONFIG_FILE}" \
    2>/dev/null || true)
  if ! [[ "${THREAT_LEVEL}" =~ ^(0|[1-9][0-9]?|100)$ ]] \
    || [[ "${THREAT_LEVEL}" -lt 0 || "${THREAT_LEVEL}" -gt 100 ]]; then
    THREAT_LEVEL=${DEFAULT_THREAT_LEVEL}
    log_warning \
      "配置文件中的威胁等级无效，使用默认值：${THREAT_LEVEL}"
  fi
  export THREAT_LEVEL
}


# ==================== 菜单函数（仅交互模式使用） ====================

# 显示威胁 IP 状态信息（读取本地配置，每次菜单渲染前刷新，不调用 firewall-cmd）
display_threat_status() {
  threat_state_collect
  local threat_level="${_TS_LEVEL:-${DEFAULT_THREAT_LEVEL}}"
  local v4="${_TS_V4:-0}" v6="${_TS_V6:-0}" cap="${MAX_IP_LIMIT}" hint4="" hint6=""
  [[ "${v4}" =~ ^[0-9]+$ ]] || v4=0
  [[ "${v6}" =~ ^[0-9]+$ ]] || v6=0
  if [[ "${v4}" -ge "${cap}" ]]; then hint4="，已达上限"; fi
  if [[ "${v6}" -ge "${cap}" ]]; then hint6="，已达上限"; fi
  log_info "封禁区域：${ZONE}（丢弃）"
  log_info "威胁等级：${threat_level}（0–100，数值越低封禁越多）"
  log_info "封禁条目：IPv4 ${v4} 条（上限 ${cap}${hint4}）；IPv6 ${v6} 条（上限 ${cap}${hint6}）"
}

# 威胁 IP 菜单操作分发（从旧 show_menu 的 case 块提取）
_handle_threat_action() {
  local choice="$1"
  case "${choice}" in
    0)
      ensure_module_deps threat-ips || return 1
      check_services || return 1
      validate_zone
      enable_auto_update || {
        log_error "启用威胁封禁失败"
        return 1
      }
      ;;
    1) disable_auto_update ;;
    *) log_warning "无效选项" ;;
  esac
}


# ==================== 只读探测契约（docs/ARCHITECTURE.md §4.5） ====================
# 只读 firewalld 永久配置 XML（不调 firewall-cmd：其为 Python 进程、每次 >300ms 且需 root/polkit）

_THREAT_FW_DIR="${THREAT_FW_DIR:-/etc/firewalld}"

# 统计永久 IPSet 条目数（按 <entry> 出现次数，兼容同一行多个条目）
# 参数：$1 - IPSet 名；输出：条目数；返回：0 存在，1 不存在，2 无权读取
_threat_ipset_count() {
  local base="${_THREAT_FW_DIR:-/etc/firewalld}"
  local f="${base}/ipsets/${1}.xml" n=""
  if [[ ! -e "$f" ]]; then
    [[ -d "${base}/ipsets" && ! -r "${base}/ipsets" ]] && return 2
    [[ -d "${base}" && ! -x "${base}" ]] && return 2
    return 1
  fi
  [[ -r "$f" ]] || return 2
  n=$(LC_ALL=C grep -o '<entry>' "$f" 2>/dev/null | LC_ALL=C wc -l) || n=0
  n=${n//[[:space:]]/}
  printf '%s' "${n:-0}"
}

# IPSet 是否已绑定到 drop 区（永久配置）
_threat_ipset_bound() {
  local base="${_THREAT_FW_DIR:-/etc/firewalld}"
  local f="${base}/zones/${ZONE}.xml"
  [[ -n "${ZONE:-}" && -r "$f" ]] \
    && LC_ALL=C grep -qF "<source ipset=\"${1}\"/>" "$f" 2>/dev/null
}

# 汇总本地状态（菜单展示与只读探测共用，不调用 firewall-cmd）
# 设置全局：
#   _TS_V4 / _TS_V6          永久 IPSet 的 <entry> 数（缺失为 0）
#   _TS_V4_RC / _TS_V6_RC    读取返回码（0 存在可读，1 不存在，2 无权读取）
#   _TS_LEVEL                威胁等级（CONFIG_FILE 优先；仅启用时回退 STATE_FILE）
#   _TS_BOUND                ZONE 区是否绑定任一协议族（0/1）
#   _TS_ENABLED              feature_enabled threat-ips（0/1）
#   _TS_CRON                 cron_state threat-ips 输出
threat_state_collect() {
  local c rc

  _TS_V4=0; _TS_V6=0; _TS_V4_RC=0; _TS_V6_RC=0
  rc=0
  c=$(_threat_ipset_count "${IPSET_NAME_IPV4}") || rc=$?
  _TS_V4=${c:-0}; _TS_V4_RC=$rc
  rc=0
  c=$(_threat_ipset_count "${IPSET_NAME_IPV6}") || rc=$?
  _TS_V6=${c:-0}; _TS_V6_RC=$rc

  _TS_BOUND=0
  if _threat_ipset_bound "${IPSET_NAME_IPV4}" \
    || _threat_ipset_bound "${IPSET_NAME_IPV6}"; then
    _TS_BOUND=1
  fi

  _TS_ENABLED=0
  if feature_enabled threat-ips 2>/dev/null; then _TS_ENABLED=1; fi

  _TS_LEVEL=""
  if [[ -n "${CONFIG_FILE:-}" && -r "${CONFIG_FILE}" ]]; then
    _TS_LEVEL=$(LC_ALL=C sed -n \
      '/^THREAT_LEVEL=/{s/^THREAT_LEVEL=\([0-9][0-9]*\).*/\1/p;q;}' \
      "${CONFIG_FILE}" 2>/dev/null) || _TS_LEVEL=""
  fi
  # 禁用后 STATE_FILE 仍保留作诊断记录；未启用时不得据此判定为已启用
  if [[ -z "${_TS_LEVEL}" && ${_TS_ENABLED} -eq 1 \
    && -n "${STATE_FILE:-}" && -r "${STATE_FILE}" ]]; then
    _TS_LEVEL=$(LC_ALL=C sed -n \
      '/^threat_level=/{s/^threat_level=\([0-9][0-9]*\).*/\1/p;q;}' \
      "${STATE_FILE}" 2>/dev/null) || _TS_LEVEL=""
  fi

  _TS_CRON=$(cron_state threat-ips 2>/dev/null) || _TS_CRON=""
}

# 当前状态：一行 "状态码|说明"
module_status() {
  if ! command -v firewall-cmd &>/dev/null; then
    echo "absent|未安装 Firewalld（需先运行防火墙模块）"
    return 0
  fi
  threat_state_collect
  local c4="${_TS_V4}" c6="${_TS_V6}" rc4="${_TS_V4_RC}" rc6="${_TS_V6_RC}"
  local level="${_TS_LEVEL}" enabled="${_TS_ENABLED}"

  if [[ $rc4 -eq 2 || $rc6 -eq 2 ]]; then
    if [[ $enabled -eq 1 ]]; then
      echo "unknown|已启用${level:+（等级 ${level}）}；IPSet 条目需 root 查看"
    else
      echo "unknown|IPSet 状态需 root 查看"
    fi
    return 0
  fi
  if [[ $rc4 -ne 0 && $rc6 -ne 0 ]]; then
    if [[ $enabled -eq 1 || -n "$level" ]]; then
      echo "warn|已启用${level:+（等级 ${level}）}但未找到威胁 IPSet（首次更新可能失败）"
    else
      echo "absent|未启用威胁 IP 封禁"
    fi
    return 0
  fi

  local total=$(( ${c4:-0} + ${c6:-0} ))
  local desc="IPv4 ${c4:-0} 条，IPv6 ${c6:-0} 条${level:+，等级 ${level}}"
  if [[ $enabled -ne 1 && -z "$level" ]]; then
    echo "warn|已禁用但 IPSet 仍残留（${desc}）"
    return 0
  fi
  if ! service_is_active firewalld; then
    echo "warn|Firewalld 未运行，封禁未生效（${desc}）"
    return 0
  fi
  if [[ ${_TS_BOUND} -ne 1 ]]; then
    echo "partial|IPSet 未绑定到 ${ZONE} 区，封禁未生效（${desc}）"
    return 0
  fi
  if [[ $total -eq 0 ]]; then
    echo "partial|已启用但 IPSet 为空（${desc}）"
    return 0
  fi
  case "${_TS_CRON}" in
    on)  echo "applied|封禁中，${desc}，定时更新已开启" ;;
    off) echo "partial|封禁中，${desc}，未设置定时更新" ;;
    *)   echo "applied|封禁中，${desc}（定时任务需 root 查看）" ;;
  esac
}

# 预演：每行 "类型|目标|备注"（交互式模块：列出各菜单动作可能的影响）
module_plan() {
  local IFS=$' \n\t'
  local -a missing=()
  local pkg
  # firewall-cmd 属服务依赖（不自动安装，由 firewall 模块负责），下方单列 risk
  if ! command -v wget &>/dev/null; then
    pkg="${cmd_to_pkg[wget]:-wget}"
    missing+=("$pkg")
  fi

  echo "info|威胁 IP 封禁|交互式菜单：启用（输入威胁等级 0-100，默认 ${DEFAULT_THREAT_LEVEL}）/ 禁用，按选择执行"
  if [[ ${#missing[@]} -gt 0 ]]; then
    echo "pkg|下载工具|启用时按 @depends 检查/安装"
  fi
  if ! command -v firewall-cmd &>/dev/null; then
    echo "risk|Firewalld|未安装 Firewalld，启用会失败；请先运行防火墙模块"
  elif ! service_is_active firewalld; then
    echo "service|Firewalld|启用时自动启动"
  fi
  echo "write|${CONFIG_FILE}|启用时写入威胁等级（直接覆盖，不另做备份）；禁用时删除"
  echo "write|firewalld 永久配置|启用：建 IPSet ${IPSET_NAME_IPV4}/${IPSET_NAME_IPV6}（hash:net）并绑定到 ${ZONE} 区；禁用：解绑并删除（firewall-cmd --permanent，不另做备份；ipsets/*.xml 与 zones/${ZONE}.xml 登记到文件清单）"
  echo "info|威胁情报|启用时联网下载 lists.ipthreat.net 列表（最多 ${MAX_IP_LIMIT} 条/协议族），执行时探测"
  echo "info|受保护地址|私有网段、本机地址及当前 SSH/登录来源不会被封禁"
  if [[ "$(cron_state threat-ips)" == "on" ]]; then
    echo "info|定时任务|定时更新已开启（$(cron_get_schedule threat-ips 2>/dev/null || echo 已注册)）；禁用时移除"
  else
    echo "cron|定时任务|启用时按确认的规则写入 root crontab（默认 ${DEFAULT_UPDATE_CRON}）；禁用时移除"
  fi
  echo "risk|误封|威胁情报列表可能包含正常地址，被封来源完全无法访问本机（drop 区丢弃）；等级越低封禁越多"
  return 0
}

# ==================== 主函数 ====================
main() {
  register_temp_cleanup

  if [[ "${1:-}" == "enable" ]]; then
    init_manual
    ensure_module_deps threat-ips || exit "${ERROR_DEPENDENCY}"
    check_services || exit "${ERROR_GENERAL}"
    validate_zone
    enable_auto_update
    exit $?
  fi
  if [[ "${1:-}" == "disable" ]]; then
    disable_auto_update
    exit $?
  fi

  if ! [[ "${MAX_IP_LIMIT}" =~ ^[0-9]+$ ]]; then
    log_error "无效 MAX_IP_LIMIT：${MAX_IP_LIMIT}"
    exit "${ERROR_GENERAL}"
  fi

  if [[ "${DEBNAS_CRON_MODE:-0}" -eq 0 ]]; then
    init_manual
    local -a items=("启用威胁封禁" "禁用威胁封禁")
    local choice
    while true; do
      display_threat_status
      # ui_menu 非零（254 Esc / 255 Q 等）均退出模块
      UI_MENU_BLANK_BEFORE=1 UI_MENU_BACK_LABEL="← 返回上级" ui_menu_select choice "threat-ips-menu" "威胁 IP 封禁" "${items[@]}" || {
        mark_normal_exit
        return 0
      }
      # 单项操作失败（如依赖/服务检查未通过）只提示，不让 set -e 退出整个工具
      _handle_threat_action "$choice" || true
    done
  else
    init_cron || exit "${ERROR_GENERAL}"
    # 禁用时若 cron_unregister 失败会残留条目，下一次 cron 触发不应在未启用状态下重新封禁
    if ! feature_enabled "threat-ips"; then
      log_detail "威胁 IP 封禁未启用，跳过本次更新"
      mark_normal_exit
      return 0
    fi
    validate_zone
    update_threat_ips
    mark_normal_exit
  fi
}

# 契约守卫：DEBNAS_MODULE_ACTION=status|plan 时只加载函数供只读探测，不执行 main（docs/ARCHITECTURE.md §4.5）
if [[ "${DEBNAS_MODULE_ACTION:-run}" == "run" ]]; then main "$@"; fi
