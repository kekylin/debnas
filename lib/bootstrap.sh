#!/bin/bash
# bootstrap.sh — DebNAS 统一库加载入口
# 加载全部库文件（含 bootstrap-core.sh + 所有 system/ 库）
# 所有 bin/ 入口脚本和 modules/ 模块统一使用此文件

set -euo pipefail
IFS=$'\n\t'

# 防止重复加载（字符串比较：环境变量不可用于算术求值注入）
if [[ "${_DEBNAS_BOOTSTRAPPED:-0}" == "1" ]]; then
  return 0 2>/dev/null || true
fi

# 获取项目根目录
if [[ "${BASH_SOURCE[0]}" == */* ]]; then
  DEBNAS_ROOT="$(cd "${BASH_SOURCE[0]%/*}/.." && pwd)"
else
  DEBNAS_ROOT="$(cd .. && pwd)"
fi
export DEBNAS_ROOT
_DEBNAS_ROOT="$DEBNAS_ROOT"  # 向后兼容旧代码

# ==================== 加载核心 + 基础系统库 ====================
source "${_DEBNAS_ROOT}/lib/bootstrap-core.sh"

# ==================== 扩展 System layer ====================
source "${_DEBNAS_ROOT}/lib/system/args.sh"
source "${_DEBNAS_ROOT}/lib/system/state.sh"
source "${_DEBNAS_ROOT}/lib/system/cron.sh"
source "${_DEBNAS_ROOT}/lib/system/installer.sh"
source "${_DEBNAS_ROOT}/lib/system/uninstall.sh"
source "${_DEBNAS_ROOT}/lib/system/migration.sh"

# ==================== UI layer（cron 模式下跳过） ====================
if [[ "${DEBNAS_CRON_MODE:-0}" -eq 0 ]]; then
  source "${_DEBNAS_ROOT}/lib/ui/styles.sh"
  source "${_DEBNAS_ROOT}/lib/ui/layout.sh"
  source "${_DEBNAS_ROOT}/lib/ui/menu.sh"
  source "${_DEBNAS_ROOT}/lib/ui/dialog.sh"
  source "${_DEBNAS_ROOT}/lib/ui/cron-menu.sh"
fi

# ==================== Module Registry ====================
source "${_DEBNAS_ROOT}/lib/system/module-registry.sh"
source "${_DEBNAS_ROOT}/lib/system/module-probe.sh"

# ==================== 完成标记 ====================
_DEBNAS_BOOTSTRAPPED=1
