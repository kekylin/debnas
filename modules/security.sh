#!/bin/bash
# @module: security
# @name: 配置安全加固
# @category: 安全防护
# @depends:
# @version: 2.0.0
# @order: 40
# 功能：系统安全加固（su 限制、账户锁定、会话审计、空闲登出）

set -euo pipefail
IFS=$'\n\t'

# 加载公共模块，确保依赖函数和常量可用
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${SCRIPT_DIR}/lib/bootstrap.sh"

# 必备命令（依赖检查在 main 中执行，保证只读探测时顶层无副作用）
REQUIRED_CMDS=(grep sed awk stat id chmod chown mkdir cp)

# /etc/profile 中旧版 DebNAS 审计块的标识（仅用于清理，不再写入）
_SECURITY_PROFILE_MARKER="# DebNAS 安全审计配置"

# 会话审计配置：登录 shell 由 /etc/profile.d 加载，非登录交互 shell 由 /etc/bash.bashrc 引用
_SECURITY_SESSION_FILE="/etc/profile.d/debnas-session.sh"
_SECURITY_BASHRC_FILE="/etc/bash.bashrc"
_SECURITY_BASHRC_BEGIN="# BEGIN DebNAS session audit"
_SECURITY_BASHRC_END="# END DebNAS session audit"
_SECURITY_HISTORY_DIR="/var/log/history"

# faillock 通过 Debian 原生 pam-auth-update 配置（不直接手写 common-auth）
_SECURITY_FAILLOCK_PROFILE="/usr/share/pam-configs/debnas-faillock"
_SECURITY_FAILLOCK_NOTIFY="/usr/share/pam-configs/debnas-faillock-notify"

# PAM 变更前的一代回滚副本（仅用于本次应用失败时恢复，不提供历史版本）
_SECURITY_ROLLBACK_DIR="${DEBNAS_VAR_DIR:-/var/lib/debnas}/security/rollback"

# 判断启用 su 限制是否安全（不会锁死 root 或当前管理员）
# 参数：$1 - /etc/pam.d/su 当前内容；返回：0 可以启用，1 应跳过（已输出原因）
su_restriction_safe_to_apply() {
  local current_content="$1"
  # pam_rootok 是 root 免密 su 的前提，规则必须插在它之后；找不到则不改，避免锁死 root
  if ! grep -qE '^[[:space:]]*auth[[:space:]].*pam_rootok\.so' <<< "$current_content"; then
    log_warning "/etc/pam.d/su 中未找到 pam_rootok 行（非标准配置），跳过 su 限制，请手动配置"
    return 1
  fi

  # 防锁死：当前管理员必须在 sudo 组，否则启用后其将无法 su 到 root
  local admin_user="${SUDO_USER:-}"
  if [[ -z "$admin_user" || "$admin_user" == "root" ]]; then
    admin_user=$(logname 2>/dev/null) || admin_user=""
  fi
  if [[ -n "$admin_user" && "$admin_user" != "root" ]]; then
    local admin_groups
    admin_groups=$(id -nG "$admin_user" 2>/dev/null) || admin_groups=""
    if [[ " ${admin_groups} " != *" sudo "* ]]; then
      log_warning "当前管理员 ${admin_user} 不在 sudo 组，启用 su 限制后将无法 su 到 root，已跳过"
      log_warning "请先执行 usermod -aG sudo ${admin_user} 后重新运行本模块"
      return 1
    fi
  else
    local sudo_members
    sudo_members=$(getent group sudo 2>/dev/null | cut -d: -f4) || sudo_members=""
    if [[ -z "$sudo_members" ]]; then
      log_warning "sudo 组没有任何成员，启用 su 限制后普通用户将无法 su 到 root，已跳过"
      return 1
    fi
  fi
  return 0
}

# 配置 su 权限限制：仅 sudo 组成员可 su
# 规则插在 pam_rootok 之后，保证 root 自身 su 不受影响
configure_su_restrictions() {
  log_info "配置 su 权限限制"
  local current_content new_content
  if [[ -e /etc/pam.d/su && ! -r /etc/pam.d/su ]]; then
    log_error "无法读取 /etc/pam.d/su，拒绝覆盖"
    return 1
  fi
  current_content=$(cat /etc/pam.d/su 2>/dev/null) || current_content=""
  # 检测 PAM 文件是否已损坏（含 NUL 字节等非文本内容）
  if [[ -f /etc/pam.d/su ]] && od -An -v -tx1 /etc/pam.d/su 2>/dev/null | grep -w '00' >/dev/null; then
    log_error "/etc/pam.d/su 已损坏（含二进制内容），请手动修复"
    return 1
  fi
  # 只认未注释、强制控制字且位于 pam_rootok 之后的 pam_wheel 规则。
  # 旧实现把 auth optional/sufficient 或顺序错误的自定义配置也当成已加固。
  if _security_su_rule_valid_content "$current_content"; then
    log_detail "已启用 su 限制，跳过配置"
    return 0
  fi
  if ! su_restriction_safe_to_apply "$current_content"; then
    log_error "当前 su 配置不满足安全应用条件，未添加限制，系统未完成加固"
    return 1
  fi
  new_content=$(awk -v rule="auth       required   pam_wheel.so group=sudo use_uid" '
    { print } !done && /^[[:space:]]*auth[[:space:]].*pam_rootok\.so/ { print rule; done = 1 }' <<< "$current_content")
  local wrc=0
  write_file_if_changed "/etc/pam.d/su" "$new_content" || wrc=$?
  case "$wrc" in
    0) log_success "已添加 su 限制配置（仅 sudo 组成员可 su）" ;;
    1) log_detail "su 限制配置未变更" ;;
    *) log_error "写入 /etc/pam.d/su 失败"; return 1 ;;
  esac
}

# 判断给定 /etc/pam.d/su 内容是否包含真正生效的 su 限制：
# 非注释的 auth required/requisite pam_wheel.so ... group=sudo，且位于 pam_rootok 之后。
# 参数：$1 - pam.d/su 文本
_security_su_rule_valid_content() {
  awk '
    /^[[:space:]]*#/ || /^[[:space:]]*$/ { next }
    /^[[:space:]]*auth[[:space:]].*pam_rootok\.so/ && root_line == 0 { root_line = NR }
    /^[[:space:]]*auth[[:space:]]+(required|requisite)[[:space:]].*pam_wheel\.so.*[[:space:]]group[[:space:]]*=[[:space:]]*sudo([[:space:]]|$)/ && wheel_line == 0 { wheel_line = NR }
    END { exit !(root_line > 0 && wheel_line > root_line) }
  ' <<< "${1:-}"
}

# ==================== faillock（账户锁定） ====================

# pam-auth-update 配置：authfail（优先级 0，位于 pam_unix 之后）
_security_faillock_profile_content() {
  cat <<'PAMEOF'
Name: DebNAS account lockout (deny)
Default: yes
Priority: 0
Auth-Type: Primary
Auth:
    [default=die] pam_faillock.so authfail deny=5 unlock_time=900 fail_interval=900 audit
    sufficient pam_faillock.so authsucc deny=5 unlock_time=900 fail_interval=900 audit
PAMEOF
}

# pam-auth-update 配置：preauth（优先级 1024，位于 pam_unix 之前）与 account 阶段
_security_faillock_notify_content() {
  cat <<'PAMEOF'
Name: DebNAS account lockout (preauth)
Default: yes
Priority: 1024
Auth-Type: Primary
Auth:
    requisite pam_faillock.so preauth deny=5 unlock_time=900 fail_interval=900 audit
Account-Type: Primary
Account:
    required pam_faillock.so
PAMEOF
}

# 校验 pam_faillock 是否按正确顺序进入 PAM 栈
# 参数（可选，测试可传临时文件）：$1 - common-auth 路径；$2 - common-account 路径
# 返回：0 正确；1 未生效或顺序错误
# shellcheck disable=SC2120
_security_faillock_pam_valid() {
  local auth_file="${1:-/etc/pam.d/common-auth}"
  local account_file="${2:-/etc/pam.d/common-account}"
  [[ -r "$auth_file" && -r "$account_file" ]] || return 1

  # 忽略注释/空行，要求实际生效的 PAM 行同时具备正确的控制字、顺序和 authsucc
  # （authsucc 用于成功认证后清零 tally）。
  awk '
    /^[[:space:]]*#/ || /^[[:space:]]*$/ { next }
    /^[[:space:]]*auth[[:space:]]+(requisite|required)[[:space:]].*pam_faillock\.so.*[[:space:]]preauth([[:space:]]|$)/ && pre_line == 0 { pre_line = NR }
    /^[[:space:]]*auth[[:space:]].*pam_unix\.so/ && unix_line == 0 { unix_line = NR }
    /^[[:space:]]*auth[[:space:]].*pam_faillock\.so.*[[:space:]]authfail([[:space:]]|$)/ && fail_line == 0 { fail_line = NR }
    /^[[:space:]]*auth[[:space:]]+sufficient[[:space:]].*pam_faillock\.so.*[[:space:]]authsucc([[:space:]]|$)/ && succ_line == 0 { succ_line = NR }
    END {
      if (pre_line == 0 || unix_line == 0 || fail_line == 0 || succ_line == 0) exit 1
      exit !(pre_line < unix_line && unix_line < fail_line && fail_line < succ_line)
    }
  ' "$auth_file" || return 1
  awk '
    /^[[:space:]]*#/ || /^[[:space:]]*$/ { next }
    /^[[:space:]]*account[[:space:]]+(required|requisite)[[:space:]].*pam_faillock\.so([[:space:]]|$)/ { found = 1 }
    END { exit !found }
  ' "$account_file"
}

# 回滚 PAM 变更：优先恢复本次应用前的一代副本，副本不存在时移除配置并重建
_security_faillock_rollback() {
  local rc=0
  rm -f -- "$_SECURITY_FAILLOCK_PROFILE" "$_SECURITY_FAILLOCK_NOTIFY" 2>/dev/null || rc=1
  if [[ -f "${_SECURITY_ROLLBACK_DIR}/common-auth" && -f "${_SECURITY_ROLLBACK_DIR}/common-account" ]]; then
    cp -a -- "${_SECURITY_ROLLBACK_DIR}/common-auth" /etc/pam.d/common-auth 2>/dev/null || rc=1
    cp -a -- "${_SECURITY_ROLLBACK_DIR}/common-account" /etc/pam.d/common-account 2>/dev/null || rc=1
  else
    DEBIAN_FRONTEND=noninteractive pam-auth-update --package &>/dev/null || rc=1
  fi
  return "$rc"
}

# 配置账户锁定：连续失败 5 次锁定 15 分钟；root 默认不锁，避免锁死管理入口
configure_faillock() {
  log_info "配置账户锁定（faillock）"
  if ! command -v pam-auth-update >/dev/null 2>&1; then
    log_error "缺少 pam-auth-update，无法配置账户锁定"
    return 1
  fi

  local profile_content notify_content
  profile_content=$(_security_faillock_profile_content)
  notify_content=$(_security_faillock_notify_content)

  local changed=0 wrc=0
  write_file_if_changed "/usr/share/pam-configs/debnas-faillock" "$profile_content" || wrc=$?
  case "$wrc" in
    0) changed=1 ;;
    1) ;;
    *) log_error "写入 ${_SECURITY_FAILLOCK_PROFILE} 失败"; return 1 ;;
  esac
  wrc=0
  write_file_if_changed "/usr/share/pam-configs/debnas-faillock-notify" "$notify_content" || wrc=$?
  case "$wrc" in
    0) changed=1 ;;
    1) ;;
    *)
      log_error "写入 ${_SECURITY_FAILLOCK_NOTIFY} 失败"
      if ! _security_faillock_rollback; then
        log_warning "首份 faillock profile 的清理/回滚未完成，请检查 /etc/pam.d 与 /usr/share/pam-configs"
      fi
      return 1
      ;;
  esac

  if [[ "$changed" -eq 0 ]] && _security_faillock_pam_valid; then
    log_detail "账户锁定已生效，跳过配置"
    return 0
  fi

  # 变更前保存一代副本；PAM 配置错误会直接影响登录，必须可恢复
  mkdir -p -- "$_SECURITY_ROLLBACK_DIR" || { log_error "无法创建回滚目录"; return 1; }
  cp -a -- /etc/pam.d/common-auth "${_SECURITY_ROLLBACK_DIR}/common-auth" || { log_error "保存 PAM 备份失败"; return 1; }
  cp -a -- /etc/pam.d/common-account "${_SECURITY_ROLLBACK_DIR}/common-account" || { log_error "保存 PAM 备份失败"; return 1; }

  local pam_output="" pam_rc=0
  pam_output=$(DEBIAN_FRONTEND=noninteractive pam-auth-update --enable debnas-faillock --enable debnas-faillock-notify 2>&1) || pam_rc=$?
  if [[ "$pam_rc" -ne 0 ]]; then
    # 兼容不支持 --enable 的旧版 pam-auth-update，回退到按默认配置重建
    pam_rc=0
    pam_output=$(DEBIAN_FRONTEND=noninteractive pam-auth-update --package 2>&1) || pam_rc=$?
    if [[ "$pam_rc" -ne 0 ]]; then
      log_error "pam-auth-update 执行失败：${pam_output}"
      if ! _security_faillock_rollback; then
        log_error "PAM 回滚失败，请立即检查 /etc/pam.d/common-auth、common-account 与备份"
      else
        log_warning "已恢复 PAM 备份"
      fi
      return 1
    fi
  fi

  # 配置变更后若未生效，强制重建一次；仍不通过则回滚并报错
  if ! _security_faillock_pam_valid; then
    DEBIAN_FRONTEND=noninteractive pam-auth-update --force --enable debnas-faillock --enable debnas-faillock-notify &>/dev/null || true
  fi
  if ! _security_faillock_pam_valid; then
    log_error "pam_faillock 未按预期进入认证栈"
    if ! _security_faillock_rollback; then
      log_error "PAM 回滚失败，请立即检查 /etc/pam.d/common-auth、common-account 与备份"
    else
      log_warning "已恢复 PAM 备份"
    fi
    return 1
  fi

  log_success "已启用账户锁定（连续失败 5 次锁定 15 分钟，root 默认不锁）"
  log_detail "解锁命令：faillock --user <用户名> --reset"
}

# ==================== 会话审计与空闲登出 ====================

# 登录 shell 与非登录交互 shell 共用的审计配置
_security_session_file_content() {
  cat <<'SESSIONEOF'
# DebNAS 会话审计（由 security 模块生成，请勿手动修改）
# 由 /etc/profile.d 加载，并由 /etc/bash.bashrc 引用；仅对交互式 bash 生效。
if [ -z "${BASH_VERSION:-}" ]; then
    return 0 2>/dev/null || exit 0
fi
case $- in
    *i*) ;;
    *) return 0 2>/dev/null || exit 0 ;;
esac

# 空闲 15 分钟自动退出
TMOUT=900

# 命令历史：即时追加、保留更多条数、记录时间
HISTSIZE=100000
HISTFILESIZE=100000
HISTTIMEFORMAT='%Y-%m-%d %H:%M:%S '
shopt -s histappend 2>/dev/null || true
case "${PROMPT_COMMAND:-}" in
    *"history -a"*) ;;
    *) PROMPT_COMMAND="history -a${PROMPT_COMMAND:+; ${PROMPT_COMMAND}}" ;;
esac

_debnas_user=$(id -un 2>/dev/null) || _debnas_user="${USER:-unknown}"
_debnas_ip=$(who -u am i 2>/dev/null | awk 'NR == 1 { print $NF }' | sed 's/[()]//g')
[ -n "$_debnas_ip" ] || _debnas_ip=$(hostname 2>/dev/null) || _debnas_ip="unknown"
_debnas_histdir="/var/log/history/${_debnas_user}"
if [ ! -e "$_debnas_histdir" ] && [ ! -L "$_debnas_histdir" ]; then
    mkdir -m 300 "$_debnas_histdir" 2>/dev/null
fi
if [ -d "$_debnas_histdir" ] && [ ! -L "$_debnas_histdir" ] && [ "$(stat -c %u "$_debnas_histdir" 2>/dev/null)" = "$(id -u)" ]; then
    HISTFILE="${_debnas_histdir}/${_debnas_user}@${_debnas_ip}_$(date +%Y%m%d_%H%M%S)_$$"
    export HISTFILE
else
    if command -v logger >/dev/null 2>&1; then
        logger -t debnas-security "审计目录不可用，命令历史未集中记录：${_debnas_histdir}" 2>/dev/null
    fi
    printf '%s\n' "DebNAS: 无法使用审计目录 ${_debnas_histdir}，命令历史将记录在用户家目录" >&2
fi
unset _debnas_user _debnas_ip _debnas_histdir
SESSIONEOF
}

# /etc/bash.bashrc 中的受管块（非登录交互 shell 加载同一份配置）
_security_bashrc_block() {
  cat <<'BRCEOF'
# BEGIN DebNAS session audit
if [ -r /etc/profile.d/debnas-session.sh ]; then
    . /etc/profile.d/debnas-session.sh
fi
# END DebNAS session audit
BRCEOF
}

# 合并 /etc/bash.bashrc 受管块：已存在则原位替换，否则追加
# 参数：$1 - 当前内容；$2 - 受管块；输出：合并后的内容
# 返回：0 成功；1 受管块不完整（有 BEGIN 无 END）
_security_bashrc_merge() {
  local current="$1" block="$2"
  if [[ "$current" == *"$_SECURITY_BASHRC_BEGIN"* ]]; then
    [[ "$current" == *"$_SECURITY_BASHRC_END"* ]] || return 1
    local prefix="${current%%"$_SECURITY_BASHRC_BEGIN"*}"
    local suffix="${current#*"$_SECURITY_BASHRC_END"}"
    printf '%s%s%s' "$prefix" "$block" "$suffix"
    return 0
  fi
  printf '%s' "$current"
  [[ -z "$current" || "$current" == *$'\n' ]] || printf '\n'
  printf '\n%s\n' "$block"
}

# 旧版 /etc/profile 审计块全文（v1：当前 HISTDIR 实现）
_security_profile_block_v1() {
  cat <<'PROFILEEOF'
# DebNAS 安全审计配置
# 超时自动退出（15分钟）
TMOUT=900
# 在历史命令中启用人类可读时间戳
export HISTTIMEFORMAT="%Y-%m-%d %H:%M:%S "
# 记录所有用户的登录和操作日志
export HISTSIZE=4096
USER=$(whoami)
USER_IP=$(who -u am i 2>/dev/null | awk '{print $NF}' | sed -e 's/[()]//g')
if [ "$USER_IP" = "" ]; then
    USER_IP=$(hostname)
fi
HISTDIR="/var/log/history/${USER}"
if [ ! -e "$HISTDIR" ] && [ ! -L "$HISTDIR" ]; then
    mkdir -m 300 "$HISTDIR" 2>/dev/null
fi
if [ -d "$HISTDIR" ] && [ ! -L "$HISTDIR" ] && [ "$(stat -c %u "$HISTDIR" 2>/dev/null)" = "$(id -u)" ]; then
    export HISTFILE="${HISTDIR}/${USER}@${USER_IP}_$(date +"%Y%m%d_%H:%M:%S")"
fi
PROFILEEOF
}

# 旧版 /etc/profile 审计块全文（v0：抢建风险版本）
_security_profile_block_v0() {
  cat <<'PROFILEEOF'
# DebNAS 安全审计配置
# 超时自动退出（15分钟）
TMOUT=900
# 在历史命令中启用人类可读时间戳
export HISTTIMEFORMAT="%Y-%m-%d %H:%M:%S "
# 记录所有用户的登录和操作日志
export HISTSIZE=4096
USER=$(whoami)
USER_IP=$(who -u am i 2>/dev/null | awk '{print $NF}' | sed -e 's/[()]//g')
if [ "$USER_IP" = "" ]; then
    USER_IP=$(hostname)
fi
HISTDIR="/var/log/history/${LOGNAME}"
if [ ! -d "$HISTDIR" ]; then
    mkdir -m 300 -p "$HISTDIR"
    chown "$USER:$USER" "$HISTDIR"
fi
export HISTFILE="${HISTDIR}/${USER}@${USER_IP}_$(date +"%Y%m%d_%H:%M:%S")"
PROFILEEOF
}

# 从 /etc/profile 内容中移除旧版审计块
# 参数：$1 - 当前内容；输出：移除后的内容
# 返回：0 已处理（可能无需移除）；1 检测到 marker 但无法识别块边界，需人工处理
_security_strip_profile_block() {
  local current="$1" block_v1 block_v0
  block_v1=$(_security_profile_block_v1)
  block_v0=$(_security_profile_block_v0)
  if [[ "$current" == *"$block_v1"* ]]; then
    printf '%s' "${current/"$block_v1"/}"
    return 0
  fi
  if [[ "$current" == *"$block_v0"* ]]; then
    printf '%s' "${current/"$block_v0"/}"
    return 0
  fi
  if [[ "$current" == *"$_SECURITY_PROFILE_MARKER"* ]]; then
    return 1
  fi
  printf '%s' "$current"
}

# 确保审计目录存在，权限 1733、属主 root:root
_security_ensure_history_dir() {
  if [[ -L "$_SECURITY_HISTORY_DIR" ]]; then
    log_error "${_SECURITY_HISTORY_DIR} 是符号链接，拒绝配置"
    return 1
  fi
  mkdir -p -- "$_SECURITY_HISTORY_DIR" || { log_error "创建 ${_SECURITY_HISTORY_DIR} 失败"; return 1; }
  local mode="" owner=""
  mode=$(stat -c '%a' "$_SECURITY_HISTORY_DIR" 2>/dev/null) || mode=""
  owner=$(stat -c '%u:%g' "$_SECURITY_HISTORY_DIR" 2>/dev/null) || owner=""
  if [[ "$mode" == "1733" && "$owner" == "0:0" ]]; then
    log_detail "${_SECURITY_HISTORY_DIR} 权限与属主已满足要求"
    return 0
  fi
  chmod 1733 "$_SECURITY_HISTORY_DIR" || { log_error "设置 ${_SECURITY_HISTORY_DIR} 权限失败"; return 1; }
  chown root:root "$_SECURITY_HISTORY_DIR" || { log_error "设置 ${_SECURITY_HISTORY_DIR} 属主失败"; return 1; }
  log_success "已设置 ${_SECURITY_HISTORY_DIR} 权限 1733 root:root"
}

# 配置会话历史集中审计、即时落盘与空闲登出
configure_session_audit() {
  log_info "配置会话审计与空闲登出"
  _security_ensure_history_dir || return 1

  # 先检查旧版 /etc/profile 审计块；无法识别时不做任何新写入，避免两套配置互相覆盖
  local profile_current="" profile_clean="" profile_changed=0
  if [[ -e /etc/profile ]]; then
    if [[ ! -r /etc/profile ]]; then
      log_error "无法读取 /etc/profile，无法清理旧审计块"
      return 1
    fi
    profile_current=$(cat /etc/profile 2>/dev/null) || { log_error "读取 /etc/profile 失败"; return 1; }
    if [[ "$profile_current" == *"$_SECURITY_PROFILE_MARKER"* ]]; then
      if ! profile_clean=$(_security_strip_profile_block "$profile_current"); then
        log_error "检测到无法识别的旧审计块，请手动删除 /etc/profile 中 '${_SECURITY_PROFILE_MARKER}' 起始的整段后重试"
        return 1
      fi
      if [[ -z "$profile_clean" ]]; then
        log_error "/etc/profile 清理后为空，拒绝写入"
        return 1
      fi
      profile_changed=1
    fi
  fi

  local content="" wrc=0 rc=0
  content=$(_security_session_file_content)
  write_file_if_changed "/etc/profile.d/debnas-session.sh" "$content" || wrc=$?
  case "$wrc" in
    0) log_success "已写入会话审计配置：${_SECURITY_SESSION_FILE}" ;;
    1) log_detail "会话审计配置未变更" ;;
    *) log_error "写入 ${_SECURITY_SESSION_FILE} 失败"; return 1 ;;
  esac

  local bashrc_current="" bashrc_new="" block=""
  if [[ -e "$_SECURITY_BASHRC_FILE" ]]; then
    if [[ ! -r "$_SECURITY_BASHRC_FILE" ]]; then
      log_error "无法读取 ${_SECURITY_BASHRC_FILE}，拒绝覆盖"
      return 1
    fi
    bashrc_current=$(cat "$_SECURITY_BASHRC_FILE" 2>/dev/null) || { log_error "读取 ${_SECURITY_BASHRC_FILE} 失败"; return 1; }
  fi
  block=$(_security_bashrc_block)
  if ! bashrc_new=$(_security_bashrc_merge "$bashrc_current" "$block"); then
    log_error "${_SECURITY_BASHRC_FILE} 中 DebNAS 受管块不完整（缺少结束标记），请手动检查"
    return 1
  fi
  wrc=0
  write_file_if_changed "/etc/bash.bashrc" "$bashrc_new" || wrc=$?
  case "$wrc" in
    0) log_success "已为非登录交互 shell 启用会话审计" ;;
    1) log_detail "非登录 shell 审计已配置，跳过" ;;
    *) log_error "写入 ${_SECURITY_BASHRC_FILE} 失败"; rc=1 ;;
  esac

  if [[ "$profile_changed" -eq 1 ]]; then
    wrc=0
    write_file_if_changed "/etc/profile" "$profile_clean" || wrc=$?
    case "$wrc" in
      0) log_success "已清理 /etc/profile 中的旧版审计块" ;;
      1) log_detail "旧版审计块无需清理" ;;
      *) log_error "写入 /etc/profile 失败"; rc=1 ;;
    esac
  fi

  return "$rc"
}

# ==================== 只读状态探测 ====================

# su 限制是否在 /etc/pam.d/su 中真正生效
# 返回：0 生效，1 未生效，2 无法读取
_security_su_state() {
  [[ -r /etc/pam.d/su ]] || return 2
  local content
  content=$(cat /etc/pam.d/su 2>/dev/null) || content=""
  _security_su_rule_valid_content "$content" && return 0
  return 1
}

# 返回：0 已生效，1 未配置，2 部分/异常
_security_faillock_state() {
  [[ -r /etc/pam.d/common-auth && -r /etc/pam.d/common-account ]] || return 2
  if _security_faillock_pam_valid; then
    [[ -f "$_SECURITY_FAILLOCK_PROFILE" && -f "$_SECURITY_FAILLOCK_NOTIFY" ]] && return 0
    return 2
  fi
  [[ -f "$_SECURITY_FAILLOCK_PROFILE" || -f "$_SECURITY_FAILLOCK_NOTIFY" ]] && return 2
  return 1
}

# 返回：0 已生效，1 未配置，2 部分/异常
_security_session_state() {
  [[ -f "$_SECURITY_SESSION_FILE" ]] || return 1
  grep -q 'history -a' "$_SECURITY_SESSION_FILE" 2>/dev/null || return 2
  grep -q 'TMOUT=900' "$_SECURITY_SESSION_FILE" 2>/dev/null || return 2

  if [[ -r "$_SECURITY_BASHRC_FILE" ]]; then
    grep -qF "$_SECURITY_BASHRC_BEGIN" "$_SECURITY_BASHRC_FILE" 2>/dev/null || return 2
  else
    return 2
  fi

  if [[ -r /etc/profile ]] && grep -qF "$_SECURITY_PROFILE_MARKER" /etc/profile 2>/dev/null; then
    return 2
  fi

  local dir_state=""
  dir_state=$(stat -c '%a:%u:%g' "$_SECURITY_HISTORY_DIR" 2>/dev/null) || dir_state=""
  [[ "$dir_state" == "1733:0:0" ]] || return 2
  return 0
}

# 当前状态：一行 "状态码|说明"
module_status() {
  local -a done_items=() todo_items=()
  local st=0 su_st=0

  st=0
  _security_su_state || st=$?
  su_st=$st
  case "$st" in
    0) done_items+=("su 限制") ;;
    1) todo_items+=("su 限制") ;;
    *) todo_items+=("su 限制（需 root 查看）") ;;
  esac

  st=0
  _security_faillock_state || st=$?
  case "$st" in
    0) done_items+=("账户锁定") ;;
    1) todo_items+=("账户锁定") ;;
    *) todo_items+=("账户锁定（部分）") ;;
  esac

  st=0
  _security_session_state || st=$?
  case "$st" in
    0) done_items+=("会话审计") ;;
    1) todo_items+=("会话审计") ;;
    *) todo_items+=("会话审计（部分）") ;;
  esac

  local done_str="" todo_str="" item
  for item in "${done_items[@]}"; do done_str+="${done_str:+、}${item}"; done
  for item in "${todo_items[@]}"; do todo_str+="${todo_str:+、}${item}"; done

  if [[ ${#todo_items[@]} -eq 0 ]]; then
    echo "applied|已生效：${done_str}"
  elif [[ ${#done_items[@]} -eq 0 ]]; then
    if [[ "$su_st" -eq 2 ]]; then
      echo "unknown|未检测到加固配置（部分文件需 root 查看）"
    else
      echo "absent|未配置 su 限制、账户锁定、会话审计"
    fi
  else
    echo "partial|已生效：${done_str}；待处理：${todo_str}"
  fi
}

# 预演：每行 "类型|目标|备注"（无副作用；与 main 的判断保持一致）
module_plan() {
  local IFS=$' \n\t'
  local st=0 su_content=""

  st=0
  _security_su_state || st=$?
  if [[ "$st" -eq 0 ]]; then
    echo "info|su 限制|已生效（已满足）"
  elif [[ "$st" -eq 2 ]]; then
    echo "write|/etc/pam.d/su|当前无权读取；未配置时在 pam_rootok 之后插入 pam_wheel.so group=sudo"
    echo "risk|su 限制|启用后仅 sudo 组成员可 su；当前管理员不在 sudo 组时自动跳过"
  else
    su_content=$(cat /etc/pam.d/su 2>/dev/null) || su_content=""
    if ! grep -qE '^[[:space:]]*auth[[:space:]].*pam_rootok\.so' <<< "$su_content"; then
      echo "risk|/etc/pam.d/su|未找到 pam_rootok 行（非标准配置），将跳过 su 限制，需手动配置"
    elif su_restriction_safe_to_apply "$su_content" &>/dev/null; then
      echo "write|/etc/pam.d/su|在 pam_rootok 之后插入 pam_wheel.so group=sudo use_uid"
      echo "risk|su 限制|启用后仅 sudo 组成员可 su（root 自身不受影响）"
    else
      echo "risk|su 限制|当前管理员不在 sudo 组（或 sudo 组无成员），将跳过 su 限制以防锁死"
    fi
  fi

  st=0
  _security_faillock_state || st=$?
  if [[ "$st" -eq 0 ]]; then
    echo "info|账户锁定|已生效（连续失败 5 次锁定 15 分钟，root 默认不锁）"
  else
    echo "write|${_SECURITY_FAILLOCK_PROFILE}|通过 pam-auth-update 启用 pam_faillock（内容未变则跳过）"
    echo "write|${_SECURITY_FAILLOCK_NOTIFY}|pam_faillock 的 preauth 与 account 阶段（内容未变则跳过）"
    echo "risk|账户锁定|连续失败 5 次锁定 15 分钟；可使用 faillock --user <用户名> --reset 解锁"
  fi

  st=0
  _security_session_state || st=$?
  if [[ "$st" -eq 0 ]]; then
    echo "info|会话审计|已生效（即时落盘、集中目录、空闲 15 分钟登出）"
  else
    echo "write|${_SECURITY_SESSION_FILE}|写入会话审计配置（历史即时追加、TMOUT、集中 HISTFILE）"
    echo "write|${_SECURITY_BASHRC_FILE}|写入受管块，让非登录交互 shell 也加载审计配置"
    echo "write|${_SECURITY_HISTORY_DIR}|目录权限 1733 root:root（命令审计日志目录）"
    if [[ -r /etc/profile ]] && grep -qF "$_SECURITY_PROFILE_MARKER" /etc/profile 2>/dev/null; then
      echo "write|/etc/profile|移除旧版 DebNAS 审计块，避免覆盖新的 HISTFILE 设置"
    fi
    echo "risk|会话审计|登录 shell 空闲 15 分钟自动退出；命令历史集中记录到 ${_SECURITY_HISTORY_DIR}"
  fi

  return 0
}

main() {
  check_dependencies "${REQUIRED_CMDS[@]}" || { log_error "依赖缺失，请先安装必备命令：${REQUIRED_CMDS[*]}"; exit "${ERROR_DEPENDENCY}"; }
  log_info "配置系统安全加固"

  local rc=0
  configure_su_restrictions || rc=1
  configure_faillock || rc=1
  configure_session_audit || rc=1

  if [[ "$rc" -ne 0 ]]; then
    log_error "部分安全加固未完成，请检查上方日志"
    exit "${ERROR_GENERAL}"
  fi
  log_detail "安全加固已就绪"
}

# 契约守卫：DEBNAS_MODULE_ACTION=status|plan 时只加载函数供只读探测，不执行 main（docs/ARCHITECTURE.md §4.5）
if [[ "${DEBNAS_MODULE_ACTION:-run}" == "run" ]]; then main "$@"; fi
