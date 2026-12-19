#!/bin/bash
# 功能：统一错误码定义模块
# shellcheck disable=SC2034  # 错误码由 modules/、bin/、lib/system/*.sh 在 source 后引用

set -euo pipefail
IFS=$'\n\t'

# 标准错误码定义
SUCCESS=0                    # 成功
ERROR_GENERAL=1             # 通用错误
ERROR_DEPENDENCY=2          # 依赖缺失
ERROR_PERMISSION=4          # 权限不足
ERROR_MODULE_NOT_FOUND=5    # 模块不存在
ERROR_UNSUPPORTED_OS=6      # 不支持的操作系统

# ==================== 行为默认值 ====================
# DebNAS 不读取任何运行时配置文件，行为由以下代码常量决定。
# 边缘场景可用同名环境变量临时覆盖（仅本次进程有效，不落盘、不持久化）。
DEBNAS_DEFAULT_REGION="${DEBNAS_DEFAULT_REGION:-cn}"                        # 下载来源优先顺序：cn=国内源优先，global=国际源优先
DEBNAS_DEFAULT_FILE_LOGGING="${DEBNAS_DEFAULT_FILE_LOGGING:-1}"             # 1=写 /var/log/debnas，0=不写文件日志
DEBNAS_DEFAULT_ADD_USER_TO_SUDO="${DEBNAS_DEFAULT_ADD_USER_TO_SUDO:-1}"     # 1=首个普通用户加入 sudo 组
DEBNAS_DEFAULT_ADD_USER_TO_DOCKER="${DEBNAS_DEFAULT_ADD_USER_TO_DOCKER:-1}" # 1=首个普通用户加入 docker 组
DEBNAS_DEFAULT_COCKPIT_BEHIND_PROXY="${DEBNAS_DEFAULT_COCKPIT_BEHIND_PROXY:-0}" # 1=信任 X-Forwarded-For/Proto（仅反代场景）
DEBNAS_DEFAULT_FAIL2BAN_GEOIP="${DEBNAS_DEFAULT_FAIL2BAN_GEOIP:-1}"         # 1=告警邮件通过 ipinfo.io 查询攻击者归属地
DEBNAS_DEFAULT_FAIL2BAN_IGNORE_LAN="${DEBNAS_DEFAULT_FAIL2BAN_IGNORE_LAN:-0}" # 1=本机直连私有网段加入 fail2ban 白名单
DEBNAS_DEFAULT_LOG_KEEP_DAYS="${DEBNAS_DEFAULT_LOG_KEEP_DAYS:-30}"          # 模块日志保留天数（按 mtime 清理）
DEBNAS_DEFAULT_REPORT_KEEP="${DEBNAS_DEFAULT_REPORT_KEEP:-12}"              # 每个周期（周/月/年）保留的报告份数
DEBNAS_DEFAULT_SUPPORT_KEEP="${DEBNAS_DEFAULT_SUPPORT_KEEP:-5}"             # 默认 support 目录保留的支持包份数
