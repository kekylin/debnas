#!/usr/bin/env bash
# install.sh — DebNAS 自包含引导脚本
# 无需 git，仅需 wget、sha256sum、tar、gzip（Debian 最小化安装自带）
#
# 用法:
#   # 稳定版（默认：国内来源 cn + Gitee 下载通道）
#   bash <(wget -qO- https://gitee.com/kekylin/debnas/raw/main/install.sh)
#
#   # 国际来源
#   bash <(wget -qO- https://gitee.com/kekylin/debnas/raw/main/install.sh) global
#
#   # Gitee 不可达：从 GitHub 取安装器，但来源仍为 cn，本次下载也走 GitHub
#   bash <(wget -qO- https://github.com/kekylin/debnas/raw/main/install.sh) cn@github
#
#   # 固定版本 / 分支
#   bash <(wget -qO- https://gitee.com/kekylin/debnas/raw/main/install.sh) v1.0.0
#   bash <(wget -qO- https://gitee.com/kekylin/debnas/raw/main/install.sh) dev
#
#   # 卸载
#   bash install.sh --uninstall
#
# 来源（cn/global）写入 RELEASE 并长期生效；@ 后的下载通道只影响本次安装。
#
# 完整性校验（默认）:
#   下载发布产物 debnas-<tag>.tar.gz + SHA256SUMS，
#   用 SHA256SUMS 校验 tar 包；失败即中止并删除下载物。
#   信任边界：脚本与发布产物均经 HTTPS 从代码托管平台获取；T0 模式依赖
#   GitHub/Gitee 账号与 Release 附件安全，不做 GPG 签名校验。

set -euo pipefail
IFS=$'\n\t'

# ==================== 常量 ====================

readonly DEBNAS_INSTALL_DIR="/opt/debnas"
readonly DEBNAS_BIN="/usr/local/bin/debnas"
readonly DEBNAS_CONF_DIR="/etc/debnas"
readonly DEBNAS_LOG_DIR="/var/log/debnas"
readonly DEBNAS_LIB_DIR="/var/lib/debnas"
readonly DEBNAS_STATE_DIR="${DEBNAS_LIB_DIR}/state"

# ⚠️ 以下 URL 与 lib/system/installer.sh 中的定义必须保持同步
# 发布产物（GitHub Release / Gitee Release 附件）：<base>/<tag>/<file>
# Gitee 的 Release 附件下载路径为推测格式，首次发布时需核实，不一致须两处同步修改
readonly RELEASE_GLOBAL_BASE="https://github.com/kekylin/debnas/releases/download"
readonly RELEASE_CN_BASE="https://gitee.com/kekylin/debnas/releases/download"
# 分支归档（仅 --branch 调试安装使用，内容不做任何校验）
readonly BRANCH_GLOBAL_BASE="https://github.com/kekylin/debnas/archive/refs/heads"
readonly BRANCH_CN_BASE="https://gitee.com/kekylin/debnas/repository/archive"
# 发布通道：
#   latest = main 分支脚本：省略版本时从发布平台（GitHub/Gitee Release）解析最新正式版，
#            平台不可用时回退使用下方内置的 DEBNAS_RELEASE_TAG（预发布不会成为最新版）
#   pinned = 发布附件 install.sh（发布构建时生成），固定安装内置的 DEBNAS_RELEASE_TAG
readonly DEBNAS_RELEASE_CHANNEL="latest"
# 最近一次正式版号：tools/release.sh --bump 在正式版发布提交中更新，latest 通道作为平台不可用时的兜底，
# pinned 安装器作为锁定版本；勿手改
readonly DEBNAS_RELEASE_TAG="v1.0.3"

# ==================== 输出函数 ====================

_msg() { printf "[%s] %s\n" "$1" "$2" >&2; }
_info()    { _msg "INFO" "$1"; }
_success() { _msg "DONE" "$1"; }
_warn()    { _msg "WARN" "$1"; }
_fail()    { _msg "ERROR" "$1"; }
_action()  { _msg "INFO" "$1"; }

# ==================== 参数解析 ====================

# 来源（region）：cn = 国内优先，global = 国际优先；写入 RELEASE，长期生效
REGION="cn"
# 本次下载通道：gitee | github；为空时跟随 REGION
TRANSPORT=""
UNINSTALL_MODE=0
INSTALL_TAG=""
INSTALL_BRANCH=""
INSTALL_REF=""
INSTALL_CHANNEL=""
INSTALLED_VIA=""
PROFILE_SET=0
TRANSPORT_SET=0
# download_repo 写入的临时目录（不能靠 $(download_repo) 捕获，否则其中设置的 INSTALL_TAG 会丢在子 shell）
_DOWNLOAD_TMPDIR=""

# 发布 tag / 分支名校验（实现见下方 DEBNAS-RELEASE-VERIFY 区块）
is_valid_tag() {
  release_valid_tag "$@"
}

is_valid_branch() {
  release_valid_branch "$@"
}

# 设置来源（cn/global）；gitee/github 作为别名；重复指定不同值时报错
_set_profile() {
  local new_region
  case "${1:-}" in
    cn|gitee) new_region="cn" ;;
    global|github) new_region="global" ;;
    *)
      _fail "来源无效: '${1:-}'（仅支持 cn 或 global）"
      exit 1
      ;;
  esac
  if [[ "${PROFILE_SET:-0}" -eq 1 && "$REGION" != "$new_region" ]]; then
    _fail "来源重复指定：${REGION} / ${new_region}"
    exit 1
  fi
  REGION="$new_region"
  PROFILE_SET=1
}

# 设置本次下载通道（只影响 DebNAS 自身下载，不改 RELEASE 的来源）
_set_transport() {
  case "${1:-}" in
    gitee|github) ;;
    *)
      _fail "下载通道无效: '${1:-}'（仅支持 gitee 或 github）"
      exit 1
      ;;
  esac
  if [[ "${TRANSPORT_SET:-0}" -eq 1 && "$TRANSPORT" != "$1" ]]; then
    _fail "下载通道重复指定：${TRANSPORT} / ${1}"
    exit 1
  fi
  TRANSPORT="$1"
  TRANSPORT_SET=1
}

_is_profile_token() {
  case "${1:-}" in
    cn|global|gitee|github) return 0 ;;
    *) return 1 ;;
  esac
}

# 解析 profile@transport 形式（如 cn@github）
_split_profile_transport() {
  local token="$1" profile transport
  if [[ "$token" != *"@"* ]]; then
    _fail "来源写法无效: '${token}'（应为 cn 或 cn@github）"
    exit 1
  fi
  profile="${token%%@*}"
  transport="${token#*@}"
  if [[ -z "$profile" || -z "$transport" || "$profile" == *"@"* ]]; then
    _fail "来源写法无效: '${token}'（应为 cn 或 cn@github）"
    exit 1
  fi
  _set_profile "$profile"
  _set_transport "$transport"
}

# 版本/分支只能指定一次（位置参数、--ref、--tag、--branch 互斥）
_ensure_no_ref() {
  if [[ -n "$INSTALL_TAG" || -n "$INSTALL_BRANCH" || -n "$INSTALL_REF" ]]; then
    _fail "版本/分支只能指定一次"
    exit 1
  fi
}

# pinned 安装器（raw/<tag>/install.sh）锁定自身版本，不接受其他 ref
_check_pinned_tag() {
  if [[ "$DEBNAS_RELEASE_CHANNEL" == "pinned" && "$1" != "$DEBNAS_RELEASE_TAG" ]]; then
    _fail "该安装器锁定 ${DEBNAS_RELEASE_TAG}，不能安装 ${1}；请从 main 分支获取 install.sh"
    exit 1
  fi
}

_check_pinned_branch() {
  if [[ "$DEBNAS_RELEASE_CHANNEL" == "pinned" ]]; then
    _fail "该安装器锁定 ${DEBNAS_RELEASE_TAG}，不能安装分支；请从 main 分支获取 install.sh"
    exit 1
  fi
}

# 把 INSTALL_REF / --tag / --branch 解析为 tag、分支或稳定通道
_resolve_ref() {
  if [[ -n "$INSTALL_TAG" ]]; then
    _check_pinned_tag "$INSTALL_TAG"
    INSTALL_CHANNEL="pinned"
    return 0
  fi
  if [[ -n "$INSTALL_BRANCH" ]]; then
    _check_pinned_branch
    INSTALL_CHANNEL="branch"
    return 0
  fi

  local ref="${INSTALL_REF:-}"
  if [[ -z "$ref" ]]; then
    if [[ "$DEBNAS_RELEASE_CHANNEL" == "pinned" ]]; then
      INSTALL_TAG="$DEBNAS_RELEASE_TAG"
      INSTALL_CHANNEL="pinned"
    else
      INSTALL_CHANNEL="stable"
    fi
    return 0
  fi

  case "$ref" in
    cn|global|gitee|github)
      _fail "来源应写在第一个参数：bash install.sh ${ref} [版本/分支]"
      exit 1
      ;;
    stable|latest)
      if [[ "$DEBNAS_RELEASE_CHANNEL" == "pinned" ]]; then
        _fail "该安装器锁定 ${DEBNAS_RELEASE_TAG}，不能安装稳定版；请从 main 分支获取 install.sh"
        exit 1
      fi
      INSTALL_CHANNEL="stable"
      return 0
      ;;
    main)
      _fail "稳定版请省略 ref；main 分支源码请用 branch:main"
      exit 1
      ;;
    tag:*)
      local tag="${ref#tag:}"
      if ! is_valid_tag "$tag"; then
        _fail "非法的版本号: '${tag}'"
        exit 1
      fi
      _check_pinned_tag "$tag"
      INSTALL_TAG="$tag"
      INSTALL_CHANNEL="pinned"
      return 0
      ;;
    branch:*)
      local branch="${ref#branch:}"
      if ! is_valid_branch "$branch"; then
        _fail "非法的分支名: '${branch}'"
        exit 1
      fi
      _check_pinned_branch
      INSTALL_BRANCH="$branch"
      INSTALL_CHANNEL="branch"
      return 0
      ;;
  esac

  # tag 优先于同名分支（与 git 的 ref 语义一致）
  if [[ "$ref" =~ ^v[0-9] ]] && is_valid_tag "$ref"; then
    _check_pinned_tag "$ref"
    INSTALL_TAG="$ref"
    INSTALL_CHANNEL="pinned"
    return 0
  fi
  if is_valid_branch "$ref"; then
    _check_pinned_branch
    INSTALL_BRANCH="$ref"
    INSTALL_CHANNEL="branch"
    return 0
  fi
  _fail "无效的版本或分支: '${ref}'"
  print_usage
  exit 1
}

parse_args() {
  local -a positionals=()
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --source|--profile)
        [[ $# -ge 2 ]] || { _fail "$1 需要参数 (cn 或 global)"; exit 1; }
        _set_profile "$2"
        shift 2
        ;;
      --transport)
        [[ $# -ge 2 ]] || { _fail "--transport 需要参数 (gitee 或 github)"; exit 1; }
        _set_transport "$2"
        shift 2
        ;;
      --ref)
        [[ $# -ge 2 ]] || { _fail "--ref 需要参数"; exit 1; }
        _ensure_no_ref
        INSTALL_REF="$2"
        shift 2
        ;;
      --tag)
        [[ $# -ge 2 ]] && is_valid_tag "$2" || { _fail "--tag 需要一个合法的发布版本号（如 v1.0.0）"; exit 1; }
        _ensure_no_ref
        INSTALL_TAG="$2"
        shift 2
        ;;
      --branch)
        [[ $# -ge 2 ]] && is_valid_branch "$2" || { _fail "--branch 需要一个合法的分支名（如 dev）"; exit 1; }
        _ensure_no_ref
        INSTALL_BRANCH="$2"
        shift 2
        ;;
      --uninstall)
        UNINSTALL_MODE=1
        shift
        ;;
      --yes|-y)
        # 兼容保留：覆盖更新已默认执行，不再询问
        shift
        ;;
      --)
        shift
        while [[ $# -gt 0 ]]; do positionals+=("$1"); shift; done
        ;;
      -*)
        _fail "未知参数: $1"
        print_usage
        exit 1
        ;;
      *)
        positionals+=("$1")
        shift
        ;;
    esac
  done

  if [[ ${#positionals[@]} -gt 2 ]]; then
    _fail "参数过多: ${positionals[*]}"
    print_usage
    exit 1
  fi

  if [[ ${#positionals[@]} -ge 1 ]]; then
    local first="${positionals[0]}"
    if [[ "$first" == *"@"* ]]; then
      _split_profile_transport "$first"
      if [[ ${#positionals[@]} -ge 2 ]]; then
        _ensure_no_ref
        INSTALL_REF="${positionals[1]}"
      fi
    elif _is_profile_token "$first"; then
      _set_profile "$first"
      if [[ ${#positionals[@]} -ge 2 ]]; then
        _ensure_no_ref
        INSTALL_REF="${positionals[1]}"
      fi
    else
      _ensure_no_ref
      INSTALL_REF="$first"
      if [[ ${#positionals[@]} -ge 2 ]]; then
        _fail "多余参数: ${positionals[1]}"
        print_usage
        exit 1
      fi
    fi
  fi

  if [[ -n "$INSTALL_TAG" && -n "$INSTALL_BRANCH" ]]; then
    _fail "--tag 与 --branch 不能同时使用"
    exit 1
  fi
  if [[ -n "$INSTALL_REF" && ( -n "$INSTALL_TAG" || -n "$INSTALL_BRANCH" ) ]]; then
    _fail "ref 与 --tag/--branch 不能同时使用"
    exit 1
  fi

  # 下载通道默认跟随来源：cn → gitee，global → github
  if [[ -z "$TRANSPORT" ]]; then
    if [[ "$REGION" == "cn" ]]; then TRANSPORT="gitee"; else TRANSPORT="github"; fi
  fi
  INSTALLED_VIA="$TRANSPORT"

  _resolve_ref
}

print_usage() {
  echo "用法: bash install.sh [来源] [版本/分支] [--yes]"
  echo "  来源:      cn（默认，国内优先） | global（国际优先） | cn@github（本次改走 GitHub）"
  echo "  版本/分支:  省略=最新稳定版 | v1.0.0 | dev | branch:<名>"
  echo "  示例:      bash install.sh cn@github v1.0.0"
  echo "             bash install.sh --uninstall"
}

# ==================== 卸载流程 ====================

# 最小清理：仅在已安装的 DebNAS 菜单不可用时使用
# 说明：本脚本不加载 lib，无法生成变更记录；能加载 lib 时应走菜单卸载
uninstall_minimal_cleanup() {
  _warn "未找到可用的 DebNAS 菜单，执行最小清理"
  _warn "本次不会生成变更记录；系统配置与软件包不会被修改"

  deploy_lock || exit 1

  local uninstall_failed=0 dir rc=0 raw="" filtered="" grep_rc=0 ts=""
  printf -v ts '%(%Y%m%d-%H%M%S)T' -1

  if [[ -f "$DEBNAS_BIN" ]]; then
    if rm -f "$DEBNAS_BIN"; then
      _info "已移除全局命令：${DEBNAS_BIN}"
    else
      _warn "未能移除全局命令：${DEBNAS_BIN}"
      uninstall_failed=1
    fi
  fi

  # 卸载前保留文件清单副本，供用户手动查看（日志目录由用户自行删除）
  if [[ -f "${DEBNAS_LIB_DIR}/manifest" ]]; then
    mkdir -p -- "$DEBNAS_LOG_DIR" 2>/dev/null || true
    cp -p "${DEBNAS_LIB_DIR}/manifest" "${DEBNAS_LOG_DIR}/uninstall-manifest-${ts}.txt" 2>/dev/null || true
    chmod 640 -- "${DEBNAS_LOG_DIR}/uninstall-manifest-${ts}.txt" 2>/dev/null || true
  fi

  # 日志目录不在卸载范围内：日志与卸载记录保留，由用户手动删除
  for dir in "$DEBNAS_INSTALL_DIR" "$DEBNAS_CONF_DIR" "$DEBNAS_LIB_DIR" \
    /usr/local/libexec/debnas /run/debnas /tmp/debnas; do
    [[ -e "$dir" || -L "$dir" ]] || continue
    if [[ -L "$dir" ]]; then
      _warn "跳过符号链接：${dir}"
      uninstall_failed=1
      continue
    fi
    if rm -rf "$dir"; then
      _info "已移除目录：${dir}"
    else
      _warn "未能移除目录：${dir}"
      uninstall_failed=1
    fi
  done
  rm -rf "${DEBNAS_INSTALL_DIR%/*}/.${DEBNAS_INSTALL_DIR##*/}.old" \
    "${DEBNAS_INSTALL_DIR%/*}/.${DEBNAS_INSTALL_DIR##*/}.new" 2>/dev/null || true

  # 只删除 DebNAS 标记的定时任务；不把 crontab -r 作为失败兜底
  raw=$(crontab -l 2>&1) || rc=$?
  if [[ "$rc" -eq 0 ]]; then
    if [[ "$raw" == *"DEBNAS-CRON"* ]]; then
      filtered=$(printf '%s\n' "$raw" | grep -v "DEBNAS-CRON") || grep_rc=$?
      if [[ "$grep_rc" -eq 0 ]]; then
        if [[ -z "$filtered" ]]; then
          crontab -r 2>/dev/null || uninstall_failed=1
        else
          printf '%s\n' "$filtered" | crontab - 2>/dev/null || uninstall_failed=1
        fi
      elif [[ "$grep_rc" -eq 1 ]]; then
        crontab -r 2>/dev/null || uninstall_failed=1
      else
        _warn "读取/过滤 crontab 失败，未修改定时任务"
        uninstall_failed=1
      fi
      if [[ "$uninstall_failed" -eq 0 ]]; then
        _info "已移除 DebNAS 定时任务"
      fi
    fi
  elif [[ "$raw" != *"no crontab"* ]]; then
    _warn "读取 crontab 失败：${raw}"
    uninstall_failed=1
  fi

  # 登录通知：只删除 DebNAS 写入的行（新旧路径均覆盖）；修改前留一份副本
  local pam_file="/etc/pam.d/common-session"
  if [[ -f "$pam_file" ]] && grep -Eq 'pam_exec\.so.*(/usr/local/libexec/debnas|/etc/pam\.d)/login-notify\.sh' "$pam_file"; then
    if mkdir -p -- "$DEBNAS_LOG_DIR" 2>/dev/null; then
      cp -p "$pam_file" "${DEBNAS_LOG_DIR}/uninstall-pam-common-session-${ts}.txt" 2>/dev/null || true
      chmod 640 -- "${DEBNAS_LOG_DIR}/uninstall-pam-common-session-${ts}.txt" 2>/dev/null || true
    fi
    if sed -i -E '\#pam_exec\.so.*(/usr/local/libexec/debnas|/etc/pam\.d)/login-notify\.sh#d' "$pam_file"; then
      _info "已移除登录通知配置"
    else
      _warn "未能移除登录通知配置：${pam_file}"
      uninstall_failed=1
    fi
  fi
  rm -f /etc/pam.d/login-notify.sh 2>/dev/null || true
  if [[ -L /etc/exim4/notify_email ]]; then
    rm -f /etc/exim4/notify_email 2>/dev/null || uninstall_failed=1
  fi

  if [[ "$uninstall_failed" -ne 0 ]]; then
    _warn "部分文件未能移除，请手动检查"
    exit 1
  fi
  _success "卸载完成"
  _info "系统配置与软件包均未改动"
}

# 卸载入口：优先转交已安装的菜单卸载页，菜单不可用时执行最小清理
do_uninstall() {
  _warn "卸载只移除 DebNAS 自身；系统配置与软件包将保留"

  if [[ ! -t 0 ]]; then
    _fail "卸载需要在交互菜单中执行：请运行 debnas 后选择 关于项目 → 卸载 DebNAS"
    exit 1
  fi

  if [[ -f "${DEBNAS_INSTALL_DIR}/bin/menu.sh" && -f "${DEBNAS_INSTALL_DIR}/lib/system/uninstall.sh" ]]; then
    _info "正在打开卸载页面"
    # 菜单需要加载 UI 库；cron 模式会跳过 UI，转交前清除
    unset DEBNAS_CRON_MODE
    export DEBNAS_MENU_UNINSTALL=1
    exec bash "${DEBNAS_INSTALL_DIR}/bin/menu.sh"
  fi

  uninstall_minimal_cleanup
}

# ==================== 完整性校验 ====================
# 下方区块是 lib/system/installer.sh 中同名区块的副本（单一来源在 lib），
# 由 tools/release.sh --bump / --sync-verify 自动同步，勿在此手改；
# tests/unit/lib/test-release-sync.bats 断言两份逐字一致。本脚本仍须单文件可运行。

# >>> DEBNAS-RELEASE-VERIFY-BEGIN（单一来源：lib/system/installer.sh；install.sh 中的同名区块由 tools/release.sh 同步生成，勿手改）
# 发布产物校验：debnas update（lib）与自包含引导脚本 install.sh 共用这一份代码。
# T0 平台信任模式：只校验 SHA256SUMS，不依赖 GPG/gpgv；信任边界是 HTTPS 与
# GitHub/Gitee 账号及 Release 附件安全。SHA256SUMS 与代码包来自同一平台，
# 主要用于发现传输损坏，并便于 GitHub/Gitee 两端交叉核对。
# 错误经 _release_fail 输出。

# 输出校验错误：已加载 lib 日志时用 log_error；install.sh 不加载 lib，按其 [ERROR] 格式写 stderr
_release_fail() {
  if declare -F log_error &>/dev/null; then
    # 菜单“检查更新”只保留最终结论，内部诊断不直接刷给普通用户
    if declare -F _release_quiet &>/dev/null && _release_quiet; then
      return 0
    fi
    log_error "$1"
  else
    printf '[ERROR] %s\n' "$1" >&2
  fi
}

# 发布 tag 名校验：只允许字母数字开头，后接字母数字 . _ -（不含 / 与空白，防 URL/路径注入）
release_valid_tag() {
  [[ "${1:-}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$ ]]
}

# 分支名校验：在 tag 规则基础上允许 /，但禁止 .. 与首尾 /
release_valid_branch() {
  local b="${1:-}"
  [[ "$b" =~ ^[A-Za-z0-9][A-Za-z0-9._/-]{0,99}$ ]] || return 1
  [[ "$b" != *..* && "$b" != */ && "$b" != *//* ]]
}

# 版本比较：$1 < $2 时返回 0（数字部分按 sort -V 语义，v3.10.0 > v3.9.0）
# 预发布版本（v3.1.0-rc1、v3.1.0rc1、v3.1.0~beta）低于同号正式版：sort -V 会把 v3.1.0-rc1 排在
# v3.1.0 之后（误判 rc 更新，导致正式版被当成降级拒绝），因此先比数字部分，相同时再看预发布后缀
release_version_lt() {
  local a="${1#[vV]}" b="${2#[vV]}" a_base b_base a_pre b_pre
  [[ "$a" != "$b" ]] || return 1
  [[ "$a" =~ ^([0-9][0-9.]*)(.*)$ ]] && { a_base="${BASH_REMATCH[1]%.}"; a_pre="${BASH_REMATCH[2]}"; } || { a_base="$a"; a_pre=""; }
  [[ "$b" =~ ^([0-9][0-9.]*)(.*)$ ]] && { b_base="${BASH_REMATCH[1]%.}"; b_pre="${BASH_REMATCH[2]}"; } || { b_base="$b"; b_pre=""; }
  a_pre="${a_pre#[-~._]}"; b_pre="${b_pre#[-~._]}"
  if [[ "$a_base" != "$b_base" ]]; then
    [[ "$(printf '%s\n%s\n' "$a_base" "$b_base" | sort -V | head -n 1)" == "$a_base" ]]
    return
  fi
  # 数字部分相同：正式版（无后缀）最大
  [[ -n "$a_pre" ]] || return 1
  [[ -n "$b_pre" ]] || return 0
  [[ "$a_pre" != "$b_pre" && "$(printf '%s\n%s\n' "$a_pre" "$b_pre" | sort -V | head -n 1)" == "$a_pre" ]]
}

# 删除某个 tag 的下载物
# 参数：$1 - 目录  $2 - tar 包文件名
release_discard() {
  local dir="${1:-}" name="${2:-}"
  # 只清理本发行版命名规则内的文件，避免未经验证的 name 携带 ../ 删除任意路径
  [[ "$name" =~ ^debnas-[A-Za-z0-9][A-Za-z0-9._-]*\.tar\.gz$ ]] || return 0
  [[ "$dir" == /* && "$dir" != *..* ]] || return 0
  if [[ -n "$dir" && -n "$name" ]]; then
    rm -f -- "${dir:?}/${name:?}" "${dir:?}/SHA256SUMS"
  fi
}

# 验证发布产物：用 SHA256SUMS 校验 tar 包
# 参数：$1 - 产物目录（含 <tar 包>、SHA256SUMS）
#       $2 - tar 包文件名（debnas-<tag>.tar.gz）
# 返回：0 通过；1 失败（失败时删除下载物）
release_verify() {
  if _release_verify_steps "$@"; then
    return 0
  fi
  release_discard "${1:-}" "${2:-}"
  return 1
}

_release_verify_steps() {
  local dir="${1:-}" name="${2:-}"

  if [[ ! "$name" =~ ^debnas-[A-Za-z0-9][A-Za-z0-9._-]*\.tar\.gz$ ]]; then
    _release_fail "非法的产物文件名: ${name}"
    return 1
  fi
  local f
  for f in "$name" SHA256SUMS; do
    if [[ -z "$dir" || ! -s "${dir}/${f}" ]]; then
      _release_fail "缺少发布产物: ${f}"
      return 1
    fi
  done
  if ! command -v sha256sum &>/dev/null; then
    _release_fail "缺少命令 sha256sum（apt install coreutils）"
    return 1
  fi

  # 只取 tar 包对应的那一行做 sha256sum -c（防止清单里其他条目干扰/路径穿越）
  local hash work
  hash=$(awk -v n="$name" 'NF == 2 && ($2 == n || $2 == "*" n) { print $1 }' "${dir}/SHA256SUMS")
  if [[ ! "$hash" =~ ^[0-9a-f]{64}$ ]]; then
    _release_fail "SHA256SUMS 中没有（或有多条）${name} 的校验和"
    return 1
  fi
  work=$(mktemp -d "${dir}/.verify.XXXXXX") || return 1
  printf '%s  %s\n' "$hash" "$name" > "${work}/check"
  if ! (cd "$dir" && sha256sum --check --strict --status "${work}/check"); then
    _release_fail "SHA256 校验失败：${name} 与 SHA256SUMS 不一致，文件可能损坏或被篡改"
    rm -rf -- "${work:?}"
    return 1
  fi
  rm -rf -- "${work:?}"
  return 0
}
# <<< DEBNAS-RELEASE-VERIFY-END

# 下载与解压区块：同 lib/system/installer.sh 的 DEBNAS-DOWNLOAD 区块（由 tools/release.sh 同步生成），勿在此手改。
# >>> DEBNAS-DOWNLOAD-BEGIN（单一来源：lib/system/installer.sh；install.sh 中的同名区块由 tools/release.sh 同步生成，勿手改）
# 下载与解压的共用实现：debnas update（lib）与自包含 install.sh 使用同一份代码。
# 日志：已加载 lib 时走 log_*（_RELEASE_QUIET=1 时静默）；install.sh 不加载 lib，按其 [ERROR]/[WARN]/[INFO] 格式输出。

# 下载输出统一入口
# 参数：$1 - error|warn|info  $2 - 消息
_release_msg() {
  local level="$1" msg="$2"
  if declare -F log_warning &>/dev/null; then
    [[ "${_RELEASE_QUIET:-0}" -eq 1 ]] && return 0
    case "$level" in
      error) log_error "$msg" ;;
      warn)  log_warning "$msg" ;;
      *)     log_info "$msg" ;;
    esac
    return 0
  fi
  case "$level" in
    error) printf '[ERROR] %s\n' "$msg" >&2 ;;
    warn)  printf '[WARN] %s\n' "$msg" >&2 ;;
    *)     printf '[INFO] %s\n' "$msg" >&2 ;;
  esac
}

# 下载单个文件（主源失败自动切换备用源）
# 参数：$1 - 输出文件  $2 - 主源 URL  $3 - 备用源 URL
#       [$4 - 超时秒  $5 - 重试次数  $6 - 1=始终安静（不输出 wget 连接/进度信息，用于安静探测等场景）]
# 返回：0 成功，1 失败（失败时删除输出文件）
release_fetch() {
  local out="$1" primary_url="$2" fallback_url="$3"
  local tmo="${4:-${DEBNAS_FETCH_TIMEOUT:-30}}" tries="${5:-${DEBNAS_FETCH_TRIES:-3}}" quiet="${6:-0}"
  [[ -n "$out" && -n "$primary_url" && -n "$fallback_url" ]] || return 1
  if ! command -v wget &>/dev/null; then
    _release_msg error "缺少 wget 命令，无法下载发布产物（apt install wget）"
    return 1
  fi
  # --timeout/--tries：网络不可达时避免无限挂起（项目红线）
  # 终端下保留 wget 进度条（下载可能持续数十秒）；quiet=1 或输出被重定向/写日志时保持安静
  _release_fetch_one() {
    local url="$1"
    if [[ "$quiet" != "1" && -t 2 ]]; then
      wget --progress=bar:force:noscroll --timeout="$tmo" --tries="$tries" -O "$out" "$url"
    else
      wget -q --timeout="$tmo" --tries="$tries" -O "$out" "$url" 2>/dev/null
    fi
  }
  if _release_fetch_one "$primary_url"; then
    return 0
  fi
  _release_msg warn "主源下载失败，尝试备用源"
  if _release_fetch_one "$fallback_url"; then
    return 0
  fi
  rm -f -- "${out:?}"
  return 1
}

# 从同一来源取齐一组文件；任一文件失败则清理该来源的下载物并整体切换备用源
# 参数：$1 - 输出目录  $2 - 主源 base URL  $3 - 备用源 base URL  $4 及以后 - 相对文件名
# 返回：0 成功，1 失败
release_fetch_assets() {
  local outdir="$1" primary_base="$2" fallback_base="$3"
  shift 3
  [[ -n "$outdir" && -n "$primary_base" && -n "$fallback_base" && $# -gt 0 ]] || return 1
  local base f ok
  if ! command -v wget &>/dev/null; then
    _release_msg error "缺少 wget 命令，无法下载发布产物（apt install wget）"
    return 1
  fi
  for base in "$primary_base" "$fallback_base"; do
    ok=1
    for f in "$@"; do
      if ! wget -q --timeout="${DEBNAS_FETCH_TIMEOUT:-30}" --tries="${DEBNAS_FETCH_TRIES:-3}" \
           -O "${outdir}/${f}" "${base}/${f}" 2>/dev/null; then
        ok=0
        break
      fi
    done
    if (( ok )); then
      return 0
    fi
    for f in "$@"; do
      rm -f -- "${outdir:?}/${f}"
    done
    if [[ "$base" == "$primary_base" ]]; then
      _release_msg warn "主源下载失败，尝试备用源"
    fi
  done
  return 1
}

# 发布平台最新稳定版解析：只读取平台元数据（Release API / releases/latest 重定向），不执行远端脚本
# 正式版判定：平台标记为非预发布，且版本号形如 vX.Y.Z（预发布、带后缀的标签一律不作为最新版）

# 校验正式版 tag：可选 v/V 前缀 + 以点分隔的数字段（与发布工作流 prerelease 判定一致）
# 参数：$1 - tag；返回：0 正式版格式，1 非正式版或格式非法
release_valid_formal_tag() {
  [[ "${1:-}" =~ ^[vV]?[0-9]+(\.[0-9]+)*$ ]] || return 1
  release_valid_tag "$1"
}

# 静默 GET 到文件（读取发布 API JSON）
# 参数：$1 - 输出文件  $2 - URL；返回：0 成功，1 失败
_release_wget_get() {
  local out="${1:-}" url="${2:-}"
  [[ -n "$out" && -n "$url" ]] || return 1
  command -v wget &>/dev/null || return 1
  wget -q --timeout="${DEBNAS_FETCH_TIMEOUT:-30}" --tries="${DEBNAS_FETCH_TRIES:-3}" -O "$out" "$url" 2>/dev/null
}

# 读取 releases/latest 的 302 Location 头（不跟随跳转）
# 参数：$1 - URL；输出：Location 值；返回：0 取到，1 未取到
_release_redirect_location() {
  local url="${1:-}" raw=""
  local tmo="${DEBNAS_FETCH_TIMEOUT:-30}" tries="${DEBNAS_FETCH_TRIES:-3}"
  [[ -n "$url" ]] || return 1
  command -v wget &>/dev/null || return 1
  # --max-redirect=0 遇到 302 会以非 0 退出，这是预期行为，这里只看响应头
  raw=$(wget -S --max-redirect=0 --timeout="$tmo" --tries="$tries" -O /dev/null "$url" 2>&1) || true
  raw=$(printf '%s\n' "$raw" | tr -d '\r' \
    | sed -n 's/^[[:space:]]*[Ll]ocation:[[:space:]]*//p' | head -n 1)
  [[ -n "$raw" ]] || return 1
  printf '%s\n' "$raw"
}

# 从 releases/latest 的 Location 提取 tag 并校验正式版
# 参数：$1 - Location  $2 - 合法标签页前缀（如 https://github.com/kekylin/debnas/releases/tag/）
# 输出：tag；返回：0 正式版，1 无 tag，2 非正式版/格式非法
_release_tag_from_location() {
  local loc="${1:-}" prefix="${2:-}" tag=""
  loc="${loc%%\?*}"
  [[ -n "$prefix" && "$loc" == "$prefix"* ]] || return 1
  tag="${loc#"$prefix"}"
  case "$tag" in
    ''|*/*) return 1 ;;
  esac
  if ! release_valid_formal_tag "$tag"; then
    return 2
  fi
  printf '%s\n' "$tag"
}

# Gitee：API 列表筛选「非预发布 + 正式版」取最高版本；失败回退 releases/latest 重定向
# 输出：tag；返回：0 成功，1 不可用，2 最新版不是正式版（预发布或格式非法）
_release_latest_gitee_api() {
  local body="" parsed="" best="" rc=0
  body=$(mktemp "${TMPDIR:-/tmp}/debnas-rel.XXXXXX") || return 1
  if ! _release_wget_get "$body" \
       "https://gitee.com/api/v5/repos/kekylin/debnas/releases?per_page=100"; then
    rm -f -- "$body"
    return 1
  fi
  # 紧凑 JSON：按顺序提取每个发布对象的 tag_name 与 prerelease（字符串内的引号已转义，不会误匹配）
  parsed=$(awk '
    function emit() {
      if (pre) {
        print "P\t" cur
      } else if (cur ~ /^[vV]?[0-9]+(\.[0-9]+)*$/) {
        print "F\t" cur
      } else {
        print "X\t" cur
      }
    }
    {
      s = $0
      while (match(s, /"tag_name"[[:space:]]*:[[:space:]]*"[^"]*"|"prerelease"[[:space:]]*:[[:space:]]*(true|false)/)) {
        tok = substr(s, RSTART, RLENGTH)
        s = substr(s, RSTART + RLENGTH)
        if (tok ~ /^"tag_name"/) {
          sub(/^"tag_name"[[:space:]]*:[[:space:]]*"/, "", tok)
          sub(/"$/, "", tok)
          cur = tok
          have = 1
        } else if (have) {
          pre = (tok ~ /true$/)
          emit()
          have = 0
          cur = ""
        }
      }
    }
  ' "$body") || rc=$?
  rm -f -- "$body"
  if [[ "$rc" -ne 0 ]]; then
    return 1
  fi
  best=$(printf '%s\n' "$parsed" | awk -F '\t' '$1 == "F" { print $2 }' | sort -V | tail -n 1)
  if [[ -n "$best" ]]; then
    if release_valid_formal_tag "$best"; then
      printf '%s\n' "$best"
      return 0
    fi
    return 2
  fi
  if printf '%s\n' "$parsed" | awk -F '\t' '$1 == "X" { found = 1 } END { exit (found ? 0 : 1) }'; then
    return 2
  fi
  return 1
}

_release_latest_gitee_redirect() {
  local loc=""
  loc=$(_release_redirect_location "https://gitee.com/kekylin/debnas/releases/latest") || return 1
  _release_tag_from_location "$loc" "https://gitee.com/kekylin/debnas/releases/tag/"
}

_release_latest_from_gitee() {
  local rc=0 tag="" rc2=0 tag2=""
  tag=$(_release_latest_gitee_api) || rc=$?
  if [[ "$rc" -eq 0 && -n "$tag" ]]; then
    printf '%s\n' "$tag"
    return 0
  fi
  tag2=$(_release_latest_gitee_redirect) || rc2=$?
  if [[ "$rc2" -eq 0 && -n "$tag2" ]]; then
    printf '%s\n' "$tag2"
    return 0
  fi
  if [[ "$rc" -eq 2 || "$rc2" -eq 2 ]]; then
    return 2
  fi
  return 1
}

# GitHub：releases/latest 重定向（平台天然排除预发布）；失败回退 API releases/latest
_release_latest_github_redirect() {
  local loc=""
  loc=$(_release_redirect_location "https://github.com/kekylin/debnas/releases/latest") || return 1
  _release_tag_from_location "$loc" "https://github.com/kekylin/debnas/releases/tag/"
}

_release_latest_github_api() {
  local body="" tag=""
  body=$(mktemp "${TMPDIR:-/tmp}/debnas-rel.XXXXXX") || return 1
  if ! _release_wget_get "$body" \
       "https://api.github.com/repos/kekylin/debnas/releases/latest"; then
    rm -f -- "$body"
    return 1
  fi
  tag=$(tr -d '\r\n' < "$body" \
    | sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1)
  rm -f -- "$body"
  [[ -n "$tag" ]] || return 1
  if ! release_valid_formal_tag "$tag"; then
    return 2
  fi
  printf '%s\n' "$tag"
}

_release_latest_from_github() {
  local rc=0 tag="" rc2=0 tag2=""
  tag=$(_release_latest_github_redirect) || rc=$?
  if [[ "$rc" -eq 0 && -n "$tag" ]]; then
    printf '%s\n' "$tag"
    return 0
  fi
  tag2=$(_release_latest_github_api) || rc2=$?
  if [[ "$rc2" -eq 0 && -n "$tag2" ]]; then
    printf '%s\n' "$tag2"
    return 0
  fi
  if [[ "$rc" -eq 2 || "$rc2" -eq 2 ]]; then
    return 2
  fi
  return 1
}

# 解析发布平台上的最新正式版 tag：优先查询本通道平台，失败再查另一平台
# 参数：$1 - transport（gitee|github，默认 gitee）
# 输出：tag；返回：0 成功，1 平台不可用或尚无正式版，2 平台返回的最新版不是正式版/格式非法
release_latest_tag() {
  local transport="${1:-gitee}" other="" plat="" tag="" rc=0 invalid=0
  case "$transport" in
    github) other="gitee" ;;
    *) transport="gitee"; other="github" ;;
  esac
  for plat in "$transport" "$other"; do
    tag=""
    rc=0
    case "$plat" in
      gitee) tag=$(_release_latest_from_gitee) || rc=$? ;;
      *)     tag=$(_release_latest_from_github) || rc=$? ;;
    esac
    if [[ "$rc" -eq 0 && -n "$tag" ]]; then
      printf '%s\n' "$tag"
      return 0
    fi
    if [[ "$rc" -eq 2 ]]; then
      invalid=1
    fi
  done
  if [[ "$invalid" -eq 1 ]]; then
    return 2
  fi
  return 1
}

# 解压仓库压缩包
# 参数：$1 - tarball 路径  $2 - 解压目标目录
# 返回：0 成功，1 失败
release_extract() {
  local tarball="$1" extract_dir="$2"
  [[ -n "$tarball" && -n "$extract_dir" ]] || return 1
  mkdir -p "$extract_dir" || return 1
  # --no-same-owner：以 root 解压时不沿用归档内记录的 uid/gid（否则文件可能归属任意普通用户，
  # 该用户即可改写之后由 root 执行的脚本）
  tar -xzf "$tarball" -C "$extract_dir" --strip-components=1 --no-same-owner
}
# <<< DEBNAS-DOWNLOAD-END

# 下方区块同样是 lib/system/installer.sh 中同名区块的副本（安装目录整树替换 + 更新锁 + 全局命令包装脚本），勿在此手改。
# >>> DEBNAS-DEPLOY-BEGIN（单一来源：lib/system/installer.sh；install.sh 中的同名区块由 tools/release.sh 同步生成，勿手改）
# 安装目录整树替换：debnas update（lib）与自包含引导脚本 install.sh 共用这一份代码。
# 流程：在安装目录的同级暂存目录 .<名>.new 中组装完整新树（新代码 + 旧安装目录中的非代码条目，
#       如 RELEASE），全部成功后用两次 rename 切换：<安装目录> → .<名>.old，.<名>.new → <安装目录>。
#       - 组装中途失败/中断：旧安装原封不动，暂存目录在失败时或下次启动时清理；
#       - 两次 rename 在忽略 INT/TERM/HUP 的子 shell 中完成（父进程被中断时子 shell 仍会走完）；
#         被 SIGKILL/断电打断在两次 rename 之间时，下次启动由 deploy_recover 把 .<名>.old 改回；
#       - rename 不改写正在执行的 bin/debnas 的 inode（原地覆写会让运行中的 bash 读到错位内容）；
#       - 上游已删除的旧模块/文件随旧树一起移除。
#       并发保护：deploy_lock 对 DEBNAS_UPDATE_LOCK（默认 /run/debnas-update.lock）加 flock。
# 全局命令 /usr/local/bin/debnas 的包装脚本内容也在本区块（deploy_install_wrapper），安装与更新共用。

# 部署输出：已加载 lib 日志时用 log_*；install.sh 不加载 lib，按其 [ERROR]/[WARN]/[INFO] 格式写 stderr
# 参数：$1 - error|warn|info  $2 - 消息
_deploy_msg() {
  if declare -F log_error &>/dev/null; then
    case "$1" in
      error) log_error "$2" ;;
      warn)  log_warning "$2" ;;
      *)     log_info "$2" ;;
    esac
  else
    case "$1" in
      error) printf '[ERROR] %s\n' "$2" >&2 ;;
      warn)  printf '[WARN] %s\n' "$2" >&2 ;;
      *)     printf '[INFO] %s\n' "$2" >&2 ;;
    esac
  fi
}

# 加更新锁（非阻塞；同一进程重复调用直接返回）。锁随进程退出自动释放，也可 deploy_unlock 提前释放
# 说明：跨 install.sh / debnas update 的共享锁，本函数位于 DEBNAS-DEPLOY 同步区块，
#       修改需同步 install.sh（tools/release.sh --sync-verify）与 test-release-sync。
# 返回：0 已加锁（或系统无 flock 命令时告警后放行）；1 另一个安装/更新正在进行或锁文件无法打开
deploy_lock() {
  [[ -z "${_DEBNAS_DEPLOY_LOCK_FD:-}" ]] || return 0
  local lock="${DEBNAS_UPDATE_LOCK:-/run/debnas-update.lock}" fd
  if ! command -v flock &>/dev/null; then
    _deploy_msg warn "缺少 flock 命令（util-linux），跳过并发保护"
    return 0
  fi
  if ! exec {fd}>>"$lock"; then
    _deploy_msg error "无法打开更新锁文件：${lock}"
    return 1
  fi
  if ! flock -n "$fd"; then
    exec {fd}>&-
    _deploy_msg error "另一个 DebNAS 安装/更新正在进行（锁 ${lock}），请稍后再试"
    return 1
  fi
  _DEBNAS_DEPLOY_LOCK_FD="$fd"
  return 0
}

# 释放 deploy_lock 加的锁（关闭锁文件描述符）
deploy_unlock() {
  [[ -n "${_DEBNAS_DEPLOY_LOCK_FD:-}" ]] || return 0
  exec {_DEBNAS_DEPLOY_LOCK_FD}>&-
  _DEBNAS_DEPLOY_LOCK_FD=""
  return 0
}

# 处理被中断的部署残留（启动时调用；无残留时不加锁、不 fork）
# 参数：$1 - 安装目录
# 返回：0 无残留或已处理（无写权限、锁被占用时跳过）；1 回滚失败
# 规则：.<名>.old 存在而安装目录缺失 → 切换被打断，改回旧版本；安装目录已存在 → 切换已完成，删除旧树；
#       .<名>.new → 删除未完成的暂存树；旧版逐目录部署遗留的 <安装目录>/.<目录>.old 同理（缺失则改回）
deploy_recover() {
  local install_dir="${1%/}" parent name old new d any=0 rc=0 locked_here=0
  [[ -n "$install_dir" ]] || return 0
  parent="${install_dir%/*}"; [[ -n "$parent" ]] || parent="/"
  name="${install_dir##*/}"
  old="${parent}/.${name}.old"
  new="${parent}/.${name}.new"
  [[ -e "$old" || -L "$old" || -e "$new" || -L "$new" ]] && any=1
  for d in bin lib modules config compose keys; do
    [[ -e "${install_dir}/.${d}.old" || -e "${install_dir}/.${d}.new" ]] && any=1
  done
  (( any )) || return 0
  [[ -w "$parent" ]] || return 0
  if [[ -z "${_DEBNAS_DEPLOY_LOCK_FD:-}" ]]; then
    # 锁被占用说明另一进程正在部署，残留是它的工作目录，不能动
    deploy_lock 2>/dev/null || return 0
    locked_here=1
  fi

  if [[ -e "$old" || -L "$old" ]]; then
    if [[ ! -e "$install_dir" && ! -L "$install_dir" ]]; then
      if mv -T -- "$old" "$install_dir"; then
        _deploy_msg warn "检测到被中断的更新（切换未完成），已回滚到旧版本：${install_dir}"
      else
        _deploy_msg error "回滚失败：请手动执行 mv -T ${old} ${install_dir}"
        rc=1
      fi
    else
      if ! rm -rf -- "${old:?}"; then
        _deploy_msg error "无法清理部署残留：${old}"
        rc=1
      fi
    fi
  fi
  if [[ -e "$new" || -L "$new" ]]; then
    if ! rm -rf -- "${new:?}"; then
      _deploy_msg error "无法清理部署残留：${new}"
      rc=1
    fi
  fi
  for d in bin lib modules config compose keys; do
    if [[ -e "${install_dir}/.${d}.old" ]]; then
      if [[ ! -e "${install_dir}/${d}" ]]; then
        if mv -T -- "${install_dir}/.${d}.old" "${install_dir}/${d}"; then
          _deploy_msg warn "检测到旧版更新残留，已恢复 ${install_dir}/${d}；建议重新运行 install.sh 覆盖安装"
        else
          rc=1
        fi
      else
        if ! rm -rf -- "${install_dir:?}/.${d}.old"; then
          _deploy_msg error "无法清理旧版部署残留：${install_dir}/.${d}.old"
          rc=1
        fi
      fi
    fi
    if [[ -e "${install_dir}/.${d}.new" ]]; then
      if ! rm -rf -- "${install_dir:?}/.${d}.new"; then
        _deploy_msg error "无法清理新版部署残留：${install_dir}/.${d}.new"
        rc=1
      fi
    fi
  done
  (( locked_here )) && deploy_unlock
  return "$rc"
}

# 整树替换安装目录
# 参数：$1 - 新版本源目录（解压后的仓库根，须含 bin/debnas、lib/、modules/）
#       $2 - 安装目录
# 返回：0 成功；1 失败（旧安装保持不变）
deploy_tree() {
  local src_dir="${1:-}" install_dir="${2:-}"
  local parent name old new d e base rc=0

  if [[ -z "$src_dir" || -z "$install_dir" ]]; then
    _deploy_msg error "deploy_tree: 缺少源目录或安装目录参数"
    return 1
  fi
  install_dir="${install_dir%/}"
  # 校验更新包完整性（在动现有安装之前）
  if [[ ! -f "${src_dir}/bin/debnas" ]]; then
    _deploy_msg error "更新包不完整，关键文件缺失：bin/debnas"
    return 1
  fi
  for d in lib modules; do
    if [[ ! -d "${src_dir}/${d}" ]]; then
      _deploy_msg error "更新包不完整，缺少目录：${d}"
      return 1
    fi
  done

  parent="${install_dir%/*}"; [[ -n "$parent" ]] || parent="/"
  name="${install_dir##*/}"
  old="${parent}/.${name}.old"
  new="${parent}/.${name}.new"
  mkdir -p -- "$parent" || { _deploy_msg error "无法创建目录：${parent}"; return 1; }
  deploy_lock || return 1
  deploy_recover "$install_dir" || return 1
  if [[ -e "$old" || -L "$old" || -e "$new" || -L "$new" ]]; then
    _deploy_msg error "存在无法清理的部署残留：${old} / ${new}"
    return 1
  fi

  # 第一阶段：组装完整新树（失败即删除暂存树，旧安装不动）
  if ! mkdir -m 755 -- "$new"; then
    _deploy_msg error "无法创建暂存目录：${new}"
    return 1
  fi
  for d in bin lib modules config compose; do
    [[ -d "${src_dir}/${d}" ]] || continue
    cp -R -- "${src_dir}/${d}" "${new}/${d}" || { rc=1; break; }
  done
  if (( rc == 0 )); then
    for e in install.sh README.md LICENSE; do
      [[ -f "${src_dir}/${e}" ]] || continue
      cp -- "${src_dir}/${e}" "${new}/${e}" || { rc=1; break; }
    done
  fi
  # 旧安装目录中新版本没有提供的条目原样带过去（RELEASE 标记、更新包未包含的目录等）
  if (( rc == 0 )) && [[ -d "$install_dir" ]]; then
    for e in "${install_dir}"/* "${install_dir}"/.[!.]* "${install_dir}"/..?*; do
      [[ -e "$e" || -L "$e" ]] || continue
      base="${e##*/}"
      [[ -e "${new}/${base}" || -L "${new}/${base}" ]] && continue
      case "$base" in .bin.old|.lib.old|.modules.old|.config.old|.compose.old|.keys.old|.*.new|keys) continue ;; esac
      cp -a -- "$e" "${new}/${base}" || { rc=1; break; }
    done
  fi
  if (( rc == 0 )); then
    chmod +x "${new}/bin/"* 2>/dev/null || true
    [[ -f "${new}/bin/debnas" ]] || rc=1
  fi
  if (( rc != 0 )); then
    rm -rf -- "${new:?}"
    _deploy_msg error "组装新版本失败（磁盘空间不足或权限问题？），现有安装未改动"
    return 1
  fi

  # 第二阶段：切换（忽略中断信号；mv -T 防止目标意外存在时把目录移进去）
  (
    trap '' INT TERM HUP
    if [[ -e "$install_dir" || -L "$install_dir" ]]; then
      mv -T -- "$install_dir" "$old" || exit 1
    fi
    if ! mv -T -- "$new" "$install_dir"; then
      if [[ -e "$old" || -L "$old" ]]; then
        mv -T -- "$old" "$install_dir" || exit 3
      fi
      exit 2
    fi
    exit 0
  ) || rc=$?
  if (( rc != 0 )); then
    [[ "$rc" -eq 3 ]] && _deploy_msg error "回滚失败：旧版本在 ${old}，请手动执行 mv -T ${old} ${install_dir}"
    [[ "$rc" -ne 3 ]] && rm -rf -- "${new:?}" \
      || _deploy_msg warn "替换失败后暂存目录清理失败：${new}"
    _deploy_msg error "替换安装目录失败：${install_dir}"
    return 1
  fi
  if ! rm -rf -- "${old:?}"; then
    _deploy_msg warn "新版本已部署，但旧版本备份清理失败：${old}；下次更新会先尝试清理，请检查目录权限/占用"
  fi
  return 0
}

# 生成全局命令包装脚本（/usr/local/bin/debnas）的内容，写入全局变量 _DEPLOY_WRAPPER（不含末尾换行）
# install.sh 与 debnas update 都经 deploy_install_wrapper 使用这一份内容
# 参数：$1 - 安装目录
_deploy_wrapper_build() {
  local dir="${1%/}" q_dir q_old
  printf -v q_dir '%q' "$dir"
  printf -v q_old '%q' "${dir%/*}/.${dir##*/}.old"
  printf -v _DEPLOY_WRAPPER '%s\n' \
    '#!/bin/bash' \
    '# DebNAS 全局命令入口（由 install.sh / debnas update 生成，勿手改）' \
    '# 更新在两次 rename 之间被 SIGKILL/断电打断时安装目录会缺失：持锁把旧版本改回后再启动' \
    "if [[ ! -e ${q_dir} && -d ${q_old} ]] && command -v flock &>/dev/null; then" \
    "  flock -n \"\${DEBNAS_UPDATE_LOCK:-/run/debnas-update.lock}\" mv -T ${q_old} ${q_dir} \\" \
    '    && echo "[WARN] 检测到被中断的更新，已回滚到旧版本" >&2' \
    'fi' \
    "exec bash ${q_dir}/bin/debnas \"\$@\""
  _DEPLOY_WRAPPER="${_DEPLOY_WRAPPER%$'\n'}"
}

# 写入/刷新全局命令包装脚本（内容已是最新时不写）
# 同目录临时文件 + rename：目标是旧版本留下的软链接（指向 bin/debnas）时替换链接本身，
# 不会顺着链接把 bin/debnas 改写成包装脚本
# 参数：$1 - 包装脚本路径（/usr/local/bin/debnas）  $2 - 安装目录
# 返回：0 已是最新或写入成功；1 失败
deploy_install_wrapper() {
  local bin="${1:-}" install_dir="${2:-}" tmp
  [[ -n "$bin" && -n "$install_dir" ]] || return 1
  _deploy_wrapper_build "$install_dir"
  if [[ -f "$bin" && ! -L "$bin" && -x "$bin" && "$(< "$bin")" == "$_DEPLOY_WRAPPER" ]]; then
    return 0
  fi
  if ! tmp=$(mktemp "${bin%/*}/.debnas-wrapper.XXXXXX" 2>/dev/null); then
    _deploy_msg error "无法写入全局命令：${bin}"
    return 1
  fi
  if printf '%s\n' "$_DEPLOY_WRAPPER" > "$tmp" && chmod 755 "$tmp" && mv -fT -- "$tmp" "$bin"; then
    return 0
  fi
  rm -f -- "${tmp:?}"
  _deploy_msg error "无法写入全局命令：${bin}"
  return 1
}
# <<< DEBNAS-DEPLOY-END

# 验证发布产物（参数与返回值见 release_verify；失败时删除下载物）
verify_release() {
  release_verify "$@"
}

# ==================== 安装流程 ====================

# 检查 root 权限
check_root() {
  if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    _fail "此脚本需要 root 权限运行。请使用 sudo 或以 root 身份执行。"
    exit 1
  fi
}

# 安装前检查下载来源：分支模式要求交互确认；发布模式检查命令与版本
preflight_source() {
  if [[ "$INSTALL_CHANNEL" == "branch" ]]; then
    confirm_branch
    return 0
  fi
  if [[ "$INSTALL_CHANNEL" == "pinned" && -z "$INSTALL_TAG" ]]; then
    _fail "本脚本未内置固定版本，请用 --tag <版本> 指定"
    exit 1
  fi
  local c
  for c in wget sha256sum tar gzip; do
    if ! command -v "$c" &>/dev/null; then
      _fail "缺少命令 ${c}，请先执行：apt install wget coreutils tar gzip"
      exit 1
    fi
  done
}

# --branch：不做完整性校验，必须交互确认；非交互环境直接拒绝，--yes 不能跳过
confirm_branch() {
  if [[ ! -t 0 ]]; then
    _fail "非交互环境不支持分支安装"
    exit 1
  fi
  _warn "分支安装不做完整性校验，代码将以 root 身份运行；仅限开发调试使用"
  local answer=""
  read -rp "确认安装分支 ${INSTALL_BRANCH}？请输入 yes 继续: " answer || answer=""
  if [[ "$answer" != "yes" ]]; then
    _info "已取消"
    exit 1
  fi
}

# 依次尝试主源/备用源下载同一 tag 的发布产物
# 参数：$1 - tag  $2 - 输出目录
download_release() {
  local tag="$1" outdir="$2"
  local name="debnas-${tag}.tar.gz"
  local -a bases=()
  if [[ "$TRANSPORT" == "gitee" ]]; then
    bases=("$RELEASE_CN_BASE" "$RELEASE_GLOBAL_BASE")
  else
    bases=("$RELEASE_GLOBAL_BASE" "$RELEASE_CN_BASE")
  fi
  release_fetch_assets "$outdir" "${bases[0]}/${tag}" "${bases[1]}/${tag}" \
    "$name" SHA256SUMS
}

# 解析要安装的 tag：显式 --tag > 发布平台最新正式版（失败回退内置 DEBNAS_RELEASE_TAG）
# 参数：$1 - 保留兼容，不再使用
# 输出：tag；返回：0 成功，1 无法确定版本（平台不可用且无内置兜底），
#       2 平台返回的最新版不是正式版/格式非法或内置版本非法（须拒绝安装）
resolve_install_tag() {
  local tag="${INSTALL_TAG:-}" rc=0
  if [[ -n "$tag" ]]; then
    printf '%s\n' "$tag"
    return 0
  fi
  tag=$(release_latest_tag "$TRANSPORT") || rc=$?
  if [[ "$rc" -eq 0 && -n "$tag" ]]; then
    printf '%s\n' "$tag"
    return 0
  fi
  if [[ "$rc" -eq 2 ]]; then
    return 2
  fi
  # 发布平台不可用：回退内置的最近一次正式版号
  if [[ -n "$DEBNAS_RELEASE_TAG" ]]; then
    if ! release_valid_formal_tag "$DEBNAS_RELEASE_TAG"; then
      return 2
    fi
    _warn "无法从发布平台获取最新版本号，使用安装器内置版本 ${DEBNAS_RELEASE_TAG}"
    printf '%s\n' "$DEBNAS_RELEASE_TAG"
    return 0
  fi
  return 1
}

# 下载代码包到临时目录并完成校验，输出临时目录路径（tar 包为 <tmpdir>/debnas.tar.gz）
download_repo() {
  local tmpdir
  tmpdir=$(mktemp -d "${DEBNAS_TMP_DIR:-/tmp}/install.XXXXXX")
  chmod 700 "$tmpdir"

  local tarball="${tmpdir}/debnas.tar.gz"

  if [[ "$INSTALL_CHANNEL" == "branch" ]]; then
    local primary_url fallback_url
    if [[ "$TRANSPORT" == "gitee" ]]; then
      primary_url="${BRANCH_CN_BASE}/${INSTALL_BRANCH}.tar.gz"
      fallback_url="${BRANCH_GLOBAL_BASE}/${INSTALL_BRANCH}.tar.gz"
    else
      primary_url="${BRANCH_GLOBAL_BASE}/${INSTALL_BRANCH}.tar.gz"
      fallback_url="${BRANCH_CN_BASE}/${INSTALL_BRANCH}.tar.gz"
    fi
    _action "正在下载分支 ${INSTALL_BRANCH}"
    if ! release_fetch "$tarball" "$primary_url" "$fallback_url"; then
      _fail "下载失败：所有下载源均不可用"
      rm -rf -- "${tmpdir:?}"
      exit 1
    fi
    _DOWNLOAD_TMPDIR="$tmpdir"
    return 0
  fi

  local tag rc=0
  tag=$(resolve_install_tag "$tmpdir") || rc=$?
  if [[ "$rc" -ne 0 ]]; then
    if [[ "$rc" -eq 2 ]]; then
      _fail "发布平台返回的最新版本不是正式版或内容非法，已中止安装；可用 --tag <版本> 指定版本"
    else
      _fail "无法确定最新稳定版本（网络不可达或尚无正式版），请稍后用 --tag <版本> 指定重试"
    fi
    rm -rf -- "${tmpdir:?}"
    exit 1
  fi
  INSTALL_TAG="$tag"
  _action "正在下载 DebNAS ${tag}"
  if ! download_release "$tag" "$tmpdir"; then
    _fail "下载失败：未找到 ${tag} 的发布产物或网络不可达"
    rm -rf -- "${tmpdir:?}"
    exit 1
  fi

  if ! verify_release "$tmpdir" "debnas-${tag}.tar.gz"; then
    _fail "安装包校验失败，已中止安装"
    rm -rf -- "${tmpdir:?}"
    exit 1
  fi
  mv -f -- "${tmpdir}/debnas-${tag}.tar.gz" "$tarball"
  _success "校验通过（SHA256）"

  _DOWNLOAD_TMPDIR="$tmpdir"
}

# 记录已安装的版本来源，供 debnas update 判断通道/版本/防降级
write_release_marker() {
  local marker="${DEBNAS_INSTALL_DIR}/RELEASE"
  local tag="" branch="" source="release"
  local tmp="" rc=0
  if [[ "$INSTALL_CHANNEL" == "branch" ]]; then
    branch="$INSTALL_BRANCH"
    source="branch"
  else
    tag="${INSTALL_TAG:-$DEBNAS_RELEASE_TAG}"
  fi
  # 同目录临时文件 + mv，避免写到一半/磁盘满留下空 RELEASE 或截断标记；
  # 调用方必须检查返回值（写失败不能仍报告安装后处理成功）。
  tmp=$(mktemp "${marker}.XXXXXX" 2>/dev/null) || { _warn "创建安装标记临时文件失败：${marker}"; return 1; }
  if ! printf 'tag=%s\nbranch=%s\nsource=%s\nchannel=%s\nregion=%s\ninstalled_via=%s\n' \
    "$tag" "$branch" "$source" "$INSTALL_CHANNEL" "$REGION" "$INSTALLED_VIA" > "$tmp" \
    || ! chmod 644 "$tmp" 2>/dev/null \
    || ! mv -f -- "$tmp" "$marker" 2>/dev/null; then
    rm -f -- "$tmp" 2>/dev/null || true
    _warn "写入安装标记失败：${marker}"
    return 1
  fi
  return 0
}

# 解压到安装目录
extract_repo() {
  local tmpdir="$1"
  local tarball="${tmpdir}/debnas.tar.gz"
  local extract_dir="${tmpdir}/extract"

  _action "正在安装 DebNAS"
  if ! release_extract "$tarball" "$extract_dir"; then
    _fail "解压安装包失败"
    rm -rf "$tmpdir"
    exit 1
  fi

  # 整树替换（与 debnas update 共用 DEBNAS-DEPLOY 区块）：先在暂存目录组装完整新树再一次性切换，
  # 失败即中止且旧安装不变；新版本已删除的旧模块不会残留
  if ! deploy_tree "$extract_dir" "$DEBNAS_INSTALL_DIR"; then
    _fail "安装文件部署失败，原安装未改动"
    rm -rf "$tmpdir"
    exit 1
  fi
}

# 安装全局命令（包装脚本内容与写入方式见 DEBNAS-DEPLOY 区块的 deploy_install_wrapper，与 debnas update 共用）
install_debnas_bin() {
  if ! deploy_install_wrapper "$DEBNAS_BIN" "$DEBNAS_INSTALL_DIR"; then
    _fail "安装全局命令失败：${DEBNAS_BIN}"
    exit 1
  fi
}

# 创建运行时目录
# 说明：conf.d/ 供模块保存自有配置数据（如 hosts-sync 域名），不是全局配置。
create_runtime_dirs() {
  mkdir -p "$DEBNAS_CONF_DIR/conf.d" "$DEBNAS_LOG_DIR" "$DEBNAS_STATE_DIR"
  chmod 755 "$DEBNAS_CONF_DIR" "$DEBNAS_LOG_DIR" "$DEBNAS_STATE_DIR"
  chmod 755 "$DEBNAS_CONF_DIR/conf.d"
}

# ==================== 主流程 ====================

main() {
  parse_args "$@"

  # 卸载模式
  if [[ "$UNINSTALL_MODE" -eq 1 ]]; then
    check_root
    do_uninstall
    exit 0
  fi

  # 安装模式
  check_root

  # 检查下载来源（分支模式：交互确认；发布模式：命令与版本就绪）
  preflight_source

  # 并发保护：与 debnas update 共用更新锁（DEBNAS-DEPLOY 区块）；处理上次被中断的部署残留
  deploy_lock || exit 1
  deploy_recover "$DEBNAS_INSTALL_DIR" || exit 1

  # 创建安全临时目录
  # 注意：不能声明为 local —— set -e 在函数内触发退出时局部变量已失效，
  # EXIT trap 读到空值，临时目录会残留
  _install_tmpdir=$(mktemp -d /tmp/debnas-install.XXXXXX)
  chmod 700 "$_install_tmpdir"
  trap 'rm -rf "${_install_tmpdir:-}"' EXIT

  # 临时覆盖全局 TMP 变量供 download_repo 使用
  export DEBNAS_TMP_DIR="$_install_tmpdir"

  # 下载
  local tmpdir
  download_repo
  tmpdir="$_DOWNLOAD_TMPDIR"

  # 解压安装
  extract_repo "$tmpdir"
  local post_failed=0
  if ! write_release_marker; then
    post_failed=1
  fi

  # 安装全局命令
  if ! install_debnas_bin; then
    post_failed=1
  fi

  # 创建运行时目录
  create_runtime_dirs

  # 旧版文件布局与版本迁移（notify_email、login-notify.sh、firewalld-ipthreat 等；幂等）
  # 直接重跑 install.sh 升级时不经过 debnas update，这里补跑一次完整迁移（含布局步骤）
  bash -c 'source "$1/lib/bootstrap.sh" && migration_run' _ "$DEBNAS_INSTALL_DIR" \
    || { _warn "版本迁移未完成，可稍后运行 debnas doctor 检查"; post_failed=1; }

  # 清理临时文件
  rm -rf "$tmpdir"
  rm -rf "$_install_tmpdir"
  trap - EXIT
  # 释放更新锁：下面 exec 的菜单会继承锁文件描述符，不释放会挡住之后的 debnas update
  deploy_unlock

  if [[ "$post_failed" -ne 0 ]]; then
    _warn "安装后处理未完成，未自动启动菜单；请按上方提示处理"
    return 1
  fi

  local installed_name
  if [[ "$INSTALL_CHANNEL" == "branch" ]]; then
    installed_name="分支 ${INSTALL_BRANCH}"
  else
    installed_name="${INSTALL_TAG:-$DEBNAS_RELEASE_TAG}"
  fi
  _success "DebNAS ${installed_name} 安装完成"

  # 自动启动交互菜单
  exec bash "${DEBNAS_INSTALL_DIR}/bin/debnas"
}

# 被 source 时（单元测试 / tools/release.sh 自检）只加载函数，不执行安装流程；
# 直接执行、bash <(wget …)、wget -O- | bash 均会进入 main
if ! (return 0 2>/dev/null); then
  main "$@"
fi
