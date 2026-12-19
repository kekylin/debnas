#!/bin/bash
# @module: fail2ban
# @name: 配置 Fail2ban
# @category: 安全防护
# @depends:
# @depend_modules: firewall
# @version: 1.1.0
# @order: 42
# 功能：安装并配置 fail2ban 自动封锁服务

set -euo pipefail
IFS=$'\n\t'

# 加载公共模块，确保依赖函数和常量可用
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${SCRIPT_DIR}/lib/bootstrap.sh"

# 跟踪是否有配置变更（决定是否重启服务）
_config_changed=0

# Fail2Ban 发信包装与主机 IP 辅助脚本（DebNAS 自有 libexec 目录，卸载时随目录删除）
F2B_MAIL_WRAPPER="${DEBNAS_LIBEXEC_DIR}/fail2ban-mail.sh"
F2B_HOST_IP_HELPER="${DEBNAS_LIBEXEC_DIR}/fail2ban-host-ip.sh"

# 安装 Fail2ban 软件包，保障安全防护
install_fail2ban() {
  log_info "安装 Fail2ban"
  apt_install_packages fail2ban
  if ! command -v fail2ban-server &>/dev/null; then
    log_error "未检测到 Fail2ban，请先安装后再运行本脚本"
    exit "${ERROR_DEPENDENCY}"
  fi
}

# 配置通知邮箱地址，便于接收告警
configure_email() {
  local email_file="/etc/email-addresses"
  local default_sender="root@system-hostname"
  local dest_email sender_email

  # 通知收件邮箱：/etc/debnas/notify_email（旧位置 /etc/exim4/notify_email 回退），见 lib/system/layout.sh
  # 无收件人时不写不可投递的 root@local-system：告警邮件停用，jail 只保留封禁动作
  if ! dest_email=$(notify_email_get); then
    log_warning "未配置通知邮箱（$(notify_email_file) 不存在或为空），Fail2ban 告警邮件已停用；完成邮件账户配置后重跑本模块即可启用"
    DEST_EMAIL=""
    SENDER_EMAIL=""
    return 0
  fi

  if [[ -r "$email_file" ]]; then
    sender_email=$(sed -n '/^root:/{s/^root:[[:space:]]*//; s/[[:space:]]*$//; p}' "$email_file")
    [[ -z "$sender_email" ]] && sender_email="$default_sender"
  else
    sender_email="$default_sender"
  fi

  DEST_EMAIL="$dest_email"
  SENDER_EMAIL="$sender_email"

  log_detail "接收告警通知邮箱：$dest_email"
  log_detail "告警邮件发件人邮箱：$sender_email"
}

# jail.local 由 DebNAS 管理的标识（首行）；无此标识且非旧版 DebNAS 生成的文件视为用户自定义，不覆盖
readonly JAIL_LOCAL_MARKER="# DebNAS managed: 本文件由 DebNAS 生成，自定义配置请放 /etc/fail2ban/jail.d/*.local"

# 本机直连的私有网段（RFC1918），仅在运行时设 DEBNAS_FAIL2BAN_IGNORE_LAN=1 时加入 ignoreip
# 默认不加：局域网内被攻陷的设备（或经端口映射/反代进来、源地址显示为内网的流量）也应被封禁
# 排除虚拟网桥与 VPN 接口（docker0、br-*、virbr*、lxcbr*、podman*、wg*、veth*、tun*/tap* 等），其网段不应免封
get_local_private_subnets() {
  command -v ip &>/dev/null || return 0
  ip -o -4 route show scope link 2>/dev/null \
    | awk '{dev = ""; for (i = 2; i < NF; i++) if ($i == "dev") dev = $(i + 1)}
           dev ~ /^(docker|br-|virbr|lxcbr|lxdbr|podman|cni|flannel|cali|veth|wg|tun|tap|tailscale|zt)/ {next}
           $1 ~ /^(10\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.)/ && $1 ~ /\// {print $1}' \
    | sort -u | paste -sd' ' - || true
}

# 计算 ignoreip 中追加的局域网段：默认空；DEBNAS_FAIL2BAN_IGNORE_LAN=1 时为本机直连私网段
fail2ban_ignore_lan_subnets() {
  if env_get_bool DEBNAS_FAIL2BAN_IGNORE_LAN "${DEBNAS_DEFAULT_FAIL2BAN_IGNORE_LAN:-0}"; then
    get_local_private_subnets
  fi
  return 0
}

# 判断 jail.local 是否可由 DebNAS 覆盖：不存在 / 带 DebNAS 标识 / 旧版 DebNAS 生成
jail_local_is_managed() {
  local config_file="$1"
  [[ ! -e "$config_file" ]] && return 0
  local first_line=""
  IFS= read -r first_line 2>/dev/null < "$config_file" || true
  [[ "$first_line" == "$JAIL_LOCAL_MARKER" ]] && return 0
  grep -qF '# 忽略本机流量，防止自身被封禁' "$config_file" 2>/dev/null \
    && grep -qF '# 使用 firewallcmd-ipset 作为封禁后端（适配 firewalld）' "$config_file" 2>/dev/null
}

# 配置 jail.local，定制 fail2ban 行为
configure_jail_local() {
  local config_file="/etc/fail2ban/jail.local"
  if ! jail_local_is_managed "$config_file"; then
    log_warning "检测到用户自定义的 ${config_file}，保留不覆盖（如需 DebNAS 默认配置请先备份并删除该文件）"
    return 0
  fi

  local ssh_ports lan_subnets
  # 自定义 SSH 端口时 port=ssh 只封 22，封禁形同虚设；--no-session：只取 sshd 配置的端口
  ssh_ports=$(sshd_listen_ports_csv --no-session)
  lan_subnets=$(fail2ban_ignore_lan_subnets)
  log_detail "SSH 封禁端口：${ssh_ports}"
  if [[ -n "$lan_subnets" ]]; then
    log_info "局域网白名单（ignoreip，DEBNAS_FAIL2BAN_IGNORE_LAN=1）：${lan_subnets}"
  else
    log_info "白名单（ignoreip）仅本机回环；如需放行本机直连局域网，在运行时设 DEBNAS_FAIL2BAN_IGNORE_LAN=1 后重跑"
  fi

  local mail_block safe_dest safe_sender
  if [[ -n "${DEST_EMAIL:-}" ]]; then
    # fail2ban 配置使用 %(...)s 插值：动态邮箱里的裸 % 必须转义成 %%。
    safe_dest="${DEST_EMAIL//%/%%}"
    safe_sender="${SENDER_EMAIL//%/%%}"
    mail_block="
# 告警邮件配置
destemail = ${safe_dest}
sender = ${safe_sender}
mta = mail

# 封禁动作：发送带 whois 信息的邮件通知
action = %(action_mw)s"
  else
    mail_block="
# 未配置通知邮箱，告警邮件已停用；配置后重跑本模块即可启用
# 封禁动作：仅封禁，不发送邮件
action = %(action_)s"
  fi

  local content
  content="${JAIL_LOCAL_MARKER}
[DEFAULT]

# 忽略本机流量，防止自身被封禁（DEBNAS_FAIL2BAN_IGNORE_LAN=1 时另加本机直连局域网）
ignoreip = 127.0.0.1/8 ::1${lan_subnets:+ ${lan_subnets}}

# 封禁时长（-1 表示永久封禁）
bantime  = 1h

# 统计失败尝试的时间窗口
findtime  = 1d

# 触发封禁的失败次数阈值
maxretry = 5

# Debian 12+ 使用 systemd 后端
backend = systemd

# 反向 DNS 策略：warn 模式记录但不阻断
usedns = warn
@@MAIL_BLOCK@@

protocol = tcp

# 使用 firewallcmd-ipset 作为封禁后端（适配 firewalld）
banaction = firewallcmd-ipset

[sshd]

enabled  = true
port     = ${ssh_ports}
filter   = sshd
backend  = systemd
logpath  = %(sshd_log)s"
  # 不用 ${content//…/$mail_block}：Bash 5.2 的 patsub_replacement 会把替换串里的 & 当成匹配文本。
  if [[ "$content" == *@@MAIL_BLOCK@@* ]]; then
    content="${content%%@@MAIL_BLOCK@@*}${mail_block}${content#*@@MAIL_BLOCK@@}"
  fi

  local wrc=0
  write_file_if_changed "$config_file" "$content" || wrc=$?
  case "$wrc" in
    0) _config_changed=1 ;;
    1) ;;
    *) log_error "写入 ${config_file} 失败"; return 1 ;;
  esac
}

# 安装 Fail2Ban 发信包装和主机 IP 辅助脚本
# 发信包装：等待 Exim/网络就绪后发送；重启/关机时抑制服务停止通知
configure_mail_helpers() {
  local wrapper="$F2B_MAIL_WRAPPER" helper="$F2B_HOST_IP_HELPER"
  local dir="${wrapper%/*}" rc=0

  if ! mkdir -p -- "$dir"; then
    log_error "创建目录失败：${dir}"
    return 1
  fi
  chmod 755 -- "$dir" 2>/dev/null || true
  chown root:root -- "$dir" 2>/dev/null || true

  local wrapper_content
  wrapper_content=$(cat <<'WRAPPER_EOF'
#!/bin/bash
# Fail2Ban 发信包装：等待 Exim/网络就绪；重启/关机时抑制服务停止通知
# 参数：-s <主题> <收件人>；正文从 stdin 读取

set -u
IFS=$'\n\t'

subject=""
dest=""
while (( $# > 0 )); do
  case "$1" in
    -s)
      subject="${2:-}"
      shift 2
      ;;
    *)
      dest="$1"
      shift
      ;;
  esac
done
[[ -n "$dest" ]] || exit 0

# 重启/关机过程中不发送服务停止通知
if [[ "$subject" == *停止* ]]; then
  if [[ -e /run/nologin ]]; then
    exit 0
  fi
  if command -v systemctl &>/dev/null && systemctl is-active --quiet shutdown.target 2>/dev/null; then
    exit 0
  fi
fi

# 最多等待 30 秒，等 Exim 与默认路由就绪
for _ in {1..30}; do
  if command -v ip &>/dev/null && ! ip route show default 2>/dev/null | grep -q .; then
    sleep 1
    continue
  fi
  if command -v systemctl &>/dev/null && ! systemctl is-active --quiet exim4 2>/dev/null; then
    sleep 1
    continue
  fi
  break
done

mailer="/usr/sbin/exim4"
[[ -x "$mailer" ]] || mailer="/usr/sbin/sendmail"
if [[ ! -x "$mailer" ]]; then
  if command -v logger &>/dev/null; then
    logger -t debnas-fail2ban-mail "未找到 exim4/sendmail，邮件未发送"
  fi
  exit 0
fi

mime_lib="__DEBNAS_MIME_LIB__"
if [[ -r "$mime_lib" ]]; then
  # shellcheck source=/dev/null
  source "$mime_lib"
fi
declare -F mime_encode_header &>/dev/null || mime_encode_header() { printf '%s' "${1-}"; }

send_rc=0
{
  printf 'Subject: %s\n' "$(mime_encode_header "$subject")"
  printf 'To: %s\n' "$dest"
  printf 'MIME-Version: 1.0\n'
  printf 'Content-Type: text/plain; charset=UTF-8\n'
  printf 'Content-Transfer-Encoding: 8bit\n\n'
  cat
  } | "$mailer" -oi -t || send_rc=$?
if [[ "$send_rc" -ne 0 ]] && command -v logger &>/dev/null; then
  logger -t debnas-fail2ban-mail "发送邮件失败：${subject}"
fi
exit 0
WRAPPER_EOF
)
  wrapper_content="${wrapper_content//__DEBNAS_MIME_LIB__/${DEBNAS_ROOT}/lib/system/mime.sh}"
  write_file_if_changed "$wrapper" "$wrapper_content" 755 1 || rc=$?
  if [[ "$rc" -eq 2 ]]; then
    log_error "写入 ${wrapper} 失败"
    return 1
  fi
  chmod 755 -- "$wrapper" 2>/dev/null || true
  chown root:root -- "$wrapper" 2>/dev/null || true

  local helper_content
  helper_content=$(cat <<'HOSTIP_EOF'
#!/bin/bash
# 输出主机主 IPv4 及类型（局域网/公网/未知）
set -u

ip_addr=""
if command -v ip &>/dev/null; then
  iface=$(ip -4 route show default 2>/dev/null | awk '{for (i=1;i<NF;i++) if ($i=="dev") {print $(i+1); exit}}')
  if [[ -n "$iface" ]]; then
    ip_addr=$(ip -4 addr show dev "$iface" scope global 2>/dev/null | awk '/inet /{sub(/\/.*/,"",$2); print $2; exit}')
  fi
fi
if [[ -z "$ip_addr" ]] && command -v hostname &>/dev/null; then
  ip_addr=$(hostname -I 2>/dev/null | awk '{for (i=1;i<=NF;i++) if ($i ~ /^[0-9]+\./) {print $i; exit}}')
fi
if [[ -z "$ip_addr" ]]; then
  printf '未知'
  exit 0
fi
if [[ "$ip_addr" =~ ^(10\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.) ]]; then
  printf '%s（局域网）' "$ip_addr"
else
  printf '%s（公网）' "$ip_addr"
fi
HOSTIP_EOF
)
  rc=0
  write_file_if_changed "$helper" "$helper_content" 755 1 || rc=$?
  if [[ "$rc" -eq 2 ]]; then
    log_error "写入 ${helper} 失败"
    return 1
  fi
  chmod 755 -- "$helper" 2>/dev/null || true
  chown root:root -- "$helper" 2>/dev/null || true
  return 0
}

# 配置 mail-whois.local，定制告警邮件内容
# shellcheck disable=SC2016
# 注：$GEO、$COUNTRY 等变量及 \n、\t 转义序列属于 fail2ban 模板，由 fail2ban 运行时展开
configure_mail_whois() {
  local config_file="/etc/fail2ban/action.d/mail-whois.local"
  local content
  local marker="# DebNAS managed: fail2ban mail-whois 告警邮件模板"
  if [[ -f "$config_file" ]] && ! grep -qF "$marker" "$config_file" 2>/dev/null; then
    log_warning "${config_file} 不是 DebNAS 生成的配置，保留用户文件并跳过覆盖"
    return 0
  fi
  content=$(cat <<'MAIL_EOF'
# DebNAS managed: fail2ban mail-whois 告警邮件模板
[INCLUDES]
before = mail-whois-common.conf

[Definition]
norestored = 1
actionstart = printf %%b "服务启动通知\n\n\
              服务信息\n\
              主机：<fq-hostname>\n\
              服务：<name>\n\
              来源：Fail2Ban\n\
              时间：$(date '+%%Y-%%m-%%d %%H:%%M:%%S')\n\n\
              说明\n\
              Fail2Ban 服务已启动，封禁策略开始生效。\n\n\
              DebNAS 项目主页\n\
              https://github.com/kekylin/debnas\n\n\
              此邮件由系统自动生成，请勿直接回复。\n" \
              | "__F2B_MAIL_WRAPPER__" -s "[Fail2Ban] <fq-hostname>，<name> 服务已启动" <dest>
actionstop = printf %%b "服务停止通知\n\n\
             服务信息\n\
             主机：<fq-hostname>\n\
             服务：<name>\n\
             来源：Fail2Ban\n\
             时间：$(date '+%%Y-%%m-%%d %%H:%%M:%%S')\n\n\
             说明\n\
             Fail2Ban 服务已停止，封禁策略不再生效。\n\n\
             DebNAS 项目主页\n\
             https://github.com/kekylin/debnas\n\n\
             此邮件由系统自动生成，请勿直接回复。\n" \
             | "__F2B_MAIL_WRAPPER__" -s "[Fail2Ban] <fq-hostname>，<name> 服务已停止" <dest>
actioncheck =
actionban = printf %%b "检测到暴力攻击\n\n\
            攻击目标\n\
            主机：<fq-hostname>\n\
            主机 IP：$("__F2B_HOST_IP_HELPER__" 2>/dev/null || printf '未知')\n\
            服务：<name>\n\
            时间：$(date '+%%Y-%%m-%%d %%H:%%M:%%S')\n\n\
            攻击者信息\n\
            IP：<ip>\n\
            @@GEO_LINE@@\n\
            攻击次数：<failures> 次\n\
            封禁时长：<bantime> 秒\n\n\
            处置说明\n\
            攻击者 IP <ip> 已加入防火墙黑名单。\n\
            手动解封：fail2ban-client set <name> unbanip <ip>\n\n\
            DebNAS 项目主页\n\
            https://github.com/kekylin/debnas\n\n\
            此邮件由系统自动生成，请勿直接回复。\n" \
            | "__F2B_MAIL_WRAPPER__" -s "[Fail2Ban] <fq-hostname>，<name> 疑似遭到暴力攻击" <dest>
actionunban =
[Init]
name = default
dest = root
MAIL_EOF
)

  # 来源地：内网/回环/链路本地地址不联网查询，直接标注“局域网”；
  # 公网地址默认通过 ipinfo.io HTTPS 查询（DEBNAS_FAIL2BAN_GEOIP 默认 1），显式设为 0 时标注“未查询”。
  # 多行写入 INI 续行（生成文件中每行 <160 列）；shell 在 $(...) 内按正常换行解析。
  local geo_line=""
  local -a geo_lines=()
  if env_get_bool DEBNAS_FAIL2BAN_GEOIP "${DEBNAS_DEFAULT_FAIL2BAN_GEOIP:-1}"; then
    geo_lines=(
      '$(IP="<ip>"'
      '            case "$IP" in'
      '              10.*|127.*|169.254.*|192.168.*|172.1[6-9].*|172.2[0-9].*|172.3[01].*)'
      '                printf "来源：局域网\n运营商：-" ;;'
      '              ::1|fe80:*|FE80:*|fc*|FC*|fd*|FD*)'
      '                printf "来源：局域网\n运营商：-" ;;'
      '              *)'
      '                GEO=$(/bin/curl -s --connect-timeout 3 --max-time 5 "https://ipinfo.io/<ip>/json" 2>/dev/null)'
      '                COUNTRY=$(printf "%%s" "$GEO" | grep -o '\''"country":[[:space:]]*"[^"]*"'\'' | cut -d'\''"'\'' -f4)'
      '                CITY=$(printf "%%s" "$GEO" | grep -o '\''"city":[[:space:]]*"[^"]*"'\'' | cut -d'\''"'\'' -f4)'
      '                ORG=$(printf "%%s" "$GEO" | grep -o '\''"org":[[:space:]]*"[^"]*"'\'' | cut -d'\''"'\'' -f4)'
      '                if [ -n "$CITY" ] && [ -n "$COUNTRY" ]; then LOC="$CITY, $COUNTRY"'
      '                elif [ -n "$COUNTRY" ]; then LOC="$COUNTRY"'
      '                else LOC="未知"; fi'
      '                printf "来源：%%s\n运营商：%%s" "$LOC" "${ORG:-未知}" ;;'
      '            esac'
      '          )'
    )
  else
    geo_lines=(
      '$(IP="<ip>"'
      '            case "$IP" in'
      '              10.*|127.*|169.254.*|192.168.*|172.1[6-9].*|172.2[0-9].*|172.3[01].*)'
      '                printf "来源：局域网\n运营商：-" ;;'
      '              ::1|fe80:*|FE80:*|fc*|FC*|fd*|FD*)'
      '                printf "来源：局域网\n运营商：-" ;;'
      '              *) printf "来源：未查询（DEBNAS_FAIL2BAN_GEOIP=0）\n运营商：-" ;;'
      '            esac'
      '          )'
    )
  fi
  local IFS=$'\n'
  geo_line="${geo_lines[*]}"
  geo_line+='\n'
  # 不用 ${content//…/…}：Bash 5.2 的 patsub_replacement 会把替换串里的 & 当成匹配文本，
  # geo_line 中的 `&&` 因而被展开成占位符（曾产生 `] @@GEO_LINE@@… [ -n` 的坏行动命令）
  if [[ "$content" == *@@GEO_LINE@@* ]]; then
    content="${content%%@@GEO_LINE@@*}${geo_line}${content#*@@GEO_LINE@@}"
  fi
  content="${content//__F2B_MAIL_WRAPPER__/${F2B_MAIL_WRAPPER}}"
  content="${content//__F2B_HOST_IP_HELPER__/${F2B_HOST_IP_HELPER}}"

  local wrc=0
  write_file_if_changed "$config_file" "$content" || wrc=$?
  case "$wrc" in
    0) _config_changed=1 ;;
    1) ;;
    *) log_error "写入 ${config_file} 失败"; return 1 ;;
  esac
}

# 配置 pam-generic，增强 Cockpit 登录防护
# 写入 DebNAS 自有 drop-in，不改 Debian 包自带的 jail.d/defaults-debian.conf
configure_pam_generic() {
  local config_file="/etc/fail2ban/jail.d/debnas-cockpit.local"
  local marker="# DebNAS 管理：Cockpit 登录防护"

  # 同名文件存在但没有 DebNAS 标记时视为用户自定义，不覆盖
  if [[ -f "$config_file" ]] && ! grep -qxF "$marker" "$config_file" 2>/dev/null; then
    log_warning "检测到用户自定义的 ${config_file}，保留不覆盖"
    return 0
  fi

  local new_content="${marker}
[pam-generic]
enabled = true
"
  local wrc=0
  write_file_if_changed "$config_file" "$new_content" || wrc=$?
  case "$wrc" in
    0) _config_changed=1 ;;
    1) ;;
    *) log_error "写入 ${config_file} 失败"; return 1 ;;
  esac
}

# 启动并启用 Fail2ban 服务，确保防护生效
start_fail2ban() {
  # 确保 firewalld 正在运行（Fail2ban 的封禁后端需要它）
  if ! service_ensure firewalld started; then
    log_error "Firewalld 未运行，Fail2ban 的封禁后端不可用"
    return 1
  fi
  if ! service_ensure firewalld enabled; then
    log_error "Firewalld 开机自启配置失败，重启后 Fail2ban 的封禁后端将不可用"
    return 1
  fi

  # 配置未变更时也必须确保服务已启动（可能因崩溃/手动停止而处于 stopped）
  if ! service_ensure fail2ban started; then
    log_error "Fail2ban 启动失败"
    return 1
  fi
  if ! service_ensure fail2ban enabled; then
    log_error "Fail2ban 开机自启配置失败"
    return 1
  fi
  if [[ $_config_changed -eq 1 ]]; then
    log_info "重启 Fail2ban 服务以加载新配置"
    if ! service_ensure fail2ban restarted; then
      log_error "Fail2ban 重启失败"
      return 1
    fi
  else
    log_detail "配置未变更，跳过 Fail2ban 服务重启"
  fi
}

# ==================== 只读探测契约（docs/ARCHITECTURE.md §4.5） ====================

# 列出运行中的 jail（逗号分隔）；需要 root（fail2ban 控制套接字仅 root 可写）
# 返回：0 成功（stdout 为 jail 列表，可能为空），1 无权限/查询失败
_f2b_running_jails() {
  local sock="/var/run/fail2ban/fail2ban.sock" out=""
  [[ -S "$sock" && -w "$sock" ]] || return 1
  command -v fail2ban-client &>/dev/null || return 1
  out=$(timeout 2 fail2ban-client status 2>/dev/null) || return 1
  out=$(sed -n 's/^.*Jail list:[[:space:]]*//p' <<< "$out" | tr -d '[:space:]') || out=""
  printf '%s' "$out"
}

# 当前状态：一行 "状态码|说明"
module_status() {
  if ! pkg_is_installed fail2ban; then
    echo "absent|未安装 Fail2ban"
    return 0
  fi
  if ! service_is_active fail2ban; then
    echo "warn|已安装但 Fail2ban 未运行"
    return 0
  fi
  local jails=""
  if jails=$(_f2b_running_jails); then
    if [[ ",${jails}," != *",sshd,"* ]]; then
      echo "warn|运行中，但 SSH 防护规则未启用（防护规则：${jails:-无}）"
    elif [[ ",${jails}," != *",pam-generic,"* ]]; then
      echo "partial|运行中，防护规则：${jails}（未启用 Cockpit 登录防护）"
    else
      echo "running|运行中，防护规则：${jails}"
    fi
    return 0
  fi
  # 服务进程 active 但控制套接字查询失败：不能据此断言 jail 防护有效，也不能仅凭文件存在报 running。
  echo "warn|Fail2ban 进程运行中，但无法查询 jail 状态（需 root/控制套接字）；不能确认 sshd 与 pam-generic 已生效"
}

# 预演：每行 "类型|目标|备注"（无副作用；与 main 的判断保持一致）
module_plan() {
  local IFS=$' \n\t'
  local jail_local="/etc/fail2ban/jail.local"
  local cockpit_jail="/etc/fail2ban/jail.d/debnas-cockpit.local"

  if pkg_is_installed fail2ban; then
    echo "info|Fail2ban|已安装，跳过安装"
  else
    echo "pkg|fail2ban|使用 apt 安装"
  fi

  if jail_local_is_managed "$jail_local"; then
    echo "write|防护规则文件|DebNAS 默认防护规则将写入 ${jail_local}（sshd 端口 $(sshd_listen_ports_csv --no-session)，封禁 1h/5 次/1d，Firewalld 封禁后端）；内容未变则跳过"
  else
    echo "info|防护规则文件|检测到用户自定义的 ${jail_local}，保留不覆盖"
  fi
  echo "write|/etc/fail2ban/action.d/mail-whois.local|告警邮件模板；内容未变则跳过"
  echo "write|${F2B_MAIL_WRAPPER}|Fail2Ban 发信包装：等待 Exim/网络就绪，重启/关机时抑制服务停止通知"
  echo "write|${F2B_HOST_IP_HELPER}|封禁告警主机 IP：默认路由主 IPv4，标注局域网/公网"

  if [[ -r "$cockpit_jail" ]] && grep -q '\[pam-generic\]' "$cockpit_jail" 2>/dev/null; then
    echo "info|防护规则配置|已启用 Cockpit 登录防护（已满足），配置文件：${cockpit_jail}"
  else
    echo "write|防护规则配置|写入 Cockpit 登录防护配置到 ${cockpit_jail}（内容未变则跳过）"
  fi

  if ! service_is_active firewalld; then
    if pkg_is_installed firewalld; then
      echo "service|Firewalld|启动（封禁后端需要）"
    else
      echo "risk|Firewalld|未安装 Firewalld，封禁后端不可用，启动步骤会失败；请先执行防火墙模块"
    fi
  fi
  echo "service|Fail2ban|设为开机自启；配置有变更时重启"
  local lan="" white="仅本机回环（局域网同样会被封，可在运行时设 DEBNAS_FAIL2BAN_IGNORE_LAN=1 放行直连网段）"
  lan=$(fail2ban_ignore_lan_subnets)
  [[ -n "$lan" ]] && white="本机及直连局域网 ${lan}（DEBNAS_FAIL2BAN_IGNORE_LAN=1）"
  echo "risk|封禁|同一 IP 1 天内失败 5 次封禁 1 小时；白名单${white}，管理员多次输错密码也会被封"
  local mail=""
  mail=$(notify_email_get 2>/dev/null) || mail=""
  if [[ -n "$mail" ]]; then
    echo "info|告警邮件|已配置通知邮箱：每次封禁发送邮件（邮件传输需可用，见邮件账户模块）"
  else
    echo "info|告警邮件|未配置通知邮箱：仅封禁，不发送告警邮件"
  fi
  return 0
}

# 主执行流程，串联各功能模块
main() {
  install_fail2ban
  configure_email
  configure_jail_local || exit "${ERROR_GENERAL}"

  log_info "安装告警邮件辅助脚本"
  configure_mail_helpers || exit "${ERROR_GENERAL}"

  log_info "配置告警邮件模板"
  configure_mail_whois || exit "${ERROR_GENERAL}"

  log_info "启用 Cockpit 登录防护"
  configure_pam_generic || exit "${ERROR_GENERAL}"

  start_fail2ban || exit "${ERROR_GENERAL}"
}

# 契约守卫：DEBNAS_MODULE_ACTION=status|plan 时只加载函数供只读探测，不执行 main（docs/ARCHITECTURE.md §4.5）
if [[ "${DEBNAS_MODULE_ACTION:-run}" == "run" ]]; then main "$@"; fi
