#!/bin/bash
# 功能：RFC 2047（MIME encoded-word）邮件头编码
# 说明：把 UTF-8 文本编码为 =?UTF-8?B?...?=，供各模块生成邮件 Subject 使用
# 依赖：base64（coreutils）
# 注意：本库会被登录通知的 PAM 生成脚本直接 source，因此不设置 set -euo pipefail
#       （该脚本刻意不使用 set -e，避免邮件发送失败导致登录流程退出）。

# 防重复 source（字符串比较，环境变量不可用于算术求值注入）
if [[ "${_DEBNAS_MIME_LOADED:-0}" == "1" ]]; then
  return 0
fi
_DEBNAS_MIME_LOADED=1

# mime_encode_header <text>
# 将 UTF-8 文本按每 10 个字符一段编码为 RFC 2047 encoded-word，返回编码后的头部值。
# 每段最多 10 个 UTF-8 字符（最多 40 字节，Base64 后 56 字符），加上
# "=?UTF-8?B?" 与 "?=" 共 12 字符，encoded-word 总长不超过 75 字符。
# 多段之间以 CRLF+空格折行（此处用 $'\n ' 表示，调用方 echo 输出即为标准续行）；
# 按字符切分，不会把多字节字符截断。
mime_encode_header() {
  local s="${1-}" out="" i=0 LC_ALL=C.UTF-8
  while (( i < ${#s} )); do
    out+="${out:+$'\n '}=?UTF-8?B?$(printf '%s' "${s:i:10}" | base64 -w0)?="
    i=$((i + 10))
  done
  printf '%s' "$out"
}

# mime_subject <prefix> <text>
# 输出邮件主题头：<prefix> + RFC 2047 编码后的 <text>。
# 例：mime_subject "Subject: " "更新通知" -> "Subject: =?UTF-8?B?...?="
mime_subject() {
  local prefix="${1-}" text="${2-}"
  printf '%s' "$prefix"
  mime_encode_header "$text"
}
