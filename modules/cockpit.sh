#!/bin/bash
# @module: cockpit
# @name: 安装 Cockpit 面板
# @category: 管理面板
# @depends: curl
# @depend_modules: sources
# @ready_service: cockpit.socket
# @version: 4.0.0
# @order: 30
# 功能：安装 Cockpit 核心组件（从 backports 获取最新版本）
# 说明：共享管理界面由 cockpit-45drives 模块安装（45Drives 官方插件）。

set -euo pipefail
IFS=$'\n\t'

# 加载公共模块
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${SCRIPT_DIR}/lib/bootstrap.sh"

# Cockpit 核心包清单（main 安装与只读探测共用）；cockpit-files 仅在有候选版本时安装（Debian 12 主仓/backports 均未提供）
COCKPIT_CORE_PACKAGES=(cockpit cockpit-files pcp python3-pcp tuned)

# cockpit.conf 中的 DebNAS 管理标记行（写入与只读探测共用）
COCKPIT_CONF_MARKER="# 由 DebNAS 管理：如需自定义请删除本行，DebNAS 将不再覆盖此文件"

# ==================== Cockpit 核心安装 ====================

# 软件包在当前 APT 源中是否有候选版本（只读：读本地 apt 缓存，不联网）
# 参数：$1 - 包名
# 返回：0 有候选版本，1 无（含包名未知）
_cockpit_pkg_has_candidate() {
	local line
	while IFS= read -r line; do
		if [[ "$line" =~ ^[[:space:]]*Candidate:[[:space:]]*([^[:space:]]+) ]]; then
			[[ "${BASH_REMATCH[1]}" != "(none)" ]]
			return
		fi
	done < <(LC_ALL=C apt-cache policy "$1" 2>/dev/null)
	return 1
}

# 本机要安装的核心包：COCKPIT_CORE_PACKAGES 去掉无候选版本且未安装的 cockpit-files（只读）
# 输出：每行一个包名
_cockpit_wanted_packages() {
	local pkg
	for pkg in "${COCKPIT_CORE_PACKAGES[@]}"; do
		if [[ "$pkg" == "cockpit-files" ]] && ! pkg_is_installed "$pkg" && ! _cockpit_pkg_has_candidate "$pkg"; then
			continue
		fi
		printf '%s\n' "$pkg"
	done
}

install_core_cockpit_packages() {
	log_info "安装 Cockpit 核心组件"

	local IFS=$' \n\t'
	local -a pkgs=()
	mapfile -t pkgs < <(_cockpit_wanted_packages)
	if [[ " ${pkgs[*]} " != *" cockpit-files "* ]]; then
		log_warning "当前软件源不提供网页文件管理组件（Debian 12 未提供），已跳过；如需网页文件管理可升级 Debian 13 或另装文件管理插件"
	fi

	# 软件源优先级已配置 ${codename}-backports 优先级 500，无需手动指定 -t
	if ! apt_install_packages "${pkgs[@]}"; then
		log_error "Cockpit 组件安装失败"
		return 1
	fi

	log_detail "Cockpit 核心已就绪"
}

# ==================== Cockpit 运行时配置 ====================

# 生成 cockpit.conf 内容：保留由 cockpit-ext 写入的 Origins，避免重跑本模块时丢失
# 参数：$1 - 当前文件内容（可为空）
# 输出：新文件内容（stdout）
_cockpit_conf_render() {
	local current_conf="${1:-}" marker="$COCKPIT_CONF_MARKER" proxy_headers="" preserved_origins=""

	# 信任 X-Forwarded-* 头只在 Cockpit 位于反向代理之后才安全；直连时客户端可伪造
	# 来源 IP/协议。默认不写；反代场景可在运行时设 DEBNAS_COCKPIT_BEHIND_PROXY=1
	if env_get_bool DEBNAS_COCKPIT_BEHIND_PROXY "${DEBNAS_DEFAULT_COCKPIT_BEHIND_PROXY:-0}"; then
		proxy_headers="ProtocolHeader = X-Forwarded-Proto
ForwardedForHeader = X-Forwarded-For
"
	fi

	# cockpit-ext 与本模块共用同一文件写入 Origins；重写本模块管理的文件时必须保留，
	# 否则启用外网访问后再跑本模块会把 Origins 清掉。
	if [[ -n "$current_conf" ]] && grep -qxF "$marker" <<< "$current_conf"; then
		preserved_origins=$(grep -E '^[[:space:]]*Origins[[:space:]]*=' <<< "$current_conf" | tr -d '\r' || true)
		[[ -n "$preserved_origins" ]] && preserved_origins="${preserved_origins}"$'\n'
	fi

	printf '%s\n' "${marker}
[Session]
IdleTimeout=15
Banner=/etc/cockpit/issue.cockpit

[WebService]
${proxy_headers}${preserved_origins}LoginTo = false
LoginTitle = DebNAS"
}

configure_cockpit_runtime_files() {
  local system_name="$1"
  local config_changed=0
  _COCKPIT_WRITE_FAILED=0

	# 旧版本写入的内容（用于识别可安全迁移的 DebNAS 生成文件）
	local legacy_conf="[Session]
IdleTimeout=15
Banner=/etc/cockpit/issue.cockpit

[WebService]
ProtocolHeader = X-Forwarded-Proto
ForwardedForHeader = X-Forwarded-For
LoginTo = false
LoginTitle = DebNAS"
	local marker="$COCKPIT_CONF_MARKER"
	local conf_path="/etc/cockpit/cockpit.conf"
	local current_conf=""
	[[ -f "$conf_path" && -r "$conf_path" ]] && current_conf=$(< "$conf_path")
	local cockpit_conf
	cockpit_conf=$(_cockpit_conf_render "$current_conf")

	# 仅在文件不存在、由 DebNAS 管理或为旧版生成内容时写入，避免冲掉用户自定义配置
	if [[ ! -f "$conf_path" ]] || [[ "$current_conf" == "$legacy_conf" ]] \
		|| grep -qxF "$marker" "$conf_path" 2>/dev/null; then
		local wrc=0
		write_file_if_changed "$conf_path" "$cockpit_conf" || wrc=$?
		if [[ "$wrc" -eq 0 ]]; then
			config_changed=1
		elif [[ "$wrc" -eq 2 ]]; then
			log_error "写入 ${conf_path} 失败"
			_COCKPIT_WRITE_FAILED=1
		fi
	else
		log_warning "${conf_path} 已被用户自定义，跳过覆盖（如需恢复默认请删除该文件后重新运行）"
	fi

	local motd_content="我们信任您已经从系统管理员那里了解了日常注意事项。
总结起来无外乎这三点：
1、尊重别人的隐私；
2、输入前要先考虑（后果和风险）；
3、权力越大，责任越大。"
	local wrc=0
	write_file_if_changed "/etc/motd" "$motd_content" || wrc=$?
	if [[ "$wrc" -eq 0 ]]; then
		config_changed=1
	elif [[ "$wrc" -eq 2 ]]; then
		log_error "写入 /etc/motd 失败"
		_COCKPIT_WRITE_FAILED=1
	fi

	local issue_content="基于${system_name}搭建 DebNAS"
	if feature_enabled wallpaper 2>/dev/null; then
		# 登录页壁纸启用时横幅由 wallpaper 模块独占，避免后运行的模块覆盖 Bing 标题
		log_detail "登录页壁纸已启用，跳过写入 /etc/cockpit/issue.cockpit"
	else
		wrc=0
		write_file_if_changed "/etc/cockpit/issue.cockpit" "$issue_content" || wrc=$?
		if [[ "$wrc" -eq 0 ]]; then
			config_changed=1
		elif [[ "$wrc" -eq 2 ]]; then
			log_error "写入 /etc/cockpit/issue.cockpit 失败"
			_COCKPIT_WRITE_FAILED=1
		fi
	fi

  # 不用命令替换返回：调用方需要读取同一 shell 里的写入失败/变更标志。
  _COCKPIT_CONFIG_CHANGED="$config_changed"
}

# NetworkManager 与 systemd-networkd 共存守卫由 lib/system/nm-guard.sh 提供（nm_guard_*），
# cockpit 与 cockpit-net 直接调用，不再跨模块取私有函数。

# ==================== 只读探测契约（docs/ARCHITECTURE.md §4.5） ====================

# 读取 Cockpit 监听端口：cockpit.socket drop-in 中最后一个非空 ListenStream=，默认 9090（只读）
_cockpit_listen_port() {
	local f line v port="9090"
	for f in /etc/systemd/system/cockpit.socket.d/*.conf; do
		[[ -r "$f" ]] || continue
		while IFS= read -r line; do
			[[ "$line" =~ ^[[:space:]]*ListenStream[[:space:]]*=[[:space:]]*([^[:space:]]*) ]] || continue
			v="${BASH_REMATCH[1]}"
			[[ -n "$v" ]] || continue
			v="${v##*:}"
			[[ "$v" =~ ^[0-9]+$ ]] && port="$v"
		done < "$f"
	done
	printf '%s' "$port"
}

# cockpit.conf 归属：debnas（带标记）| absent（不存在）| custom（用户自定义）| unreadable
_cockpit_conf_owner() {
	local conf="/etc/cockpit/cockpit.conf"
	if [[ ! -e "$conf" ]]; then
		echo "absent"
	elif [[ ! -r "$conf" ]]; then
		echo "unreadable"
	elif grep -qxF "$COCKPIT_CONF_MARKER" "$conf" 2>/dev/null; then
		echo "debnas"
	else
		echo "custom"
	fi
}

# 当前状态：一行 "状态码|说明"（只读、< 300ms、不联网）
module_status() {
	local port owner files_note conf_note
	if ! pkg_is_installed cockpit; then
		echo "absent|未安装 Cockpit"
		return 0
	fi
	port=$(_cockpit_listen_port)
	if ! systemctl is-active --quiet cockpit.socket 2>/dev/null; then
		echo "warn|已安装但 Cockpit 服务未激活（端口 ${port}）"
		return 0
	fi
	owner=$(_cockpit_conf_owner)
	local files_ok=1
	if pkg_is_installed cockpit-files; then
		files_note="网页文件管理组件已安装"
	elif _cockpit_pkg_has_candidate cockpit-files; then
		files_note="缺少网页文件管理组件"
		files_ok=0
	else
		files_note="软件源不提供网页文件管理组件"
	fi
	case "$owner" in
	debnas) conf_note="DebNAS 配置" ;;
	absent) conf_note="未写入 cockpit.conf" ;;
	custom) conf_note="cockpit.conf 无 DebNAS 标记（用户自定义或旧版生成）" ;;
	*) conf_note="cockpit.conf 不可读" ;;
	esac
	local nm_state
	nm_state=$(nm_guard_state)
	case "${nm_state%%|*}" in
	conflict | unwritten-conflict)
		echo "partial|运行中，端口 ${port}，网卡 ${nm_state#*|} 被 NetworkManager 与 systemd-networkd 同时管理（会多出一个 DHCP 地址），重新执行本模块可修复"
		return 0
		;;
	stale) conf_note+="，${NM_GUARD_CONF##*/} 已不适用（无 networkd 管理的网卡）" ;;
	esac
	if [[ $files_ok -eq 0 || "$owner" == "absent" ]]; then
		echo "partial|运行中，端口 ${port}，${files_note}，${conf_note}"
		return 0
	fi
	echo "running|运行中，端口 ${port}，${files_note}，${conf_note}"
}

# 预演：每行 "类型|目标|备注"（无副作用；与 main 的判断保持一致；已满足的不列）
module_plan() {
	local IFS=$' \n\t'
	local -a pkgs=() missing=()
	local pkg codename owner port
	codename=$(get_system_codename 2>/dev/null) || codename=""
	case "$codename" in
	bookworm | trixie) ;;
	*)
		echo "risk|系统版本|当前系统代号 ${codename:-未知} 不受支持，执行时会直接中止"
		return 0
		;;
	esac

	echo "write|/etc/apt/preferences.d/cockpit-backports.pref|Cockpit 相关组件优先从 ${codename}-backports 安装（优先级 500）；内容未变则跳过，变更时原子写入"
	echo "info|软件源|依赖 sources 模块启用 ${codename}-backports；未完成时运行前会提示先执行 sources"
	echo "info|更新软件包列表|执行时更新软件包列表使软件源优先级生效（需联网）"
	mapfile -t pkgs < <(_cockpit_wanted_packages)
	if [[ " ${pkgs[*]} " != *" cockpit-files "* ]]; then
		echo "info|网页文件管理组件|当前软件源无候选版本（Debian 12 未提供），执行时跳过；可升级 Debian 13 或另装文件管理插件"
	fi
	for pkg in "${pkgs[@]}"; do
		pkg_is_installed "$pkg" || missing+=("$pkg")
	done
	if [[ ${#missing[@]} -gt 0 ]]; then
		echo "pkg|${missing[*]}|使用 apt 安装（经软件源优先级取 ${codename}-backports 版本）"
	else
		echo "info|Cockpit 组件|已安装，跳过"
	fi

	owner=$(_cockpit_conf_owner)
	case "$owner" in
	absent) echo "write|/etc/cockpit/cockpit.conf|新建（带 DebNAS 管理标记：空闲 15 分钟超时、登录标题 DebNAS、禁止 LoginTo）" ;;
	debnas) echo "write|/etc/cockpit/cockpit.conf|DebNAS 管理文件：内容未变则跳过，变更时原子写入" ;;
	custom) echo "info|/etc/cockpit/cockpit.conf|无 DebNAS 标记：若为旧版 DebNAS 生成内容则迁移，否则视为用户自定义跳过" ;;
	*) echo "info|/etc/cockpit/cockpit.conf|当前用户不可读，执行时判断是否覆盖" ;;
	esac
	if env_get_bool DEBNAS_COCKPIT_BEHIND_PROXY "${DEBNAS_DEFAULT_COCKPIT_BEHIND_PROXY:-0}"; then
		echo "risk|cockpit.conf|DEBNAS_COCKPIT_BEHIND_PROXY=1：信任 X-Forwarded-* 头，仅在 Cockpit 位于反向代理之后才安全"
	fi
	nm_guard_plan
	echo "write|/etc/motd|登录提示语：内容未变则跳过，变更时原子写入"
	if feature_enabled wallpaper 2>/dev/null; then
		echo "info|/etc/cockpit/issue.cockpit|登录页壁纸已启用，横幅由 wallpaper 模块管理，不改写"
	else
		echo "write|/etc/cockpit/issue.cockpit|登录页横幅：内容未变则跳过，变更时原子写入"
	fi

	port=$(_cockpit_listen_port)
	if systemctl is-active --quiet cockpit 2>/dev/null; then
		echo "service|Cockpit 服务|配置有变化时重启，否则保持运行"
		echo "risk|Cockpit 会话|配置变化时重启 Cockpit 服务，已登录的网页会话需重新登录"
	else
		echo "service|Cockpit 服务|配置有变化时重启，否则启动（开机由 Cockpit 套接字按需激活）"
	fi
	echo "port|${port}/tcp|Cockpit 网页端口；本模块不改防火墙（由防火墙模块放行 Cockpit 服务）"
	return 0
}

# ==================== 主入口 ====================

main() {
	local system_name system_codename
	system_name=$(get_system_name)
	system_codename=$(get_system_codename)

	case "${system_codename}" in
	"bookworm"|"trixie")
		;;
	*)
		log_error "不支持的 Debian 版本：${system_codename}"
		log_error "仅支持 Debian 12（bookworm）和 Debian 13（trixie）"
		exit "${ERROR_UNSUPPORTED_OS}"
		;;
	esac

	# 软件源优先级：确保 cockpit 从 backports 安装最新版
	if ! configure_cockpit_pinning "${system_codename}"; then
		log_error "软件源优先级配置失败"
		exit "${ERROR_GENERAL}"
	fi
	if ! apply_pinning_config; then
		log_error "软件源优先级配置应用失败"
		exit "${ERROR_GENERAL}"
	fi

	# 网卡已由 systemd-networkd 管理时，先写好片段再装包：cockpit 带入的 NetworkManager 首次启动就不会接管这些网卡
	nm_guard_configure

	# 安装核心包
	install_core_cockpit_packages || exit "${ERROR_GENERAL}"

	# 装包后复核一次（NM 早已装好并接管了网卡的存量系统在上一步已处理，这里通常无事可做）
	nm_guard_configure

  # 运行时配置：在父 shell 直接调用，使写入失败/变更标志不会被命令替换子 shell 吞掉
  _COCKPIT_WRITE_FAILED=0
  _COCKPIT_CONFIG_CHANGED=0
  configure_cockpit_runtime_files "${system_name}"
  if [[ "${_COCKPIT_WRITE_FAILED:-0}" -eq 1 ]]; then
    log_error "Cockpit 运行时配置写入失败"
    exit "${ERROR_GENERAL}"
  fi

  if [[ "${_COCKPIT_CONFIG_CHANGED:-0}" -eq 1 ]]; then
		if ! service_ensure "cockpit" "restarted"; then
			log_error "Cockpit 服务重启失败"
			exit "${ERROR_GENERAL}"
		fi
	else
		if ! service_ensure "cockpit" "started"; then
			log_error "Cockpit 服务启动失败"
			exit "${ERROR_GENERAL}"
		fi
	fi
}

# 契约守卫：DEBNAS_MODULE_ACTION=status|plan 时只加载函数供只读探测，不执行 main（docs/ARCHITECTURE.md §4.5）
if [[ "${DEBNAS_MODULE_ACTION:-run}" == "run" ]]; then main "$@"; fi
