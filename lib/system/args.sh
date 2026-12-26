#!/bin/bash
# 功能：全局环境默认值初始化
# 说明：debnas 是交互式脚本，启动后不再接受行为参数；行为由环境变量与代码默认值决定
# 依赖: 无（纯函数库，由 bootstrap.sh 加载）

set -euo pipefail
IFS=$'\n\t'

# ==================== 常量定义 ====================

# DebNAS 版本（日期版本号；用于首页/状态展示，不再提供 --version 参数）
readonly DEBNAS_VERSION="${DEBNAS_VERSION:-v1.0.3}"

# ==================== 公共接口 ====================

# 打印简短用法说明
# 参数：无
# 输出：单行用法格式
print_usage() {
	echo "用法: debnas <子命令> [子命令参数]"
}

# 初始化全局环境默认值并收集剩余参数
# 参数：$@ - 命令行参数列表
# 输出：设置全局环境变量，剩余参数通过 DEBNAS_REMAINING_ARGS_ARRAY 返回
# 返回：始终 0
#
# 说明：
#   debnas 不提供 --yes / --cron / --dry-run / --help / --version 等全局参数；
#   非交互场景使用环境变量（DEBNAS_FORCE_YES / DEBNAS_CRON_MODE / DEBNAS_REGION 等）。
parse_global_args() {
	export DEBNAS_FORCE_YES="${DEBNAS_FORCE_YES:-0}"
	local _debnas_origin="${_DEBNAS_REGION_ORIGIN:-}"
	if [[ -n "${DEBNAS_REGION:-}" ]]; then
		local _debnas_region="$DEBNAS_REGION"
		case "$_debnas_region" in
			cn|global) ;;
			*)
				_debnas_region="${DEBNAS_DEFAULT_REGION:-cn}"
				_debnas_origin="default"
				;;
		esac
		export DEBNAS_REGION="$_debnas_region"
		[[ -n "$_debnas_origin" ]] || _debnas_origin="env"
	elif declare -F resolve_release_context &>/dev/null; then
		# 未显式指定时读取安装时写入 RELEASE 的来源（env > RELEASE.region > 默认值）
		resolve_release_context
		export DEBNAS_REGION="$_DEBNAS_RESOLVED_REGION"
		if [[ -z "$_debnas_origin" ]]; then
			if [[ "${_DEBNAS_REGION_DEFAULTED:-0}" -eq 1 ]]; then
				_debnas_origin="default"
			else
				_debnas_origin="release"
			fi
		fi
	else
		export DEBNAS_REGION="${DEBNAS_DEFAULT_REGION:-cn}"
		[[ -n "$_debnas_origin" ]] || _debnas_origin="default"
	fi
	# 记录来源，供 debnas region / 菜单区分“环境变量覆盖”与“持久值”
	export _DEBNAS_REGION_ORIGIN="$_debnas_origin"
	export DEBNAS_FILE_LOGGING="${DEBNAS_FILE_LOGGING:-${DEBNAS_DEFAULT_FILE_LOGGING:-1}}"
	export DEBNAS_CRON_MODE="${DEBNAS_CRON_MODE:-0}"

	# 将参数原样存入全局数组（避免 eval 反序列化，安全传递含空格/特殊字符的参数）
	# shellcheck disable=SC2034  # 被 bin/debnas、bin/module-runner.sh 读取
	DEBNAS_REMAINING_ARGS_ARRAY=("$@")
	return 0
}
