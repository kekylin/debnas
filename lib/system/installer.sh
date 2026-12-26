#!/bin/bash
# 功能：DebNAS 安装/更新公共逻辑
# 说明：提供下载、SHA256 校验、解压、文件部署的统一函数，供 cmd_update 等复用
# 注意：install.sh 引导脚本因自包含需求不加载本库；其中的发布校验区块
#       （DEBNAS-RELEASE-VERIFY）由 tools/release.sh 从本文件同步生成

set -euo pipefail
IFS=$'\n\t'

# ==================== 常量 ====================

# ⚠️ 以下 URL 与 install.sh 中的定义必须保持同步
# 发布产物（GitHub Release / Gitee Release 附件）：<base>/<tag>/<file>
# Gitee 的 Release 附件下载路径为推测格式，首次发布时需核实，不一致须两处同步修改
readonly DEBNAS_RELEASE_GLOBAL_BASE="https://github.com/kekylin/debnas/releases/download"
readonly DEBNAS_RELEASE_CN_BASE="https://gitee.com/kekylin/debnas/releases/download"
# 分支归档（仅 --branch 调试安装使用，内容不做任何校验）
readonly DEBNAS_BRANCH_GLOBAL_BASE="https://github.com/kekylin/debnas/archive/refs/heads"
readonly DEBNAS_BRANCH_CN_BASE="https://gitee.com/kekylin/debnas/repository/archive"
# main 分支 raw 地址：发布平台元数据不可用时，回退读取 main 分支 install.sh 中的 DEBNAS_RELEASE_TAG
# （发布提交时更新）；只读取版本号，不执行远端脚本。
readonly DEBNAS_RAW_GLOBAL_BASE="https://github.com/kekylin/debnas/raw/main"
readonly DEBNAS_RAW_CN_BASE="https://gitee.com/kekylin/debnas/raw/main"
# 代码包仍须通过 SHA256SUMS 校验，且 cmd_update 对自动发现的版本做防降级检查。
readonly DEBNAS_INSTALLER_GLOBAL_URL="${DEBNAS_RAW_GLOBAL_BASE}/install.sh"
readonly DEBNAS_INSTALLER_CN_URL="${DEBNAS_RAW_CN_BASE}/install.sh"

# ==================== 公共函数 ====================

# 发布 tag / 分支名校验（实现在下方 DEBNAS-RELEASE-VERIFY 区块，与 install.sh 共用）
installer_valid_tag() {
  release_valid_tag "$@"
}

installer_valid_branch() {
  release_valid_branch "$@"
}

# 版本比较（实现在下方 DEBNAS-RELEASE-VERIFY 区块，与 install.sh 共用）
installer_version_lt() {
  release_version_lt "$@"
}

# 下载单个文件（主源失败自动切换备用源）
# 参数：$1 - 输出文件  $2 - 主源 URL  $3 - 备用源 URL
# 返回：0 成功，1 失败
# 面向普通用户的菜单场景把 _RELEASE_QUIET 置 1：只保留最终结论，不输出回退来源、主备源切换等内部诊断
_release_quiet() {
  [[ "${_RELEASE_QUIET:-0}" -eq 1 ]]
}

# 下载单个文件（主源失败自动切换备用源；实现见 DEBNAS-DOWNLOAD 区块的 release_fetch）
# 参数：$1 - 输出文件  $2 - 主源 URL  $3 - 备用源 URL
# 返回：0 成功，1 失败
installer_fetch() {
  release_fetch "$@"
}

# 解析本次下载通道：显式 transport 优先，否则跟随 region（cn→gitee，global→github）
# 参数：$1 - region（cn|global）  $2 - transport（gitee|github，可空）
# 输出：gitee|github
_installer_transport() {
  local region="${1:-cn}" transport="${2:-}"
  if [[ -z "$transport" ]]; then
    if [[ "$region" == "cn" ]]; then transport="gitee"; else transport="github"; fi
  fi
  case "$transport" in
    gitee|github) ;;
    *)
      if [[ "$region" == "cn" ]]; then transport="gitee"; else transport="github"; fi
      ;;
  esac
  printf '%s\n' "$transport"
}

# 下载某个 tag 的发布产物（同一来源取齐，否则整体切换备用源）
# 参数：$1 - region (cn|global)  $2 - tag  $3 - 输出目录  [$4 - transport gitee|github]
# 返回：0 成功，1 失败
installer_download_release() {
  local region="$1" tag="$2" outdir="$3" transport="${4:-}"
  local name="debnas-${tag}.tar.gz"
  local -a bases=()

  if ! installer_valid_tag "$tag" || [[ -z "$outdir" ]]; then
    log_error "installer_download_release: 参数无效"
    return 1
  fi
  transport=$(_installer_transport "$region" "$transport")
  if [[ "$transport" == "gitee" ]]; then
    bases=("$DEBNAS_RELEASE_CN_BASE" "$DEBNAS_RELEASE_GLOBAL_BASE")
  else
    bases=("$DEBNAS_RELEASE_GLOBAL_BASE" "$DEBNAS_RELEASE_CN_BASE")
  fi

  local transport_label="国内通道"
  [[ "$transport" == "github" ]] && transport_label="国际通道"
  log_info "从${transport_label}下载 ${tag}"
  if release_fetch_assets "$outdir" "${bases[0]}/${tag}" "${bases[1]}/${tag}" \
       "$name" SHA256SUMS; then
    return 0
  fi
  log_error "所有下载源均失败"
  return 1
}

# 下载分支归档（不校验，仅分支调试安装使用）
# 参数：$1 - region (cn|global)  $2 - 分支名  $3 - 输出 tarball 路径  [$4 - transport]
installer_download_branch() {
  local region="$1" branch="$2" tarball="$3" transport="${4:-}"
  if ! installer_valid_branch "$branch"; then
    log_error "非法的分支名：${branch}"
    return 1
  fi
  transport=$(_installer_transport "$region" "$transport")
  local cn_url="${DEBNAS_BRANCH_CN_BASE}/${branch}.tar.gz"
  local global_url="${DEBNAS_BRANCH_GLOBAL_BASE}/${branch}.tar.gz"
  local transport_label="国内通道"
  [[ "$transport" == "github" ]] && transport_label="国际通道"
  log_info "从${transport_label}下载分支 ${branch}（未校验）"
  if [[ "$transport" == "gitee" ]]; then
    installer_fetch "$tarball" "$cn_url" "$global_url" || { log_error "所有下载源均失败"; return 1; }
  else
    installer_fetch "$tarball" "$global_url" "$cn_url" || { log_error "所有下载源均失败"; return 1; }
  fi
}

# 查询最新稳定版本号（只读，不执行远端脚本）
# 首选发布平台元数据（GitHub/Gitee Release，只接受正式版，预发布不会成为最新版）；
# 平台不可用时回退读取 main 分支 install.sh 中的 DEBNAS_RELEASE_TAG（旧版兼容保留）。
# 该版本号只是"候选版本号"：调用方仍须做防降级检查，代码包仍须通过 SHA256SUMS 校验。
# 参数：$1 - region  $2 - 临时工作目录  [$3 - transport gitee|github]
# 输出：tag；返回：0 成功，1 取不到，2 已取到版本信息但版本号非法/非正式版（调用方应拒绝自动更新）
installer_latest_tag() {
  local region="$1" workdir="$2" transport="${3:-}"
  local file="${workdir}/install.sh.remote" tag="" rc=0
  transport=$(_installer_transport "$region" "$transport")
  tag=$(release_latest_tag "$transport") || rc=$?
  if [[ "$rc" -eq 0 && -n "$tag" ]]; then
    printf '%s\n' "$tag"
    return 0
  fi
  if [[ "$rc" -eq 2 ]]; then
    _release_quiet || log_error "发布平台返回的最新版本不是正式版或格式非法，拒绝自动更新"
    return 2
  fi
  # 平台不可用：回退读取 main 分支 install.sh 常量（默认 30s × 3 次；后台静默检查会调小）
  if [[ "$transport" == "gitee" ]]; then
    installer_fetch "$file" "$DEBNAS_INSTALLER_CN_URL" "$DEBNAS_INSTALLER_GLOBAL_URL" || return 1
  else
    installer_fetch "$file" "$DEBNAS_INSTALLER_GLOBAL_URL" "$DEBNAS_INSTALLER_CN_URL" || return 1
  fi
  tag=$(sed -n 's/^readonly DEBNAS_RELEASE_TAG="\([^"]*\)"$/\1/p' "$file" | head -n 1)
  rm -f -- "$file"
  if [[ -z "$tag" ]]; then
    _release_quiet || log_error "main 分支 install.sh 缺少有效的 DEBNAS_RELEASE_TAG，拒绝自动更新"
    return 2
  fi
  if ! release_valid_formal_tag "$tag"; then
    _release_quiet || log_error "main 分支 install.sh 的 DEBNAS_RELEASE_TAG 不是正式版或内容非法，拒绝自动更新"
    return 2
  fi
  printf '%s\n' "$tag"
  return 0
}

# installer_version_lt 的实现在文件上方（包装 DEBNAS-RELEASE-VERIFY 区块的 release_version_lt）

# 读取安装目录 RELEASE 标记文件中的字段（文件不存在时输出空）
# 参数：$1 - 安装目录  $2 - 字段名（tag|branch|source|channel|region|installed_via）
installer_marker_get() {
  local file="${1}/RELEASE"
  [[ -f "$file" ]] || return 0
  sed -n "s/^${2}=//p" "$file" | head -n 1
}

# 已安装通道：RELEASE 的 channel；缺失时按 tag/branch 推导（兼容无 channel 的旧标记）
# 参数：$1 - 安装目录
installer_installed_channel() {
  local dir="${1:-}" channel
  channel=$(installer_marker_get "$dir" "channel")
  if [[ -z "$channel" ]]; then
    if [[ -n "$(installer_marker_get "$dir" "branch")" ]]; then
      channel="branch"
    else
      channel="stable"
    fi
  fi
  case "$channel" in
    stable|pinned|branch) ;;
    *) channel="stable" ;;
  esac
  printf '%s\n' "$channel"
}

# 写入 RELEASE 标记文件（格式与 install.sh write_release_marker 一致）
# 参数：$1 - 安装目录  $2 - tag  $3 - branch  $4 - source(release|branch)
#       [$5 - channel(stable|pinned|branch)] [$6 - region(cn|global)] [$7 - installed_via(gitee|github)]
# 说明：channel 缺省时按 tag/branch 推导；region/installed_via 缺省时保留旧标记中的值，
#       确保 debnas update 不会丢掉安装时选择的来源。
installer_marker_write() {
  local dir="${1:-}" tag="${2:-}" branch="${3:-}" source="${4:-release}"
  local channel="${5:-}" region="${6:-}" via="${7:-}"
  local file tmp
  [[ -n "$dir" && "$dir" == /* ]] || return 1
  file="${dir}/RELEASE"
  if [[ -z "$channel" ]]; then
    if [[ -n "$branch" ]]; then
      channel="branch"
    elif [[ -n "$tag" ]]; then
      channel="pinned"
    else
      channel="stable"
    fi
  fi
  case "$channel" in stable|pinned|branch) ;; *) channel="stable" ;; esac
  [[ -n "$region" ]] || region=$(installer_marker_get "$dir" "region")
  case "$region" in cn|global) ;; *) region="${DEBNAS_DEFAULT_REGION:-cn}" ;; esac
  [[ -n "$via" ]] || via=$(installer_marker_get "$dir" "installed_via")
  case "$via" in gitee|github) ;; *) via="" ;; esac
  tmp=$(mktemp "${file}.XXXXXX" 2>/dev/null) || return 1
  if ! printf 'tag=%s\nbranch=%s\nsource=%s\nchannel=%s\nregion=%s\ninstalled_via=%s\n' \
      "$tag" "$branch" "$source" "$channel" "$region" "$via" > "$tmp" \
    || ! chmod 644 "$tmp" || ! mv -fT -- "$tmp" "$file"; then
    rm -f -- "$tmp" 2>/dev/null || true
    return 1
  fi
}

# 仅修改 RELEASE 的 region，保留 tag/branch/source/channel/installed_via
# 参数：$1 - 安装目录  $2 - cn|global
# 返回：0 成功；1 参数/文件/写入失败
installer_region_set() {
  local dir="${1:-}" region="${2:-}"
  local tag branch source channel via
  case "$region" in
    cn|global) ;;
    *)
      log_error "来源无效：${region:-（空）}（仅支持 cn 或 global）"
      return 1
      ;;
  esac
  if [[ -z "$dir" || "$dir" != /* ]]; then
    log_error "安装目录必须是绝对路径：${dir:-（空）}"
    return 1
  fi
  if [[ ! -f "${dir}/RELEASE" ]]; then
    log_error "未找到安装标记：${dir}/RELEASE"
    return 1
  fi

  tag=$(installer_marker_get "$dir" "tag")
  branch=$(installer_marker_get "$dir" "branch")
  source=$(installer_marker_get "$dir" "source")
  channel=$(installer_installed_channel "$dir")
  via=$(installer_marker_get "$dir" "installed_via")
  if [[ -z "$source" ]]; then
    if [[ -n "$branch" ]]; then
      source="branch"
    else
      source="release"
    fi
  fi
  installer_marker_write "$dir" "$tag" "$branch" "$source" "$channel" "$region" "$via"
}

# 版本检测（只读）：读取发布平台上的最新正式版号（失败时回退 main 分支 install.sh 常量），再与已安装版本比较
# 参数：$1 - 安装目录（含 RELEASE）  $2 - 临时工作目录  $3 - region（cn|global）  [$4 - transport]
# 输出：_REL_INSTALLED_TAG（已安装版本）、_REL_LATEST_TAG（远端最新版本）、
#       _REL_ERROR（失败原因：invalid|unavailable|older）
# 返回：0=已是最新  1=有新版本  2=检查失败（原因见 _REL_ERROR）
# 说明：只读取最新版本号，不下载发布包、不持部署锁、不修改安装目录
release_check_latest() {
  local install_dir="$1" workdir="$2" region="${3:-cn}" transport="${4:-}"
  _REL_INSTALLED_TAG=""
  _REL_LATEST_TAG=""
  _REL_ERROR=""
  local rc=0 tag
  # 缺少 RELEASE 标记（或标记里没有 tag）时退回代码内的 DEBNAS_VERSION（与 update 的防降级判断一致）
  _REL_INSTALLED_TAG=$(installer_marker_get "$install_dir" "tag")
  if [[ -z "$_REL_INSTALLED_TAG" ]] && installer_valid_tag "${DEBNAS_VERSION:-}"; then
    _REL_INSTALLED_TAG="$DEBNAS_VERSION"
  fi
  tag=$(installer_latest_tag "$region" "$workdir" "$transport") || rc=$?
  if [[ "$rc" -ne 0 ]]; then
    # 2=版本号缺失/非法，1=根本取不到（网络不可达/尚未发布）
    if [[ "$rc" -eq 2 ]]; then
      _REL_ERROR="invalid"
    else
      _REL_ERROR="unavailable"
    fi
    return 2
  fi
  _REL_LATEST_TAG="$tag"
  [[ "$tag" == "$_REL_INSTALLED_TAG" ]] && return 0
  if [[ -n "$_REL_INSTALLED_TAG" ]] && installer_version_lt "$tag" "$_REL_INSTALLED_TAG"; then
    # 远端低于本地：指针回放或维护者回退版本，按异常处理，不能当成"可升级"
    _REL_ERROR="older"
    return 2
  fi
  return 1
}

# 版本检测失败原因的说明（stdout 一行），供 debnas check-update 与菜单共用，避免两处措辞分叉
# 参数：$1 - _REL_ERROR  $2 - 远端最新版本  $3 - 当前版本
release_check_error_text() {
  case "${1:-}" in
    invalid)
      printf '%s\n' "发布平台返回的最新版本不是正式版或格式非法，拒绝自动更新"
      ;;
    older)
      printf '%s\n' "远端版本 ${2:-未知} 低于当前版本 ${3:-未知}（可能是旧版本信息），未计为可更新"
      ;;
    *)
      printf '%s\n' "无法获取最新版本号（网络不可达，或维护者尚未发布版本）"
      ;;
  esac
}

# 面向普通用户的一句话结论（菜单「检查脚本更新」使用）：不展开内部原因
# 参数：$1 - _REL_ERROR
release_check_user_text() {
  case "${1:-}" in
    invalid)
      printf '%s\n' "检查更新失败：更新信息格式异常，为安全起见已停止"
      ;;
    older)
      printf '%s\n' "当前已是最新可用版本"
      ;;
    *)
      printf '%s\n' "检查更新失败：暂时无法连接更新服务器，请稍后重试"
      ;;
  esac
}

# ==================== 首页"有新版本"提示缓存 ====================
# 菜单首屏不联网：读本地缓存（默认 6 小时有效），过期后由后台进程静默检查并写回，下次启动生效。
# 缓存文件每行 key=value：checked_at=<epoch> / latest=<tag> / state=newer|latest|error
readonly DEBNAS_UPDATE_CACHE="${DEBNAS_UPDATE_CACHE:-/var/lib/debnas/state/update-check}"
DEBNAS_UPDATE_CACHE_TTL="${DEBNAS_UPDATE_CACHE_TTL:-21600}"
[[ "$DEBNAS_UPDATE_CACHE_TTL" =~ ^[0-9]+$ ]] || DEBNAS_UPDATE_CACHE_TTL=21600
readonly DEBNAS_UPDATE_CACHE_TTL

# 读取缓存 → _UC_AT / _UC_LATEST / _UC_STATE；文件缺失或格式不对返回 1
update_check_cache_read() {
  _UC_AT=""
  _UC_LATEST=""
  _UC_STATE=""
  [[ -f "$DEBNAS_UPDATE_CACHE" ]] || return 1
  local key value
  while IFS='=' read -r key value; do
    case "$key" in
      checked_at) _UC_AT="$value" ;;
      latest)     _UC_LATEST="$value" ;;
      state)      _UC_STATE="$value" ;;
    esac
  done < "$DEBNAS_UPDATE_CACHE"
  [[ "${_UC_AT:-}" =~ ^[0-9]+$ ]]
}

# 缓存是否仍在有效期内（TTL 秒）
update_check_cache_fresh() {
  [[ "${_UC_AT:-}" =~ ^[0-9]+$ ]] || return 1
  local now
  now=$(date '+%s')
  (( now >= _UC_AT && now - _UC_AT < DEBNAS_UPDATE_CACHE_TTL ))
}

# 写缓存（同目录临时文件 + rename，避免读到半截内容）
# 参数：$1 - state（newer|latest|error）  $2 - 最新版本号
update_check_cache_write() {
  local state="$1" latest="${2:-}" dir tmp
  dir="${DEBNAS_UPDATE_CACHE%/*}"
  [[ -d "$dir" ]] || mkdir -p -- "$dir" 2>/dev/null || return 1
  tmp=$(mktemp "${DEBNAS_UPDATE_CACHE}.XXXXXX" 2>/dev/null) || return 1
  if ! printf 'checked_at=%s\nlatest=%s\nstate=%s\n' "$(date '+%s')" "$latest" "$state" > "$tmp" 2>/dev/null; then
    rm -f -- "$tmp"
    return 1
  fi
  chmod 644 -- "$tmp" 2>/dev/null || true
  mv -f -- "$tmp" "$DEBNAS_UPDATE_CACHE" 2>/dev/null || { rm -f -- "$tmp"; return 1; }
}

# 删除缓存：更新成功后调用，避免首页继续显示"有新版本"
update_check_cache_clear() {
  rm -f -- "$DEBNAS_UPDATE_CACHE" 2>/dev/null || true
}

# 检查并写缓存（供后台进程调用；不向终端输出）
# 参数：$1 - region  $2 - 安装目录
update_check_refresh_bg() {
  local region="$1" install_dir="$2" tmp rc=0 state="error"
  tmp=$(create_temp_dir "update-check") || return 1
  release_check_latest "$install_dir" "$tmp" "$region" || rc=$?
  rm -rf -- "${tmp:?}"
  case "$rc" in
    0) state="latest" ;;
    1) state="newer" ;;
  esac
  update_check_cache_write "$state" "${_REL_LATEST_TAG:-}"
}

# 启动后台检查（detached，不占终端）；已有检查在跑时直接返回
# 参数：$1 - region  $2 - 安装目录
update_check_spawn() {
  local region="$1" install_dir="$2" lock="${DEBNAS_UPDATE_CACHE}.lock"
  local root="${_DEBNAS_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
  [[ -d "${DEBNAS_UPDATE_CACHE%/*}" ]] || mkdir -p -- "${DEBNAS_UPDATE_CACHE%/*}" 2>/dev/null || return 0

  local -a detach=(setsid)
  command -v setsid &>/dev/null || detach=(env)
  # 子进程自己拿锁：拿不到说明已有检查在跑，直接退出。
  # 只取最新版本号，用短超时（5s × 1 次），网络不可达时尽快结束，不影响下次启动再试
  ( "${detach[@]}" bash -c '
      export DEBNAS_FETCH_TIMEOUT=5 DEBNAS_FETCH_TRIES=1
      source "$1/lib/bootstrap.sh" || exit 0
      exec 9>"$2" || exit 0
      flock -n 9 || exit 0
      update_check_refresh_bg "$3" "$4"
    ' _ "$root" "$lock" "$region" "$install_dir" </dev/null &>/dev/null & ) 2>/dev/null || true
  return 0
}

# ==================== 发布产物校验 ====================
# 校验逻辑的唯一实现在下方 DEBNAS-RELEASE-VERIFY 区块；install.sh 内的副本由
# tools/release.sh（--bump / --sync-verify）从这里同步生成，
# tests/unit/lib/test-release-sync.bats 断言两份区块逐字一致。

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

# 发布公钥相关函数已随 T0 平台信任模式移除；发布产物只校验 SHA256SUMS。

# 验证发布产物（参数与返回值见 release_verify）
installer_verify_release() {
  release_verify "$@"
}

# 解压仓库压缩包（实现见 DEBNAS-DOWNLOAD 区块的 release_extract）
# 参数：$1 - tarball 路径
#       $2 - 解压目标目录
# 返回：0 成功，1 失败
installer_extract() {
  if ! release_extract "$1" "$2"; then
    log_error "解压失败"
    return 1
  fi
  return 0
}

# 部署文件到安装目录（覆盖代码文件，保留配置和状态）
# 参数：$1 - 解压源目录
#       $2 - 安装目标目录
# 返回：0 成功，1 失败
# 说明：实现见下方 DEBNAS-DEPLOY 区块的 deploy_tree（与 install.sh 共用，整树替换、可回滚）
installer_deploy() {
  deploy_tree "$@"
}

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
