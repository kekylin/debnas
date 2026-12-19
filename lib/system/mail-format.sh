#!/bin/bash
# 功能：DebNAS 通知邮件统一格式（头部 / 标题 / 分节 / 字段 / 列表 / 页脚）
# 说明：供 mail-account、login-mail、sys-patches、auto-updates 等模块复用；
#       fail2ban 使用自身模板，只按同一文案规范生成。
# 依赖：mime.sh（RFC 2047 编码）
# 注意：本库会被登录通知的 PAM 生成脚本直接 source，因此不设置 set -euo pipefail。

# 防重复 source
if [[ "${_DEBNAS_MAIL_FORMAT_LOADED:-0}" == "1" ]]; then
  return 0 2>/dev/null || true
fi
_DEBNAS_MAIL_FORMAT_LOADED=1

# 加载同目录的 mime.sh；缺失时提供纯文本降级编码
_DEBNAS_MAIL_FORMAT_DIR=""
if [[ -n "${BASH_SOURCE[0]:-}" ]]; then
  _DEBNAS_MAIL_FORMAT_DIR="$(cd "${BASH_SOURCE[0]%/*}" 2>/dev/null && pwd)" || _DEBNAS_MAIL_FORMAT_DIR=""
fi
if [[ -n "$_DEBNAS_MAIL_FORMAT_DIR" && -r "${_DEBNAS_MAIL_FORMAT_DIR}/mime.sh" ]]; then
  # shellcheck source=lib/system/mime.sh
  source "${_DEBNAS_MAIL_FORMAT_DIR}/mime.sh"
fi
declare -F mime_encode_header &>/dev/null || mime_encode_header() { printf '%s' "${1-}"; }

# 输出邮件头：主题（RFC 2047）、收件人、MIME 头；不写显式 From
# 参数：$1 - 主题原文；$2 - 收件人
mail_header() {
  local subject="${1-}" to="${2-}"
  printf 'Subject: %s\n' "$(mime_encode_header "$subject")"
  printf 'To: %s\n' "$to"
  printf 'MIME-Version: 1.0\n'
  printf 'Content-Type: text/plain; charset=UTF-8\n'
  printf 'Content-Transfer-Encoding: 8bit\n\n'
}

# 输出事件型邮件标题（标题 + 空行）
# 参数：$1 - 标题
mail_title() {
  printf '%s\n\n' "${1-}"
}

# 输出分节标题
# 参数：$1 - 分节标题
mail_section() {
  printf '%s\n' "${1-}"
}

# 输出字段行
# 参数：$1 - 标签；$2 - 值
mail_field() {
  printf '%s：%s\n' "${1-}" "${2-}"
}

# 输出列表项
# 参数：$1 - 列表文本
mail_item() {
  printf -- '- %s\n' "${1-}"
}

# 输出一个空行
mail_blank() {
  printf '\n'
}

# 输出统一页脚（以空行开头）
mail_footer() {
  printf '\nDebNAS 项目主页\n'
  printf 'https://github.com/kekylin/debnas\n\n'
  printf '此邮件由系统自动生成，请勿直接回复。\n'
}

# 经 exim4/sendmail 提交邮件，正文从 stdin 读取
# 参数：$1 - 收件人；$2 - 主题原文
# 返回：0 提交成功；1 未找到邮件发送程序或提交失败
mail_send_t() {
  local to="${1-}" subject="${2-}" mailer="/usr/sbin/exim4"
  [[ -x "$mailer" ]] || mailer="/usr/sbin/sendmail"
  [[ -x "$mailer" ]] || return 1
  {
    mail_header "$subject" "$to"
    cat
  } | "$mailer" -oi -t
}
