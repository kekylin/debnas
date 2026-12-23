#!/usr/bin/env bash
# tools/release.sh — DebNAS 发布脚本（维护者使用，不随安装部署）
#
# 用法:
#   bash tools/release.sh --bump <tag>             # tag 提交：install.sh 设为 pinned + tag，args.sh/README 同步
#   bash tools/release.sh --channel latest <tag>   # main 提交：install.sh 设为 latest + 回退 <tag>，README 指向 main（发布收尾任务自动调用）
#   bash tools/release.sh --sync-verify            # 把 lib/system/installer.sh 的共用区块同步到 install.sh
#   bash tools/release.sh --sync-download          # 同上（下载/解压区块）；两个参数同步全部共用区块
#   bash tools/release.sh --is-newer <tag> <current>  # 仅比较两个正式版本，前者更高返回 0
#   bash tools/release.sh <tag>                    # 构建发布产物到 dist/<tag>/ 并自检；正式版生成 LATEST
#
# 发布前可选检查（维护者本地）:
#   bash tools/check-docs.sh                       # 核对 docs/ 中的模块/库/测试计数与实际一致
#
# 共用代码单一来源：lib/system/installer.sh 中的 DEBNAS-RELEASE-VERIFY（SHA256 校验）、
#   DEBNAS-DOWNLOAD（下载与解压）与 DEBNAS-DEPLOY（安装目录整树替换 + 更新锁 + 全局命令包装脚本）区块；
#   install.sh 必须自包含，其中的同名区块由 --bump / --channel / --sync-verify / --sync-download 同步生成，
#   构建发布时检查 tag 内两份是否一致。
#
# 版本通道：
#   pinned = tag 内 install.sh，固定安装 DEBNAS_RELEASE_TAG；
#   latest = main 分支 install.sh，优先读取签名无关的纯文本 LATEST，失败时回退到 DEBNAS_RELEASE_TAG。
#
# 版本指针：仓库根的 LATEST（一行 tag，纯文本，不签名）。debnas update 从 main 分支 raw 地址取它，
#   与已安装版本比较；取不到时回退读 main 分支 install.sh 的 DEBNAS_RELEASE_TAG（只升不降）。
#   LATEST 不进发布包（.gitattributes export-ignore）：tag 打出来时仓库里的 LATEST 还是上一个版本。
#
# T0 平台信任模式：不生成 GPG 签名。发布产物只有 3 个：
#   debnas-<tag>.tar.gz、install.sh、SHA256SUMS。
#   信任边界是 HTTPS 与 GitHub/Gitee 账号及 Release 附件安全；发布后必须在两个平台上传同一组附件，
#   并核验两端 SHA256SUMS 一致。
#
# ==================== 每次发布（Actions 主流程） ====================
# Release 以 GitHub Actions 的 release.yml 为唯一自动发布入口：
# 1. 更新外置变更日志 ../debnas-internal-docs/docs/CHANGELOG.md；在维护者本地运行外置测试 ../debnas-internal-docs/tests/check.sh；
#    在 Debian 12/13 VM 上验证安装流程。
# 2. 把外置 CHANGELOG 的 [未发布] 改为 [vX.Y.Z] — YYYY-MM-DD。
# 3. 改 tag 提交的版本并打附注 tag（先改再打）：
#      bash tools/release.sh --bump vX.Y.Z
#      git commit -am "chore(release): vX.Y.Z"
#      git tag -a vX.Y.Z -m "vX.Y.Z"
# 4. 推送 tag 后，release.yml 自动执行完整门禁、构建 3 个产物、发布
#    GitHub/Gitee、双平台下载核验；正式版再由收尾任务在同一提交中更新 LATEST、
#    执行 tools/release.sh --channel latest <tag> 把 main 切为 latest 通道（带 [skip ci]），
#    并快进推送 Gitee main。收尾只升不降且幂等，重跑不会产生额外提交。
#    不要同时手工创建同名 Release、上传附件、提交 LATEST 或切 main 通道，以免与工作流竞争。
# 5. 本地 bash tools/release.sh <tag> 仅用于预览/自检（产物在 dist/<tag>/）；
#    它生成的 LATEST 不应手工推送代替工作流的受保护更新。
# 6. 仅在需要人工修复 main 通道时，才手工执行 --channel latest 并提交推送。
#    预发布版本（任何带后缀的 tag）不生成 LATEST，也不更新 main 通道。
#
# ==================== 预发布 ====================
# 预发布 tag（如 v1.0.0-rc.1）同样用 --bump + 附注 tag 构建；它不生成 LATEST，
# 测试者用 --tag 或 tag 下的 install.sh 安装。main 的 latest 通道保持上一个正式版。

set -euo pipefail
IFS=$'\n\t'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
INSTALL_SH="${REPO_ROOT}/install.sh"
README_MD="${REPO_ROOT}/README.md"
ARGS_SH="${REPO_ROOT}/lib/system/args.sh"
LATEST_FILE="${REPO_ROOT}/LATEST"
LIB_INSTALLER="${REPO_ROOT}/lib/system/installer.sh"

_msg()  { printf "[%s] %s\n" "$1" "$2" >&2; }
info()  { _msg "INFO" "$1"; }
ok()    { _msg "OK" "$1"; }
warn()  { _msg "WARNING" "$1"; }
die()   { _msg "FAIL" "$1"; exit 1; }

_TMP=""
_TMP_FILES=()
cleanup() {
  local f
  if (( ${#_TMP_FILES[@]} )); then
    for f in "${_TMP_FILES[@]}"; do
      if [[ -n "$f" && -f "$f" ]]; then
        rm -f -- "$f" || true
      fi
    done
  fi
  if [[ -n "$_TMP" && -d "$_TMP" ]]; then
    rm -rf -- "${_TMP:?}"
  fi
}
trap cleanup EXIT

make_tmp() {
  _TMP=$(mktemp -d "${TMPDIR:-/tmp}/debnas-release.XXXXXX")
  chmod 700 "$_TMP"
}

# 原子替换文件：先写同目录临时文件（保留目标权限），成功后 mv -f 覆盖。
# 写入/mv 失败时目标文件保持原样，临时文件由 EXIT trap 清理。
# 参数：$1 - 目标文件  $2 - 内容来源文件
replace_file_atomic() {
  local target="$1" src="$2" dir base tmp
  dir=$(dirname -- "$target")
  base=$(basename -- "$target")
  tmp=$(mktemp "${dir}/.${base}.XXXXXX") || die "无法在 ${dir} 创建临时文件"
  _TMP_FILES+=("$tmp")
  cat -- "$src" > "$tmp" || die "写入临时文件失败: ${tmp}"
  if [[ -f "$target" ]]; then
    chmod --reference="$target" "$tmp" 2>/dev/null || chmod 755 "$tmp"
  else
    chmod 755 "$tmp"
  fi
  mv -f -- "$tmp" "$target" || die "替换 ${target} 失败"
}

need_cmd() {
  local c
  for c in "$@"; do
    command -v "$c" &>/dev/null || die "缺少命令: ${c}"
  done
}

valid_tag() {
  [[ "${1:-}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$ ]]
}

usage() {
  awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "${BASH_SOURCE[0]}"
}

# ==================== 共用区块同步（--sync-verify / --sync-download） ====================
# install.sh 必须自包含，其中与 lib/system/installer.sh 共用的代码以区块形式内嵌：
#   DEBNAS-RELEASE-VERIFY  SHA256SUMS 校验
#   DEBNAS-DOWNLOAD        下载与解压
#   DEBNAS-DEPLOY          安装目录整树替换（暂存 → 切换 → 回滚）与更新锁
SHARED_BLOCKS=(DEBNAS-RELEASE-VERIFY DEBNAS-DOWNLOAD DEBNAS-DEPLOY)

# 输出文件中某区块（含起止标记行；标记行之后的说明文字不计入比较）
# 参数：$1 - 文件  $2 - 区块名（默认 DEBNAS-RELEASE-VERIFY）
extract_verify_block() {
  local name="${2:-DEBNAS-RELEASE-VERIFY}"
  awk -v mb="# >>> ${name}-BEGIN" -v me="# <<< ${name}-END" '
    index($0, mb) == 1 { p = 1; print mb; next }
    index($0, me) == 1 { if (p) print me; p = 0; next }
    p { print }' "$1"
}

# 检查文件中起止标记各恰好一个
check_verify_marks() {
  local name="${3:-DEBNAS-RELEASE-VERIFY}" n_begin n_end
  n_begin=$(grep -c "^# >>> ${name}-BEGIN" "$1" || true)
  n_end=$(grep -c "^# <<< ${name}-END" "$1" || true)
  [[ "$n_begin" -eq 1 && "$n_end" -eq 1 ]] || die "$2 中 ${name} 区块标记应各有 1 个（起 ${n_begin}，止 ${n_end}）"
}

# 用 lib/system/installer.sh 的各共用区块替换 install.sh 中的同名区块（内容相同则不写）
sync_verify_block() {
  need_cmd awk cmp mktemp
  [[ -f "$LIB_INSTALLER" ]] || die "找不到 ${LIB_INSTALLER}（共用区块的单一来源）"
  local name
  for name in "${SHARED_BLOCKS[@]}"; do
    check_verify_marks "$LIB_INSTALLER" "lib/system/installer.sh" "$name"
    check_verify_marks "$INSTALL_SH" "install.sh" "$name"
  done
  local tmpd block new_install cur
  tmpd=$(mktemp -d "${TMPDIR:-/tmp}/debnas-sync.XXXXXX")
  block="${tmpd}/block"
  new_install="${tmpd}/install.sh"
  cur="${tmpd}/cur.sh"
  cp -- "$INSTALL_SH" "$cur"
  for name in "${SHARED_BLOCKS[@]}"; do
    awk -v mb="# >>> ${name}-BEGIN" -v me="# <<< ${name}-END" '
      index($0, mb) == 1 { p = 1 }
      p { print }
      index($0, me) == 1 { p = 0 }' "$LIB_INSTALLER" > "$block"
    awk -v bf="$block" -v mb="# >>> ${name}-BEGIN" -v me="# <<< ${name}-END" '
      index($0, mb) == 1 { while ((getline l < bf) > 0) print l; close(bf); skip = 1; next }
      index($0, me) == 1 && skip { skip = 0; next }
      !skip { print }' "$cur" > "$new_install"
    cp -- "$new_install" "$cur"
  done
  if ! bash -n "$new_install"; then
    rm -rf -- "${tmpd:?}"
    die "同步后的 install.sh 语法错误，未写入"
  fi
  if cmp -s "$new_install" "$INSTALL_SH"; then
    rm -rf -- "${tmpd:?}"
    info "install.sh 共用区块（SHA256 校验 + 下载 + 部署）已与 lib/system/installer.sh 一致"
    return 0
  fi
  replace_file_atomic "$INSTALL_SH" "$new_install"
  rm -rf -- "${tmpd:?}"
  ok "已把 lib/system/installer.sh 的共用区块（SHA256 校验 + 下载 + 部署）同步到 install.sh"
}

# ==================== 版本写入（--bump / --channel） ====================

# 设置 install.sh 的发布通道与固定/回退 tag
# 参数：$1 - tag  $2 - channel（pinned|latest）
set_install_channel() {
  local tag="$1" channel="$2"
  grep -q '^readonly DEBNAS_RELEASE_CHANNEL="[^"]*"$' "$INSTALL_SH" || die "install.sh 中找不到 DEBNAS_RELEASE_CHANNEL 常量"
  sed -i "s/^readonly DEBNAS_RELEASE_CHANNEL=\"[^\"]*\"$/readonly DEBNAS_RELEASE_CHANNEL=\"${channel}\"/" "$INSTALL_SH"
  grep -q "^readonly DEBNAS_RELEASE_CHANNEL=\"${channel}\"$" "$INSTALL_SH" || die "更新 DEBNAS_RELEASE_CHANNEL 失败"
  grep -q '^readonly DEBNAS_RELEASE_TAG="[^"]*"$' "$INSTALL_SH" || die "install.sh 中找不到 DEBNAS_RELEASE_TAG 常量"
  sed -i "s/^readonly DEBNAS_RELEASE_TAG=\"[^\"]*\"$/readonly DEBNAS_RELEASE_TAG=\"${tag}\"/" "$INSTALL_SH"
  grep -q "^readonly DEBNAS_RELEASE_TAG=\"${tag}\"$" "$INSTALL_SH" || die "更新 DEBNAS_RELEASE_TAG 失败"
}

# 设置代码版本号（debnas --version、迁移、update 缺少 RELEASE 标记时的防降级基准）
set_args_version() {
  local tag="$1"
  grep -q '^readonly DEBNAS_VERSION="${DEBNAS_VERSION:-[^"]*}"$' "$ARGS_SH" || die "lib/system/args.sh 中找不到 DEBNAS_VERSION 常量"
  sed -i "s/^readonly DEBNAS_VERSION=\"\${DEBNAS_VERSION:-[^\"]*}\"$/readonly DEBNAS_VERSION=\"\${DEBNAS_VERSION:-${tag}}\"/" "$ARGS_SH"
  grep -q "^readonly DEBNAS_VERSION=\"\${DEBNAS_VERSION:-${tag}}\"$" "$ARGS_SH" || die "更新 DEBNAS_VERSION 失败"
}

# 把 README 的 raw 安装地址改为指定 tag 或 main
set_readme_urls() {
  local target="$1"
  [[ -f "$README_MD" ]] || return 0
  sed -i -E "s#((gitee|github)\.com/kekylin/debnas/raw/)[^/ ]+/install\.sh#\1${target}/install.sh#g" "$README_MD"
}

# tag 提交：pinned 通道 + 版本号 + README tag 地址
bump_tag() {
  local tag="${1:-}"
  valid_tag "$tag" || die "非法的 tag: ${tag}"
  sync_verify_block
  set_install_channel "$tag" "pinned"
  set_args_version "$tag"
  set_readme_urls "$tag"
  ok "install.sh 已设为 pinned/${tag}；args.sh 的 DEBNAS_VERSION 与 README 安装命令已同步"
}

# main 提交：latest 通道 + 最近稳定版回退 + README main 地址
channel_latest() {
  local tag="${1:-}"
  valid_tag "$tag" || die "非法的 tag: ${tag}"
  sync_verify_block
  set_install_channel "$tag" "latest"
  set_args_version "$tag"
  set_readme_urls "main"
  ok "main 分支已设为 latest 通道，回退版本 ${tag}；README 安装命令指向 main"
}

# ==================== 版本指针 LATEST ====================

# 正式版本（v1.2.3 / 2026.11.0）；带 -rc1、~beta 等后缀的预发布版本不生成 LATEST
is_stable_tag() {
  [[ "${1:-}" =~ ^[vV]?[0-9]+(\.[0-9]+)*$ ]]
}

# $1 是否高于 $2（仅用于正式版本号）
_version_gt() {
  local a="${1#[vV]}" b="${2#[vV]}"
  [[ "$a" != "$b" ]] || return 1
  [[ "$(printf '%s\n%s\n' "$a" "$b" | sort -V | tail -n 1)" == "$a" ]]
}

# 生成纯文本 LATEST；已有更高版本时不动
write_latest() {
  local tag="$1" cur=""
  valid_tag "$tag" || die "非法的 tag: ${tag}"
  [[ -f "$LATEST_FILE" ]] && cur=$(head -n 1 "$LATEST_FILE")
  if [[ -n "$cur" && "$cur" != "$tag" ]] && ! _version_gt "$tag" "$cur"; then
    warn "LATEST 当前为 ${cur}，不低于 ${tag}，未改动"
    return 0
  fi
  printf '%s\n' "$tag" > "$LATEST_FILE"
  ok "已生成 LATEST（${tag}）"
}

# ==================== 构建发布 ====================

build_release() {
  local tag="${1:-}"
  valid_tag "$tag" || die "非法的 tag: ${tag}"
  need_cmd git tar sha256sum awk grep find sort cmp
  cd "$REPO_ROOT"
  git rev-parse --git-dir &>/dev/null || die "${REPO_ROOT} 不是 git 仓库"
  [[ -z "$(git status --porcelain -- . ':(exclude)LATEST')" ]] || die "工作区不干净，请先提交或暂存修改（git status）"
  git rev-parse -q --verify "refs/tags/${tag}" >/dev/null || die "tag 不存在: ${tag}"
  [[ "$(git cat-file -t "refs/tags/${tag}")" == "tag" ]] || die "${tag} 不是附注 tag（请用 git tag -a ${tag}）"

  make_tmp
  local tag_install="${_TMP}/install.sh" tag_lib="${_TMP}/installer.sh" tag_args="${_TMP}/args.sh"
  git show "${tag}:install.sh" > "$tag_install" || die "tag 中没有 install.sh"
  git show "${tag}:lib/system/installer.sh" > "$tag_lib" || die "tag 中没有 lib/system/installer.sh"
  git show "${tag}:lib/system/args.sh" > "$tag_args" || die "tag 中没有 lib/system/args.sh"

  # 共享区块：tag 内 install.sh 必须与 lib/system/installer.sh 一致
  local blk
  for blk in "${SHARED_BLOCKS[@]}"; do
    check_verify_marks "$tag_lib" "tag 内 lib/system/installer.sh" "$blk"
    check_verify_marks "$tag_install" "tag 内 install.sh" "$blk"
    if ! cmp -s <(extract_verify_block "$tag_lib" "$blk") <(extract_verify_block "$tag_install" "$blk"); then
      die "tag ${tag} 中 install.sh 的 ${blk} 区块与 lib/system/installer.sh 不一致：先 --sync-verify 并提交，再重新打 tag"
    fi
  done

  # tag 内 install.sh 必须是 pinned 且版本等于 tag；args.sh 版本也必须等于 tag
  local channel tagver argsver
  channel=$(sed -n 's/^readonly DEBNAS_RELEASE_CHANNEL="\([^"]*\)"$/\1/p' "$tag_install" | head -n 1)
  [[ "$channel" == "pinned" ]] || die "tag 内 install.sh 的 DEBNAS_RELEASE_CHANNEL 是 '${channel}'（应为 pinned）：先 --bump ${tag} 并提交，再重新打 tag"
  tagver=$(sed -n 's/^readonly DEBNAS_RELEASE_TAG="\([^"]*\)"$/\1/p' "$tag_install" | head -n 1)
  [[ "$tagver" == "$tag" ]] || die "tag 内 install.sh 的 DEBNAS_RELEASE_TAG 是 '${tagver}'（应为 ${tag}）：先 --bump ${tag} 并提交，再重新打 tag"
  argsver=$(sed -n 's/^readonly DEBNAS_VERSION="${DEBNAS_VERSION:-\([^"]*\)}"$/\1/p' "$tag_args" | head -n 1)
  [[ "$argsver" == "$tag" ]] || die "tag 内 lib/system/args.sh 的 DEBNAS_VERSION 是 '${argsver}'（应为 ${tag}）：先 --bump ${tag} 并提交，再重新打 tag"

  local outdir="${REPO_ROOT}/dist/${tag}"
  local name="debnas-${tag}.tar.gz"
  [[ ! -e "$outdir" ]] || die "${outdir} 已存在，请确认后手动删除再重试"
  mkdir -p "$outdir"

  info "生成 ${name}"
  # 强制 LF：Windows 下 core.autocrlf=true 会让 git archive 输出 CRLF，Linux 上 bash 会报 $'\r'
  git -c core.autocrlf=false archive --format=tar.gz --prefix=debnas/ -o "${outdir}/${name}" "$tag"

  # 归档内容检查
  local list
  list=$(tar -tzf "${outdir}/${name}")
  grep -qx 'debnas/bin/debnas' <<<"$list" || die "归档内容异常：缺少 debnas/bin/debnas"
  grep -qx 'debnas/install.sh' <<<"$list" || die "归档内容异常：缺少 debnas/install.sh"
  grep -qx 'debnas/lib/system/installer.sh' <<<"$list" || die "归档内容异常：缺少 debnas/lib/system/installer.sh"
  if grep -Eq '^debnas/(tests|tools|docs|\.github|keys)/|^debnas/(\.gitattributes|\.gitignore|CLAUDE\.md|LATEST|LATEST\.asc)$' <<<"$list"; then
    die "归档包含不应发布的路径（检查 .gitattributes 的 export-ignore）"
  fi

  # CRLF 门禁：解压后扫描脚本类文件
  local check_dir="${_TMP}/crlf" f bad=0
  mkdir -p "$check_dir"
  tar -xzf "${outdir}/${name}" -C "$check_dir" --no-same-owner
  while IFS= read -r -d '' f; do
    if grep -Uq $'\r' "$f"; then
      _msg "FAIL" "归档中的脚本含 CRLF: ${f#"$check_dir"/}"
      bad=1
    fi
  done < <(find "$check_dir" -type f \( -name '*.sh' -o -path '*/bin/*' -o -name 'install.sh' -o -path '*/config/*' \) -print0)
  (( bad == 0 )) || die "归档 CRLF 检查未通过（检查 .gitattributes 的 eol=lf 规则）"

  cp "$tag_install" "${outdir}/install.sh"
  chmod 755 "${outdir}/install.sh"
  (cd "$outdir" && sha256sum "$name" install.sh > SHA256SUMS)

  # 自检：用 tag 内 install.sh 的验证函数 + sha256sum 走一遍用户侧校验
  info "自检（SHA256SUMS）"
  local check="${_TMP}/selfcheck"
  mkdir -p "$check"
  cp "${outdir}/${name}" "${outdir}/install.sh" "${outdir}/SHA256SUMS" "$check/"
  if ! (cd "$check" && sha256sum --check --strict --status SHA256SUMS); then
    die "自检失败：SHA256SUMS 校验未通过"
  fi
  bash -c 'source "$1"; verify_release "$2" "$3"' _ "$tag_install" "$check" "$name" \
    || die "自检失败：产物无法通过 tag 内 install.sh 的验证"
  ok "自检通过"

  # 版本指针：正式版本生成 LATEST（工作区文件，待附件上传后再提交推送）
  if is_stable_tag "$tag"; then
    write_latest "$tag"
  else
    info "${tag} 是预发布版本，不生成 LATEST"
  fi

  cat >&2 <<EOF

========== 本地预览产物 ==========
$(ls -l "$outdir")

正式发布请提交并推送附注 tag，由 GitHub Actions 的 release.yml 自动完成：
门禁 → 构建 3 个附件 → GitHub/Gitee 发布 → 双平台下载核验 → 正式版收尾提交（LATEST + main 切为 latest 通道）并快进 Gitee main。
本地构建仅用于自检/预览；不要手工创建同名 Release、上传附件、推送 LATEST 或切 main 通道，以免与工作流竞争。
EOF
}

# ==================== 入口 ====================

main() {
  case "${1:-}" in
    --bump)
      [[ $# -eq 2 ]] || die "用法: tools/release.sh --bump <tag>"
      bump_tag "$2"
      ;;
    --channel)
      [[ $# -eq 3 && "$2" == "latest" ]] || die "用法: tools/release.sh --channel latest <tag>"
      channel_latest "$3"
      ;;
    --sync-verify|--sync-download)
      [[ $# -eq 1 ]] || die "用法: tools/release.sh ${1}"
      sync_verify_block
      ;;
    --is-newer)
      [[ $# -eq 3 ]] || die "用法: tools/release.sh --is-newer <candidate> <current>"
      [[ "${2:-}" =~ ^[vV]?[0-9]+(\.[0-9]+)*$ && "${3:-}" =~ ^[vV]?[0-9]+(\.[0-9]+)*$ ]] \
        || die "--is-newer 只接受正式版本号"
      _version_gt "$2" "$3"
      ;;
    --help|-h|"")
      usage
      ;;
    -*)
      die "未知参数: $1"
      ;;
    *)
      [[ $# -eq 1 ]] || die "用法: tools/release.sh <tag>"
      build_release "$1"
      ;;
  esac
}

main "$@"
