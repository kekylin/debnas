#!/bin/bash
# @module: login-mail
# @name: 登录邮件通知
# @category: 通知服务
# @depends: exim4
# @depend_modules: mail-account
# @version: 1.1.0
# @order: 61
# @interactive: true
# 功能：配置用户登录邮件通知（启用/禁用）

set -euo pipefail
IFS=$'\n\t'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${SCRIPT_DIR}/lib/bootstrap.sh"

# ==================== 只读探测契约（docs/ARCHITECTURE.md §4.5） ====================

# 通知邮箱是否可用：输出 set / unset / noperm（文件存在但当前用户无权读取）
_login_mail_notify_state() {
  local f
  if notify_email_get &>/dev/null; then
    echo "set"
    return 0
  fi
  for f in "$DEBNAS_NOTIFY_EMAIL_FILE" "$DEBNAS_LEGACY_NOTIFY_EMAIL_FILE"; do
    [[ -n "$f" && -e "$f" ]] || continue
    [[ -r "$f" ]] || { echo "noperm"; return 0; }
    break
  done
  echo "unset"
}

# PAM 文件里是否已有当前格式（带 seteuid）的登录通知行
# 参数：$1 - 脚本路径；$2 - PAM 文件
_login_mail_pam_current() {
  _LM_PAM_LINE="$(_layout_pam_notify_line "$1")" awk '
    BEGIN { want = ENVIRON["_LM_PAM_LINE"]; found = 0 }
    { line = $0; sub(/^[[:space:]]+/, "", line); sub(/[[:space:]]+$/, "", line) }
    line == want { found = 1 }
    END { exit(found ? 0 : 1) }
  ' "$2" 2>/dev/null
}

# 当前状态：一行 "状态码|说明"（只读、< 300ms、不联网）
module_status() {
  local pam="$DEBNAS_PAM_SESSION_FILE" script="$DEBNAS_LOGIN_NOTIFY_SCRIPT"
  local legacy="$DEBNAS_LEGACY_LOGIN_NOTIFY_SCRIPT"
  if [[ ! -r "$pam" ]]; then
    echo "unknown|无法读取 ${pam}"
    return 0
  fi
  local has_new=0 has_legacy=0
  login_notify_pam_references "$script" "$pam" && has_new=1
  login_notify_pam_references "$legacy" "$pam" && has_legacy=1

  if [[ "$has_legacy" -eq 1 ]]; then
    echo "warn|PAM 仍引用旧路径 ${legacy}（重新启用会从 ${legacy} 迁移到 ${script}）"
    return 0
  fi
  if [[ "$has_new" -eq 1 ]]; then
    if [[ ! -f "$script" ]]; then
      echo "error|PAM 已引用但脚本 ${script} 不存在，通知不会发送（可选，不影响登录）"
      return 0
    fi
    if ! _login_mail_pam_current "$script" "$pam"; then
      echo "warn|PAM 行缺少 seteuid：普通用户 su / pkexec 切换到非 root 身份时不会发送通知（重新启用会自动修正）"
      return 0
    fi
    case "$(_login_mail_notify_state)" in
      unset)  echo "warn|已启用，但未设置通知邮箱，不会发送" ;;
      noperm) echo "applied|已启用，PAM 调用 ${script}（通知邮箱需 root 查看）" ;;
      *)      echo "applied|已启用，PAM 调用 ${script}" ;;
    esac
    return 0
  fi
  if [[ -f "$script" ]]; then
    echo "partial|脚本 ${script} 存在，但 ${pam} 无 pam_exec 行（未生效）"
    return 0
  fi
  echo "absent|未启用"
}

# 预演：每行 "类型|目标|备注"（无副作用；交互式模块，列出菜单两个动作的影响范围）
module_plan() {
  local pam="$DEBNAS_PAM_SESSION_FILE" script="$DEBNAS_LOGIN_NOTIFY_SCRIPT"
  local legacy="$DEBNAS_LEGACY_LOGIN_NOTIFY_SCRIPT" script_dir
  script_dir="${script%/*}"

  echo "info|动作范围|交互菜单：启用 / 禁用登录邮件通知（定时任务模式不适用）"
  command -v exim4 &>/dev/null \
    || echo "risk|邮件发送组件|未安装 exim4：执行前置检查会拦截，需先安装并运行「配置邮件账户」"
  [[ "$(_login_mail_notify_state)" == "unset" ]] \
    && echo "risk|通知邮箱|未设置 ${DEBNAS_NOTIFY_EMAIL_FILE}：启用会失败，先运行「配置邮件账户」"

  # 启用
  [[ -d "$script_dir" ]] || echo "write|${script_dir}/|启用：创建目录（755 root）"
  echo "write|${script}|启用：生成登录通知脚本（750 root）；内容变化时原子写入"
  if [[ -r "$pam" ]] && _login_mail_pam_current "$script" "$pam" \
    && ! login_notify_pam_references "$legacy" "$pam"; then
    echo "info|${pam}|启用：pam_exec 行已存在，不改动"
  else
    echo "write|${pam}|启用：统一为一条带 seteuid 的 pam_exec 行（旧路径/旧格式行原位替换）"
  fi
  [[ -f "$legacy" ]] \
    && echo "write|${legacy}|启用：旧位置脚本不再被引用时删除"

  # 禁用
  echo "write|${pam}|禁用：移除新旧两种路径的 pam_exec 行"
  echo "write|${script}|禁用：直接删除脚本（旧位置 ${legacy} 同样删除），不另做备份"

  echo "info|隐私|登录通知不查询登录 IP 归属地，仅按来源地址标注本地/局域网/外网"
  echo "risk|PAM|修改 ${pam}（所有登录会话都会加载）；该行标记为可选，脚本立即返回、邮件在后台发送，发送失败不阻断登录；但该文件若被改坏可能影响登录，建议执行时保留一个已登录的 root 会话"
  return 0
}

# ==================== 启用/禁用逻辑 ====================

enable_login_mail() {
  if ! check_dependencies exim4; then
    log_error "缺少邮件发送组件（exim4），请先配置邮件账户并安装该组件"
    return 1
  fi

  local notify_email=""
  if ! notify_email=$(notify_email_get); then
    log_error "未配置通知邮箱（$(notify_email_file) 不存在或为空），请先通过「设置发送邮件账户」模块完成配置"
    return 1
  fi

  log_info "通知邮箱地址：$notify_email"

  # 脚本放在 DebNAS 自有目录（旧版位于 /etc/pam.d/login-notify.sh，由 migration.sh 迁移）
  local notify_script="$DEBNAS_LOGIN_NOTIFY_SCRIPT" pam_file="$DEBNAS_PAM_SESSION_FILE"
  local script_content=""
  IFS= read -r -d '' script_content << 'EOF' || true
#!/bin/bash
# PAM 登录会话开启时发送邮件通知（UTF-8，带地理位置与处置指引）

export LANG="C.UTF-8"
# PAM 以 root 执行本脚本，固定 PATH，避免继承调用方的可写目录
PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
export PATH
[[ "${PAM_TYPE:-}" = "open_session" ]] || exit 0

# 仅通知远程/控制台/Cockpit 登录会话；su/sudo 等提权会话不重复通知
case "${PAM_SERVICE:-}" in
  sshd|login|cockpit) ;;
  *) exit 0 ;;
esac

# 加载 DebNAS 邮件格式库；安装目录或库缺失时不再发送通知
MAIL_FORMAT_LIB="__DEBNAS_MAIL_FORMAT_LIB__"
[[ -r "$MAIL_FORMAT_LIB" ]] || exit 0
source "$MAIL_FORMAT_LIB"

# 安全 IFS（不使用 set -e 避免邮件发送失败时脚本退出）
IFS=$'\n\t'

# 读取收件人（新位置优先，旧位置兼容回退；路径由 DebNAS 生成脚本时填入）
NOTIFY_TO=""
for NOTIFY_EMAIL_FILE in "__DEBNAS_NOTIFY_EMAIL_FILE__" "__DEBNAS_LEGACY_NOTIFY_EMAIL_FILE__"; do
  if [[ -f "$NOTIFY_EMAIL_FILE" ]]; then
    read -r NOTIFY_TO < "$NOTIFY_EMAIL_FILE" || true
    break
  fi
done
if [[ -z "$NOTIFY_TO" ]]; then
  # 未配置收件人则放弃发送
  exit 0
fi
# 配置文件可能来自 CRLF 编辑器，去掉 CR/空白后再用于邮件头
NOTIFY_TO=$(printf '%s' "$NOTIFY_TO" | tr -d '[:space:]')
if [[ -z "$NOTIFY_TO" ]]; then
  exit 0
fi

# 生成 Trace ID（8位）
TRACE_ID=$(date +%s | sha256sum | cut -c1-8)

# 获取系统版本信息（兼容无 lsb_release 环境）
OS_VERSION=$(lsb_release -rs 2>/dev/null || awk -F= '/^VERSION_ID=/ {print $2}' /etc/os-release | tr -d '"')
if [[ "$OS_VERSION" =~ ^1[0-2] ]]; then
  LOGIN_CMD="last -a | head -20"
elif [[ "$OS_VERSION" =~ ^1[3-9] ]]; then
  LOGIN_CMD="wtmpdb last | head -20"
else
  LOGIN_CMD="last -a | head -20"
fi

# 获取主机名
HOSTNAME=$(hostname -s)

# 以下地理位置查询与邮件发送放到后台执行：pam_exec 会同步等待本脚本退出，
# 同步执行会让每次登录多等数秒（网络查询 + exim 投递）。
send_login_notify() {

# 生成地理位置信息（处理 IPv6 映射 IPv4 情况）
if [[ "${PAM_RHOST:-}" =~ ^::ffff:([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+)$ ]]; then
  IPV4_ADDR="${BASH_REMATCH[1]}"
else
  IPV4_ADDR="${PAM_RHOST:-}"
fi

# 统一的地理位置识别逻辑
# 隐私：登录通知不查询第三方 IP 归属地，仅按来源地址标注本地/局域网/外网。
if [[ -z "${IPV4_ADDR}" || "${IPV4_ADDR}" == "localhost" || "${IPV4_ADDR}" == "::1" || "${IPV4_ADDR}" == "127.0.0.1" ]]; then
  LOCATION_INFO="本地登录"
elif [[ "${IPV4_ADDR}" =~ ^192\.168\. ]] || [[ "${IPV4_ADDR}" =~ ^10\. ]] || [[ "${IPV4_ADDR}" =~ ^172\.(1[6-9]|2[0-9]|3[01])\. ]] \
  || [[ "${IPV4_ADDR}" =~ ^fe80: ]] || [[ "${IPV4_ADDR}" =~ ^f[cd][0-9a-f]{2}: ]]; then
  LOCATION_INFO="${IPV4_ADDR} (局域网)"
else
  LOCATION_INFO="${IPV4_ADDR} (外网)"
fi

{
  mail_header "登录通知：${PAM_USER} @ ${HOSTNAME}" "$NOTIFY_TO"
  mail_title "检测到新的登录会话"
  mail_section "账户信息"
  mail_field "用户" "$PAM_USER"
  mail_field "来源" "$LOCATION_INFO"
  mail_field "主机" "$HOSTNAME"
  mail_field "时间" "$(date '+%Y-%m-%d %H:%M:%S')"
  mail_field "服务" "$PAM_SERVICE"
  mail_field "终端" "$PAM_TTY"
  mail_blank
  mail_section "处置指引"
  printf '如非授权登录，请按以下步骤处理。\n'
  mail_blank
  mail_section "立即行动（5 分钟内）"
  mail_item "锁定账户：sudo passwd -l ${PAM_USER}"
  mail_item "断开连接：sudo pkill -KILL -u ${PAM_USER}"
  mail_blank
  mail_section "调查分析（30 分钟内）"
  mail_item "登录记录：${LOGIN_CMD}"
  mail_blank
  mail_section "追踪信息"
  mail_field "追踪编号" "$TRACE_ID"
  mail_footer
} | /usr/sbin/exim4 -oi -t || true
}

# PAM 同步调用时：用 setsid -f 在新会话中重新执行本脚本（--send）后立即返回，不阻塞登录；
# 发送进程完全脱离登录会话与控制终端，会话结束的 SIGHUP 不会把它连带杀掉。
# exim4 -oi：正文中单独一行 "." 不会被当作消息结束
if [[ "${1:-}" == "--send" ]]; then
  send_login_notify </dev/null &>/dev/null
elif command -v setsid &>/dev/null; then
  setsid -f /bin/bash "$0" --send </dev/null &>/dev/null || true
else
  send_login_notify </dev/null &>/dev/null &
fi
exit 0
EOF

  script_content="${script_content%$'\n'}"
  script_content="${script_content//__DEBNAS_MAIL_FORMAT_LIB__/${DEBNAS_ROOT}/lib/system/mail-format.sh}"
  script_content="${script_content//__DEBNAS_NOTIFY_EMAIL_FILE__/${DEBNAS_NOTIFY_EMAIL_FILE}}"
  script_content="${script_content//__DEBNAS_LEGACY_NOTIFY_EMAIL_FILE__/${DEBNAS_LEGACY_NOTIFY_EMAIL_FILE}}"

  # 目录 755 root，脚本 750 root（PAM 行带 seteuid，pam_exec 以 root 身份通过 /bin/bash 调用；
  # 普通用户 su / pkexec 提权时同样以 root 运行，读得到本脚本和 640 的通知邮箱）
  local script_dir rc=0
  script_dir="${notify_script%/*}"
  if ! mkdir -p -- "$script_dir"; then
    log_error "创建目录失败：${script_dir}"
    return 1
  fi
  chmod 755 -- "$script_dir" 2>/dev/null || true
  chown root:root -- "$script_dir" 2>/dev/null || true
  write_file_if_changed "$notify_script" "$script_content" 750 1 || rc=$?
  case "$rc" in
    0) log_info "登录通知脚本已更新：${notify_script}" ;;
    2) log_error "写入登录通知脚本失败：${notify_script}"; return 1 ;;
  esac
  chmod 750 -- "$notify_script" 2>/dev/null || true
  chown root:root -- "$notify_script" 2>/dev/null || true

  # PAM 行：旧路径（/etc/pam.d/login-notify.sh）的行原位替换为新路径，保证只有一条
  rc=0
  login_notify_pam_sync "$notify_script" "$pam_file" || rc=$?
  case "$rc" in
    0)
      log_success "登录邮件通知已启用"
      module_mark_action
      ;;
    1) log_info "登录邮件通知已启用（无需重复操作）" ;;
    *) log_error "更新 ${pam_file} 失败"; return 1 ;;
  esac

  # 旧位置脚本已不再被 PAM 引用：删除
  if [[ -f "$DEBNAS_LEGACY_LOGIN_NOTIFY_SCRIPT" ]] \
    && ! login_notify_pam_references "$DEBNAS_LEGACY_LOGIN_NOTIFY_SCRIPT" "$pam_file"; then
    rm -f -- "$DEBNAS_LEGACY_LOGIN_NOTIFY_SCRIPT" 2>/dev/null || true
  fi
}

disable_login_mail() {
  local pam_file="$DEBNAS_PAM_SESSION_FILE" rc=0

  # 新旧两种路径的 pam_exec 行一并移除
  login_notify_pam_sync "" "$pam_file" || rc=$?
  case "$rc" in
    0)
      log_success "登录通知已移除"
      module_mark_action
      ;;
    1) log_info "登录通知未配置" ;;
    *) log_error "更新 ${pam_file} 失败，保留登录通知脚本"; return 1 ;;
  esac

  local script
  for script in "$DEBNAS_LOGIN_NOTIFY_SCRIPT" "$DEBNAS_LEGACY_LOGIN_NOTIFY_SCRIPT"; do
    if [[ -n "$script" && -f "$script" ]]; then
      rm -f -- "$script"
      log_info "已删除登录通知脚本 ${script}"
    fi
  done
}

# 一键部署模式：自动启用登录邮件通知（幂等），执行完直接返回，部署流程继续下一个模块
login_mail_auto_enable() {
  log_info "启用登录邮件通知"
  enable_login_mail || log_warning "启用登录邮件通知失败"
  return 0
}

main() {
  source "${SCRIPT_DIR}/lib/system/state.sh"
  # 兼容手工配置或旧版本状态：实际邮件配置已存在时不再要求 mail-account 的完成状态
  if ! notify_email_get &>/dev/null || ! command -v exim4 &>/dev/null; then
    ensure_module_deps "login-mail" || return 1
  else
    log_detail "检测到既有邮件配置，跳过 mail-account 状态依赖检查"
  fi

  # 一键部署：不进入子菜单，自动启用后返回
  if [[ "${DEBNAS_SOLUTION_MODE:-0}" -eq 1 ]]; then
    login_mail_auto_enable
    return 0
  fi

  local -a items=("启用登录邮件通知" "禁用登录邮件通知")
  while true; do
    local choice exit_code
    UI_MENU_BLANK_BEFORE=1 UI_MENU_BACK_LABEL="← 返回上级" ui_menu_select choice "login-mail-menu" "登录邮件通知" "${items[@]}" || {
      exit_code=$?
      case $exit_code in
        1)   return 1 ;;   # 临时文件创建失败
        254) return 0 ;;   # Esc：返回上级
        255) return 0 ;;   # Q：退出
        *)   continue ;;
      esac
    }
    case "$choice" in
      0) enable_login_mail || log_warning "启用登录邮件通知失败" ;;
      1) disable_login_mail || log_warning "禁用登录邮件通知失败" ;;
    esac
  done
}

# 契约守卫：DEBNAS_MODULE_ACTION=status|plan 时只加载函数供只读探测，不执行 main（docs/ARCHITECTURE.md §4.5）
if [[ "${DEBNAS_MODULE_ACTION:-run}" == "run" ]]; then main "$@"; fi
