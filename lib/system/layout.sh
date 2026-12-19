#!/bin/bash
# 功能：DebNAS 文件布局常量（FHS 同名目录）+ 通知邮箱读写 + 登录通知 PAM 行维护
# 说明：项目自有文件统一放在 /etc/debnas、/var/lib/debnas、/var/log/debnas、/opt/debnas、
#       /usr/local/libexec/debnas；系统程序必须从固定位置读取的配置
#       （/etc/hosts、firewalld、fail2ban、ssh、apt、pam.d 等）原地修改，不在此列。
#       常量均为 ${VAR:-默认} 形式（不设 readonly），便于测试以普通用户覆盖到 /tmp。
# 依赖: core/logging.sh（由 bootstrap-core.sh 加载）；写文件时使用 utils.sh 的 write_file_if_changed

set -euo pipefail
IFS=$'\n\t'

# ==================== 目录常量 ====================

DEBNAS_ETC_DIR="${DEBNAS_ETC_DIR:-/etc/debnas}"                     # 配置
DEBNAS_VAR_DIR="${DEBNAS_VAR_DIR:-/var/lib/debnas}"                 # 状态/数据/报告
DEBNAS_LOG_ROOT="${DEBNAS_LOG_ROOT:-${DEBNAS_LOG_DIR:-/var/log/debnas}}" # 日志与卸载记录（与 core/logging.sh 的 DEBNAS_LOG_DIR 互为回退）
DEBNAS_OPT_DIR="${DEBNAS_OPT_DIR:-/opt/debnas}"                     # 程序
DEBNAS_BIN="${DEBNAS_BIN:-/usr/local/bin/debnas}"                   # 全局命令包装脚本
DEBNAS_LIBEXEC_DIR="${DEBNAS_LIBEXEC_DIR:-/usr/local/libexec/debnas}" # 供系统程序回调的辅助脚本
DEBNAS_MANIFEST_FILE="${DEBNAS_MANIFEST_FILE:-${DEBNAS_VAR_DIR}/manifest}"

# ==================== 自有目录注册表 ====================

# DebNAS 自有目录清单（供 debnas paths、debnas files、文档和测试共用）
# 每行：路径|用途|权限|生命周期/保留策略
# 说明：临时目录由 tempfile.sh 的 DEBNAS_TMP_BASE 管理，不属于持久目录，单独展示。
DEBNAS_OWN_DIR_SPECS=(
  "${DEBNAS_ETC_DIR}|配置/模块数据|755|持久"
  "${DEBNAS_VAR_DIR}|状态/数据/报告|755|持久"
  "${DEBNAS_LOG_ROOT}|日志与卸载记录|755|日志 30 天；卸载记录保留"
  "${DEBNAS_OPT_DIR}|程序|755|升级整树替换"
  "${DEBNAS_LIBEXEC_DIR}|辅助脚本（供 PAM 等系统程序调用）|755|随程序升级替换"
)

# 输出完整自有目录注册表
# 参数：无
# 输出：每行 路径|用途|权限|保留策略
# 返回：始终 0
debnas_own_dir_specs() {
  local spec
  for spec in "${DEBNAS_OWN_DIR_SPECS[@]}"; do
    printf '%s\n' "$spec"
  done
}

# 输出自有目录（只保留路径和用途），供 manifest 等调用方复用
# 参数：无
# 输出：每行 路径|用途
# 返回：始终 0
debnas_own_dirs() {
  local spec
  for spec in "${DEBNAS_OWN_DIR_SPECS[@]}"; do
    printf '%s\n' "${spec%|*|*}"
  done
}

# ==================== 文件常量 ====================

# 系统通知收件邮箱（mail-account 写入；login-mail / sys-patches / fail2ban 读取）
DEBNAS_NOTIFY_EMAIL_FILE="${DEBNAS_NOTIFY_EMAIL_FILE:-${DEBNAS_ETC_DIR}/notify_email}"
# 旧位置（v3 及以前）：读取时作为回退，保留一个版本后移除
DEBNAS_LEGACY_NOTIFY_EMAIL_FILE="${DEBNAS_LEGACY_NOTIFY_EMAIL_FILE:-/etc/exim4/notify_email}"

# PAM 登录通知脚本（由 pam_exec 调用）
DEBNAS_LOGIN_NOTIFY_SCRIPT="${DEBNAS_LOGIN_NOTIFY_SCRIPT:-${DEBNAS_LIBEXEC_DIR}/login-notify.sh}"
DEBNAS_LEGACY_LOGIN_NOTIFY_SCRIPT="${DEBNAS_LEGACY_LOGIN_NOTIFY_SCRIPT:-/etc/pam.d/login-notify.sh}"
DEBNAS_PAM_SESSION_FILE="${DEBNAS_PAM_SESSION_FILE:-/etc/pam.d/common-session}"

# ==================== 通知邮箱 ====================

# 读取通知收件邮箱（取首行并去掉空白）
# 参数：无
# 输出：邮箱地址
# 返回：0 已配置，1 未配置/为空
# 说明：新路径不存在时回退旧路径 /etc/exim4/notify_email（兼容一个版本）
notify_email_get() {
  local f email=""
  for f in "$DEBNAS_NOTIFY_EMAIL_FILE" "$DEBNAS_LEGACY_NOTIFY_EMAIL_FILE"; do
    [[ -n "$f" && -f "$f" && -r "$f" ]] || continue
    email=$(head -n 1 -- "$f" 2>/dev/null | tr -d '[:space:]') || email=""
    if [[ -n "$email" ]]; then
      printf '%s' "$email"
      return 0
    fi
    # 新路径存在但为空：视为未配置，不再回退旧路径
    return 1
  done
  return 1
}

# 返回当前生效的通知邮箱文件路径（用于提示信息）
# 输出：新路径存在时输出新路径；否则旧路径存在时输出旧路径；都不存在输出新路径
notify_email_file() {
  if [[ -f "$DEBNAS_NOTIFY_EMAIL_FILE" ]]; then
    printf '%s' "$DEBNAS_NOTIFY_EMAIL_FILE"
  elif [[ -f "$DEBNAS_LEGACY_NOTIFY_EMAIL_FILE" ]]; then
    printf '%s' "$DEBNAS_LEGACY_NOTIFY_EMAIL_FILE"
  else
    printf '%s' "$DEBNAS_NOTIFY_EMAIL_FILE"
  fi
}

# 写入通知收件邮箱（权限 640，属主 root）
# 参数：$1 - 邮箱地址
# 返回：0 已写入或未变更，1 失败
# 说明：旧路径若仍是普通文件，替换为指向新路径的符号链接，避免旧脚本读到过期地址
notify_email_set() {
  local email="${1:-}"
  if [[ -z "$email" ]]; then
    log_error "notify_email_set: 邮箱地址为空"
    return 1
  fi
  local rc=0
  write_file_if_changed "$DEBNAS_NOTIFY_EMAIL_FILE" "$email" 640 1 || rc=$?
  if [[ "$rc" -eq 2 ]]; then
    return 1
  fi
  # 已存在文件 write_file_if_changed 不改属主；这里显式收紧（普通用户测试时 chown 失败忽略）
  chmod 640 -- "$DEBNAS_NOTIFY_EMAIL_FILE" 2>/dev/null || true
  chown root:root -- "$DEBNAS_NOTIFY_EMAIL_FILE" 2>/dev/null || true
  layout_link_legacy_notify_email || true
  return 0
}

# 把旧通知邮箱路径替换为指向新路径的符号链接（幂等）
# 返回：0 已是链接/已替换/无需处理，1 失败
layout_link_legacy_notify_email() {
  local legacy="$DEBNAS_LEGACY_NOTIFY_EMAIL_FILE" target="$DEBNAS_NOTIFY_EMAIL_FILE"
  [[ -n "$legacy" && -n "$target" && -f "$target" ]] || return 0
  # 旧路径与新路径相同时不能先删除再建链接（会删掉目标并留下自指链接）
  [[ "$legacy" != "$target" ]] || return 0
  if [[ -L "$legacy" ]]; then
    local current
    current=$(readlink -- "$legacy" 2>/dev/null) || current=""
    [[ "$current" == "$target" ]] && return 0
    # 指向别处（如旧目标）：替换为指向新路径的链接
    rm -f -- "$legacy" || return 1
    ln -s -- "$target" "$legacy" || return 1
    return 0
  fi
  # 旧位置所在目录不存在（如未安装 exim4）：不创建
  [[ -d "$(dirname -- "$legacy")" ]] || return 0
  if [[ -e "$legacy" ]]; then
    [[ -f "$legacy" ]] || return 0
    rm -f -- "$legacy" || return 1
  fi
  ln -s -- "$target" "$legacy" || return 1
  return 0
}

# ==================== 登录通知 PAM 行 ====================

# 生成 pam_exec 行
# 参数：$1 - 脚本路径
# 说明：seteuid 让脚本以有效 UID（root）运行。不加时 pam_exec 用调用进程的真实 UID：
#       普通用户 su / pkexec 时真实 UID 是该用户，只有目标身份带 root 组（如 su 到 root）
#       才碰巧读得到 750 的脚本和 640 的通知邮箱；su 到其他普通用户时登录通知静默不发
_layout_pam_notify_line() {
  printf 'session optional pam_exec.so debug seteuid /bin/bash %s' "$1"
}

# 旧格式 pam_exec 行（不带 seteuid）：只用于识别，sync 时原位升级为新格式
# 参数：$1 - 脚本路径
_layout_pam_notify_line_noeuid() {
  printf 'session optional pam_exec.so debug /bin/bash %s' "$1"
}

# 把 PAM 文件中的登录通知行统一为指向指定脚本的单一一行（幂等）
# 参数：$1 - 目标脚本路径（空字符串表示移除所有登录通知行）
#       $2 - PAM 文件（可选，默认 DEBNAS_PAM_SESSION_FILE）
# 返回：0 已变更，1 未变更，2 失败
# 说明：识别新旧两种脚本路径、带与不带 seteuid 两种格式的行；旧行原位替换为新行，
#       多余的重复行删除，不会留下两条
login_notify_pam_sync() {
  local script="${1-}"
  local pam_file="${2:-$DEBNAS_PAM_SESSION_FILE}"
  local new_line="" line content="" inserted=0 changed=0 known p
  local -a known_lines=()
  for p in "$DEBNAS_LEGACY_LOGIN_NOTIFY_SCRIPT" "$DEBNAS_LOGIN_NOTIFY_SCRIPT" "$script"; do
    [[ -n "$p" ]] || continue
    known_lines+=("$(_layout_pam_notify_line "$p")" "$(_layout_pam_notify_line_noeuid "$p")")
  done
  [[ -z "$script" ]] || new_line=$(_layout_pam_notify_line "$script")

  if [[ ! -f "$pam_file" ]]; then
    [[ -n "$script" ]] || return 1
    log_error "PAM 文件不存在：${pam_file}"
    return 2
  fi

  local -a lines=()
  mapfile -t lines < "$pam_file" || return 2
  for line in "${lines[@]}"; do
    # 只比较去掉首尾空白后的整行，避免误伤注释或其他 pam_exec 行
    local trimmed="${line#"${line%%[![:space:]]*}"}"
    trimmed="${trimmed%"${trimmed##*[![:space:]]}"}"
    known=0
    for p in "${known_lines[@]}"; do
      if [[ "$trimmed" == "$p" ]]; then known=1; break; fi
    done
    if [[ "$known" -eq 1 ]]; then
      if [[ -n "$new_line" && "$inserted" -eq 0 ]]; then
        content+="${new_line}"$'\n'
        inserted=1
        [[ "$line" == "$new_line" ]] || changed=1
      else
        changed=1
      fi
      continue
    fi
    content+="${line}"$'\n'
  done
  if [[ -n "$new_line" && "$inserted" -eq 0 ]]; then
    content+="${new_line}"$'\n'
    changed=1
  fi
  [[ "$changed" -eq 1 ]] || return 1
  if [[ -z "${content//[[:space:]]/}" ]]; then
    log_error "拒绝把 PAM 文件写成空文件：${pam_file}"
    return 2
  fi
  # write_file_if_changed 会补一个结尾换行
  content="${content%$'\n'}"
  local rc=0
  write_file_if_changed "$pam_file" "$content" "" 1 || rc=$?
  return "$rc"
}

# 判断 PAM 文件是否仍引用指定脚本
# 参数：$1 - 脚本路径；$2 - PAM 文件（可选）
# 返回：0 引用（带或不带 seteuid 的行均算），1 未引用
login_notify_pam_references() {
  local script="$1" pam_file="${2:-$DEBNAS_PAM_SESSION_FILE}"
  [[ -f "$pam_file" ]] || return 1
  _DEBNAS_PAM_LINE="$(_layout_pam_notify_line "$script")" \
  _DEBNAS_PAM_LINE_OLD="$(_layout_pam_notify_line_noeuid "$script")" awk '
    BEGIN { want = ENVIRON["_DEBNAS_PAM_LINE"]; want_old = ENVIRON["_DEBNAS_PAM_LINE_OLD"]; found = 0 }
    { line = $0; sub(/^[[:space:]]+/, "", line); sub(/[[:space:]]+$/, "", line) }
    line == want || line == want_old { found = 1 }
    END { exit(found ? 0 : 1) }
  ' "$pam_file" 2>/dev/null
}
