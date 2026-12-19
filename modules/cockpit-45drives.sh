#!/bin/bash
# @module: cockpit-45drives
# @name: 安装 45Drives 官方插件
# @category: 管理面板
# @depends: curl
# @depend_modules: cockpit
# @version: 2.0.0
# @order: 31
# 功能：安装 45Drives Cockpit 官方插件（文件共享、身份管理）
# 说明：Debian 12/13 均通过 45Drives 官方仓库安装；这是 DebNAS 唯一的共享管理界面

set -euo pipefail
IFS=$'\n\t'

# 加载公共模块
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${SCRIPT_DIR}/lib/bootstrap.sh"

# ==================== 通过官方仓库安装 ====================

# 可覆盖路径（测试时可注入临时目录）
FD45_KEYRING_FILE="${FD45_KEYRING_FILE:-/usr/share/keyrings/45drives-archive-keyring.gpg}"
FD45_SOURCES_DIR="${FD45_SOURCES_DIR:-/etc/apt/sources.list.d}"

# 仓库参数取自官方 https://repo.45drives.com/setup（2026-11-09 只读核对，未执行）：
#   公钥  https://repo.45drives.com/key/gpg.asc，dearmor 后存 /usr/share/keyrings/45drives-archive-keyring.gpg
#   源    https://repo.45drives.com/repofiles/debian/45drives-enterprise-<codename>.list，bookworm/trixie 均为：
#         deb [arch=amd64 signed-by=…] https://repo.45drives.com/enterprise/debian <codename> main
# 本模块不再下载/执行该脚本，而是按上述参数自行写源；公钥必须匹配下方固定指纹。
# 仓库地址/公钥地址可由环境变量 DEBNAS_REPO_45DRIVES_URL / DEBNAS_REPO_45DRIVES_KEY_URL 临时覆盖为
# 可访问的代理/自建地址；45Drives 未提供官方镜像站。指纹校验不变，apt 仍用钉死的 keyring 校验
# Release 签名，覆盖地址无法篡改软件包。
FD45_DEFAULT_KEY_URL="https://repo.45drives.com/key/gpg.asc"
FD45_DEFAULT_REPO_URL="https://repo.45drives.com/enterprise/debian"

# 45Drives 仓库签名主密钥指纹（FourFiveDrives Repo <repo@45drives.com>，rsa4096，2021-06-29 创建）
# 来源：首次获取固定（TOFU）。官方未在网页公布指纹；2026-11-09 从 repo.45drives.com 获取，
# 与 keyserver.ubuntu.com 上同指纹公钥一致，且该密钥能验证 bookworm/trixie 的 InRelease 签名。
FD45_GPG_FINGERPRINT="3FBD7E034E80BAF63D5AA9BB9889DBBC731C472B"

# 配置 45Drives APT 源（不执行任何远程脚本）
# 参数：$1 - 系统代号（bookworm/trixie）
configure_45drives_repo() {
	local codename="$1"
	local repo_url key_url legacy content rc=0 ts legacy_copy
	log_info "配置 45Drives 软件源"

	repo_url=$(resolve_url_override DEBNAS_REPO_45DRIVES_URL "$FD45_DEFAULT_REPO_URL") || return 1
	key_url=$(resolve_url_override DEBNAS_REPO_45DRIVES_KEY_URL "$FD45_DEFAULT_KEY_URL") || return 1

	# 官方提供 ASCII armored 公钥，dearmor 为二进制 keyring（与官方脚本相同格式）；覆盖地址若已是二进制则原样使用
	command -v gpg &>/dev/null || apt_install_packages gnupg || {
		log_error "GnuPG 安装失败，无法校验 45Drives 公钥"
		return 1
	}
	if ! keyring_install_verified "$key_url" "$FD45_GPG_FINGERPRINT" "$FD45_KEYRING_FILE" --dearmor --label 45Drives; then
		return 1
	fi

	# 官方脚本写入的 .list（及更早的 45drives.list）与本模块的 .sources 重复，
	# 改名为同目录 .bak 停用（APT 忽略该后缀），避免重复源告警
	for legacy in "${FD45_SOURCES_DIR}/45drives-enterprise-${codename}.list" "${FD45_SOURCES_DIR}/45drives.list"; do
		if [[ -f "$legacy" ]]; then
			ts=$(printf '%(%Y%m%d%H%M%S)T' -1)
			legacy_copy="${legacy}.${ts}.bak"
			if mv -f -- "$legacy" "$legacy_copy" 2>/dev/null; then
				log_detail "旧 45Drives 软件源已停用：${legacy_copy}（APT 忽略该后缀）"
			else
				log_warning "旧 45Drives 软件源无法停用，保留原文件：${legacy}"
			fi
		fi
	done

	# DEB822 格式，幂等写入（与官方 .list 等价：仅 amd64，suite=系统代号，component=main）
	content="Types: deb
URIs: ${repo_url}
Suites: ${codename}
Components: main
Architectures: amd64
Signed-By: ${FD45_KEYRING_FILE}"
	write_file_if_changed "${FD45_SOURCES_DIR}/45drives.sources" "$content" "644" || rc=$?
	if [[ $rc -eq 2 ]]; then
		log_error "45Drives 软件源写入失败"
		return 1
	fi
}

install_45drives_components_repo() {
	log_info "安装 45Drives 组件"
	if ! apt_install_packages cockpit-file-sharing cockpit-identities; then
		log_error "45Drives Cockpit 组件安装失败"
		return 1
	fi
}

# ==================== 只读探测契约（docs/ARCHITECTURE.md §4.5） ====================

# 当前状态：一行 "状态码|说明"（只读、< 300ms、不联网）
module_status() {
	local IFS=$' \n\t'
	local fs=0 ids=0 src=0 key=0
	local -a lacks=()
	pkg_is_installed cockpit-file-sharing && fs=1
	pkg_is_installed cockpit-identities && ids=1
	[[ -f "${FD45_SOURCES_DIR}/45drives.sources" ]] && src=1
	[[ -f "$FD45_KEYRING_FILE" ]] && key=1

	if [[ $fs -eq 0 && $ids -eq 0 ]]; then
		echo "absent|未安装 45Drives 官方插件"
		return 0
	fi
	[[ $fs -eq 1 ]] || lacks+=("网页文件共享组件")
	[[ $ids -eq 1 ]] || lacks+=("身份管理组件")
	[[ $src -eq 1 ]] || lacks+=("45Drives 软件源")
	[[ $key -eq 1 ]] || lacks+=("签名密钥")
	if [[ ${#lacks[@]} -gt 0 ]]; then
		echo "partial|45Drives 插件部分就绪，缺少 ${lacks[*]}"
		return 0
	fi
	echo "applied|网页文件共享与身份管理插件已安装，45Drives 软件源与签名密钥已就绪"
}

# 预演：每行 "类型|目标|备注"（无副作用；不联网；与 main 的判断保持一致；已满足的不列）
module_plan() {
	local IFS=$' \n\t'
	local codename repo_url key_url legacy
	local -a missing=() pkg
	codename=$(get_system_codename 2>/dev/null) || codename=""
	case "$codename" in
	bookworm | trixie) ;;
	*)
		echo "risk|系统版本|当前系统代号 ${codename:-未知} 不受支持，执行时会直接中止"
		return 0
		;;
	esac

	command -v gpg &>/dev/null || echo "pkg|gnupg|使用 apt 安装（用于校验 45Drives 公钥指纹）"
	repo_url=$(resolve_url_override DEBNAS_REPO_45DRIVES_URL "$FD45_DEFAULT_REPO_URL" 2>/dev/null) \
		|| { repo_url="$FD45_DEFAULT_REPO_URL"; echo "risk|DEBNAS_REPO_45DRIVES_URL|环境变量不是合法的 http(s) 地址，执行时会中止"; }
	key_url=$(resolve_url_override DEBNAS_REPO_45DRIVES_KEY_URL "$FD45_DEFAULT_KEY_URL" 2>/dev/null) \
		|| { key_url="$FD45_DEFAULT_KEY_URL"; echo "risk|DEBNAS_REPO_45DRIVES_KEY_URL|环境变量不是合法的 http(s) 地址，执行时会中止"; }
	echo "info|45Drives 公钥|执行时从 ${key_url} 下载（需联网）"
	echo "write|${FD45_KEYRING_FILE}|公钥指纹校验通过后原子替换；内容相同跳过"
	echo "risk|45Drives 公钥|指纹 ${FD45_GPG_FINGERPRINT} 为首次获取时固定，官方未公布指纹"
	for legacy in "${FD45_SOURCES_DIR}/45drives-enterprise-${codename}.list" "${FD45_SOURCES_DIR}/45drives.list"; do
		[[ -f "$legacy" ]] && echo "write|${legacy}|旧格式软件源改名为同目录 .bak 停用"
	done
	echo "write|${FD45_SOURCES_DIR}/45drives.sources|新格式软件源 ${repo_url} ${codename} main（amd64）；内容未变则跳过，变更时原子写入"

	for pkg in cockpit-file-sharing cockpit-identities; do
		pkg_is_installed "$pkg" || missing+=("$pkg")
	done
	if [[ ${#missing[@]} -gt 0 ]]; then
		echo "pkg|${missing[*]}|更新软件包列表后从 45Drives 第三方软件源安装（依赖由 apt 解析）"
	else
		echo "info|45Drives 插件|已安装，跳过"
	fi
	echo "info|端口|不新增端口与服务（共享服务端口由 Samba/NFS 决定，界面经 Cockpit 访问）"
	return 0
}

# ==================== 主入口 ====================

main() {
	local system_codename
	system_codename=$(get_system_codename)

	log_detail "系统版本：${system_codename}"

	case "${system_codename}" in
	"bookworm"|"trixie")
		log_detail "Debian ${system_codename}：使用 45Drives 软件源"
		configure_45drives_repo "${system_codename}" || exit "${ERROR_DEPENDENCY}"
		install_45drives_components_repo || exit "${ERROR_GENERAL}"
		;;
	*)
		log_error "不支持的 Debian 版本：${system_codename}"
		log_error "仅支持 Debian 12（bookworm）和 Debian 13（trixie）"
		exit "${ERROR_UNSUPPORTED_OS}"
		;;
	esac
}

# 契约守卫：DEBNAS_MODULE_ACTION=status|plan 时只加载函数供只读探测，不执行 main（docs/ARCHITECTURE.md §4.5）
if [[ "${DEBNAS_MODULE_ACTION:-run}" == "run" ]]; then main "$@"; fi
