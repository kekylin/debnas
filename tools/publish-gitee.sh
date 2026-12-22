#!/usr/bin/env bash
# tools/publish-gitee.sh — 把发布附件同步到 Gitee 发行版（维护者/CI 使用，不随安装部署）
#
# 用法:
#   bash tools/publish-gitee.sh --tag <tag> --dist-dir <dir> [--body-file <file>]
#       [--prerelease true|false] [--push-tag] [--dry-run]
#   bash tools/publish-gitee.sh --push-main [--dry-run]
#
# 环境变量:
#   GITEE_TOKEN     真实发布/推送时必填；Gitee 私人令牌，需 projects 读写权限
#   GITEE_USERNAME  可选，HTTPS 推送用户名，默认等于 GITEE_OWNER
#   GITEE_OWNER     可选，默认 kekylin
#   GITEE_REPO      可选，默认 debnas
#   GITEE_API       可选，默认 https://gitee.com/api/v5
#   GITEE_GIT_BASE  可选，默认 https://gitee.com
#
# 说明:
#   - release 模式：校验本地 3 个附件 → 推送 tag（可选）→ 创建/复用发行版
#     → 删除同名旧附件 → 上传 → 从 Gitee 下载并校验 SHA256SUMS。
#   - main 模式：把当前 HEAD 快进推送到 Gitee main；Gitee main 分叉时直接失败，绝不 force push。
#   - 只使用 bash、curl、jq、git、coreutils；不引入 Python/Node。
#   - 附件上限 100 MB（Gitee 限制），发布前检查。
#   - --dry-run 只做本地校验并打印计划，不联网、不需要 token。

set -euo pipefail
IFS=$'\n\t'

GITEE_OWNER="${GITEE_OWNER:-kekylin}"
GITEE_REPO="${GITEE_REPO:-debnas}"
GITEE_API="${GITEE_API:-https://gitee.com/api/v5}"
GITEE_GIT_BASE="${GITEE_GIT_BASE:-https://gitee.com}"
GITEE_API="${GITEE_API%/}"
GITEE_GIT_BASE="${GITEE_GIT_BASE%/}"
GITEE_USERNAME="${GITEE_USERNAME:-$GITEE_OWNER}"

MODE="release"
TAG=""
DIST_DIR=""
BODY_FILE=""
PRERELEASE="false"
PUSH_TAG=0
DRY_RUN=0

TMP_DIR=""
cleanup() {
  if [[ -n "$TMP_DIR" && -d "$TMP_DIR" ]]; then
    rm -rf -- "${TMP_DIR:?}"
  fi
}
trap cleanup EXIT

_msg()  { printf "[%s] %s\n" "$1" "$2" >&2; }
info()  { _msg "INFO" "$1"; }
ok()    { _msg "OK" "$1"; }
warn()  { _msg "WARNING" "$1"; }
die()   { _msg "FAIL" "$1"; exit 1; }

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

# 在临时目录中创建文件
_tmp_file() {
  [[ -n "$TMP_DIR" ]] || die "内部错误：临时目录未初始化"
  mktemp "${TMP_DIR}/$1.XXXXXX"
}

# 把认证头写入受限的 curl 配置文件，避免 token 出现在进程命令行中
# 参数：$1 - 配置文件路径（位于已 chmod 700 的 TMP_DIR 下）
_write_auth_config() {
  local cfg="$1"
  [[ -n "${GITEE_TOKEN:-}" ]] || die "缺少 GITEE_TOKEN"
  if [[ "$GITEE_TOKEN" == *$'\n'* || "$GITEE_TOKEN" == *$'\r'* \
    || "$GITEE_TOKEN" == *'"'* || "$GITEE_TOKEN" == *'\\'* ]]; then
    die "GITEE_TOKEN 含不支持的引号、反斜杠或换行字符"
  fi
  chmod 600 -- "$cfg" || die "无法收紧 curl 配置文件权限: ${cfg}"
  printf 'header = "Authorization: token %s"\n' "$GITEE_TOKEN" > "$cfg" \
    || die "无法写入 curl 认证配置"
}

# 带鉴权的 API 请求
# 参数：$1 - 方法  $2 - 路径  $3 - 输出文件  [$4 - JSON 数据文件]
# 输出：HTTP 状态码
_api_request() {
  local method="$1" path="$2" out="$3" data="${4:-}"
  local auth_cfg=""
  auth_cfg=$(_tmp_file auth) || return 1
  _write_auth_config "$auth_cfg" || return 1
  local -a args=(
    --silent --show-error --location
    --max-time 60
    -X "$method"
    --config "$auth_cfg"
    -H "Accept: application/json"
    -o "$out"
    -w '%{http_code}'
  )
  # 只对幂等的 GET 重试；POST/PUT 重试可能重复创建发布版或附件
  if [[ "$method" == "GET" ]]; then
    args+=(--retry 3 --retry-delay 2 --retry-connrefused)
  fi
  if [[ -n "$data" ]]; then
    args+=(-H "Content-Type: application/json" --data-binary "@${data}")
  fi
  curl "${args[@]}" "${GITEE_API}${path}" || return 1
}

# GET 并把 2xx 响应写入输出文件；404 返回 1，其余非 2xx 直接失败
# 参数：$1 - 路径  $2 - 输出文件
_api_get_allow_404() {
  local path="$1" out="$2" code
  code=$(_api_request GET "$path" "$out") || die "Gitee API 请求失败: GET ${path}"
  case "$code" in
    200|201) return 0 ;;
    404) return 1 ;;
    *) die "Gitee API GET ${path} 返回 HTTP ${code}: $(cat "$out" 2>/dev/null || true)" ;;
  esac
}

# POST/PATCH JSON；要求 200/201
_api_write() {
  local method="$1" path="$2" data="$3" out code
  out=$(_tmp_file response)
  code=$(_api_request "$method" "$path" "$out" "$data") || die "Gitee API 请求失败: ${method} ${path}"
  case "$code" in
    200|201) cat "$out" ;;
    *) die "Gitee API ${method} ${path} 返回 HTTP ${code}: $(cat "$out" 2>/dev/null || true)" ;;
  esac
}

# 删除附件：接受 200/202/204，不让单个删除失败终止整个重发流程。
# 参数：$1 - API 路径
# 返回：0 成功，1 请求/状态码失败（响应正文输出到 stderr）
_api_delete() {
  local path="$1" out="" code=""
  out=$(_tmp_file response) || return 1
  code=$(_api_request DELETE "$path" "$out") || return 1
  case "$code" in
    200|202|204) return 0 ;;
    *)
      cat -- "$out" 2>/dev/null >&2 || true
      return 1
      ;;
  esac
}

# 通过 GIT_ASKPASS 提供 token，避免把 token 放进 URL/命令行
# 参数：$@ - git 参数
_git_auth() {
  local ask rc=0
  ask=$(_tmp_file askpass)
  chmod 700 "$ask"
  printf '#!/bin/sh\ncase "$1" in *sername*) printf "%%s\\n" "$GITEE_USERNAME" ;; *) printf "%%s\\n" "$GITEE_TOKEN" ;; esac\n' > "$ask"
  if GIT_TERMINAL_PROMPT=0 GIT_ASKPASS="$ask" git "$@"; then
    rc=0
  else
    rc=$?
  fi
  rm -f -- "$ask"
  return "$rc"
}

_gitee_git_url() {
  printf 'https://%s@%s/%s/%s.git' "$GITEE_USERNAME" "${GITEE_GIT_BASE#https://}" "$GITEE_OWNER" "$GITEE_REPO"
}

# 推送 tag；远端已有同名 tag 时要求指向同一 commit
push_tag() {
  local url local_sha local_tag remote_peeled remote_tag
  url=$(_gitee_git_url)
  local_sha=$(git rev-parse "${TAG}^{commit}")
  local_tag=$(git rev-parse "refs/tags/${TAG}")
  remote_peeled=$(_git_auth ls-remote "$url" "refs/tags/${TAG}^{}" 2>/dev/null | awk '{print $1}' | head -n 1) || true
  remote_tag=$(_git_auth ls-remote "$url" "refs/tags/${TAG}" 2>/dev/null | awk '{print $1}' | head -n 1) || true
  if [[ -n "$remote_peeled" ]]; then
    [[ "$remote_peeled" == "$local_sha" ]] || die "Gitee tag ${TAG} 指向 ${remote_peeled}，本地为 ${local_sha}；请先人工核对"
    info "Gitee tag ${TAG} 已存在且指向 ${local_sha}"
    return 0
  fi
  if [[ -n "$remote_tag" ]]; then
    [[ "$remote_tag" == "$local_sha" || "$remote_tag" == "$local_tag" ]] \
      || die "Gitee tag ${TAG} 指向 ${remote_tag}，本地 commit ${local_sha} / tag ${local_tag}；请先人工核对"
    info "Gitee tag ${TAG} 已存在且与本 tag 一致"
    return 0
  fi
  info "推送 tag ${TAG} 到 Gitee"
  _git_auth push "$url" "refs/tags/${TAG}:refs/tags/${TAG}" || die "推送 tag ${TAG} 到 Gitee 失败"
}

# 快进推送当前 HEAD 到 Gitee main
push_main() {
  local url
  url=$(_gitee_git_url)
  info "检查 Gitee main 与本地 HEAD 的关系"
  if _git_auth fetch --no-tags "$url" "main:refs/remotes/gitee/main" 2>/dev/null; then
    if ! git merge-base --is-ancestor refs/remotes/gitee/main HEAD; then
      die "Gitee main 与本地 main 分叉，拒绝 force push；请先人工同步"
    fi
  else
    warn "Gitee main 不存在或无法读取，将尝试直接推送"
  fi
  info "快进推送 main 到 Gitee"
  _git_auth push "$url" "HEAD:refs/heads/main" || die "推送 main 到 Gitee 失败"
}

# 从 Gitee 下载附件并复核 SHA256SUMS
verify_downloads() {
  local base="$1" name attempt
  local dir="${TMP_DIR}/download"
  mkdir -p "$dir"
  for name in "${ASSETS[@]}"; do
    for attempt in 1 2 3 4 5; do
      if curl --fail --silent --show-error --location \
          --retry 2 --retry-delay 2 --retry-connrefused --max-time 60 \
          "${base}/${name}" -o "${dir}/${name}"; then
        break
      fi
      if (( attempt == 5 )); then
        die "Gitee 附件下载失败: ${name}"
      fi
      sleep 3
    done
  done
  (cd "$dir" && sha256sum --check --strict --status SHA256SUMS) || die "Gitee 下载物 SHA256SUMS 校验失败"
  cmp -s "${DIST_DIR}/SHA256SUMS" "${dir}/SHA256SUMS" || die "Gitee SHA256SUMS 与本地不一致"
  ok "Gitee 下载核验通过（${#ASSETS[@]} 个附件）"
}

# ==================== release 模式 ====================

publish_release() {
  local tag="$1" dist="$2" body_file="$3" pre="$4"
  valid_tag "$tag" || die "非法的 tag: ${tag}"
  [[ -d "$dist" ]] || die "发布目录不存在: ${dist}"

  local name="debnas-${tag}.tar.gz"
  ASSETS=("$name" "install.sh" "SHA256SUMS")
  local f size
  for f in "${ASSETS[@]}"; do
    [[ -s "${dist}/${f}" ]] || die "缺少发布附件: ${dist}/${f}"
    size=$(stat -c %s "${dist}/${f}" 2>/dev/null || echo 0)
    (( size > 0 && size <= 104857600 )) || die "附件大小异常（Gitee 上限 100 MB）: ${f} (${size} bytes)"
  done
  (cd "$dist" && sha256sum --check --strict --status SHA256SUMS) || die "本地 SHA256SUMS 校验失败"

  if (( DRY_RUN )); then
    if (( PUSH_TAG )); then
      info "DRY-RUN：将检查/推送 tag ${tag} 到 Gitee"
    fi
    info "DRY-RUN：将创建/复用 Gitee 发行版 ${tag}（prerelease=${pre}）"
    info "DRY-RUN：将上传 ${ASSETS[*]}"
    info "DRY-RUN：将从 Gitee 下载并校验 SHA256SUMS"
    return 0
  fi

  [[ -n "${GITEE_TOKEN:-}" ]] || die "缺少 GITEE_TOKEN"
  need_cmd curl jq git sha256sum cmp stat
  if (( PUSH_TAG )); then
    push_tag
  fi

  local body="DebNAS ${tag} 发布"
  if [[ -n "$body_file" ]]; then
    [[ -s "$body_file" ]] || die "发布说明文件为空: ${body_file}"
    body=$(cat "$body_file")
  fi

  local sha release_id="" out code data
  sha=$(git rev-parse "${tag}^{commit}")
  out=$(_tmp_file release)
  data=$(_tmp_file release.json)

  # Gitee 查询不存在的发行版时返回 HTTP 200 + null（而非 404），按不存在处理
  if _api_get_allow_404 "/repos/${GITEE_OWNER}/${GITEE_REPO}/releases/tags/${tag}" "$out"; then
    release_id=$(jq -r '.id // empty' "$out" 2>/dev/null || true)
  fi
  if [[ -n "$release_id" ]]; then
    info "复用 Gitee 发行版 ${tag}（id=${release_id}）"
    jq -n --arg tag "$tag" --arg name "$tag" --arg body "$body" --argjson prerelease "$pre" \
      '{tag_name:$tag, name:$name, body:$body, prerelease:$prerelease}' > "$data"
    local patch_out patch_code
    patch_out=$(_tmp_file patch)
    patch_code=$(_api_request PATCH "/repos/${GITEE_OWNER}/${GITEE_REPO}/releases/${release_id}" "$patch_out" "$data") || patch_code=0
    case "$patch_code" in
      200|201) info "已更新 Gitee 发行版说明" ;;
      *) warn "Gitee 发行版说明更新失败（HTTP ${patch_code}：$(tr '\n' ' ' < "$patch_out" 2>/dev/null | head -c 200)，继续上传附件）" ;;
    esac
  else
    jq -n --arg tag "$tag" --arg name "$tag" --arg body "$body" \
      --arg target "$sha" --argjson prerelease "$pre" \
      '{tag_name:$tag, name:$name, body:$body, target_commitish:$target, prerelease:$prerelease}' > "$data"
    info "创建 Gitee 发行版 ${tag}（prerelease=${pre}）"
    out=$(_api_write POST "/repos/${GITEE_OWNER}/${GITEE_REPO}/releases" "$data")
    release_id=$(jq -r '.id // empty' <<<"$out")
    [[ -n "$release_id" ]] || die "Gitee 创建发行版成功但响应中没有 id"
  fi

  # 列出现有附件，删除同名旧附件
  out=$(_tmp_file attach)
  _api_get_allow_404 "/repos/${GITEE_OWNER}/${GITEE_REPO}/releases/${release_id}/attach_files?per_page=100" "$out" || true
  local existing
  existing=$(jq -r 'if type == "array" then .[] else (.attach_files // [])[] end | "\(.id)\t\(.name)"' "$out" 2>/dev/null || true)
  local aid aname
  for f in "${ASSETS[@]}"; do
    while IFS=$'\t' read -r aid aname; do
      [[ -n "$aid" && "$aname" == "$f" ]] || continue
      info "删除 Gitee 旧附件 ${f}（id=${aid}）"
      _api_delete "/repos/${GITEE_OWNER}/${GITEE_REPO}/releases/${release_id}/attach_files/${aid}" \
        || warn "删除旧附件 ${f} 失败，继续尝试上传"
    done <<<"$existing"
  done

  # 上传附件
  local -a upload_args
  local upload_auth=""
  upload_auth=$(_tmp_file upload-auth) || die "无法创建上传认证配置"
  _write_auth_config "$upload_auth"
  for f in "${ASSETS[@]}"; do
    info "上传 ${f} 到 Gitee"
    upload_args=(
      --silent --show-error --location
      --max-time 300
      -X POST
      --config "$upload_auth"
      -H "Accept: application/json"
      -F "file=@${dist}/${f}"
      -o "$(_tmp_file upload)"
      -w '%{http_code}'
    )
    code=$(curl "${upload_args[@]}" "${GITEE_API}/repos/${GITEE_OWNER}/${GITEE_REPO}/releases/${release_id}/attach_files") \
      || die "上传 ${f} 失败"
    case "$code" in
      200|201) ;;
      *) die "上传 ${f} 返回 HTTP ${code}" ;;
    esac
  done

  # 下载核验（Gitee 附件可能有短暂延迟，重试由 curl --retry 覆盖）
  verify_downloads "https://gitee.com/${GITEE_OWNER}/${GITEE_REPO}/releases/download/${tag}"
  ok "Gitee 发行版 ${tag} 发布完成"
}

# ==================== 入口 ====================

main() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --tag)
        [[ $# -ge 2 ]] || die "--tag 需要参数"
        TAG="$2"; shift 2 ;;
      --dist-dir)
        [[ $# -ge 2 ]] || die "--dist-dir 需要参数"
        DIST_DIR="$2"; shift 2 ;;
      --body-file)
        [[ $# -ge 2 ]] || die "--body-file 需要参数"
        BODY_FILE="$2"; shift 2 ;;
      --prerelease)
        [[ $# -ge 2 ]] || die "--prerelease 需要参数"
        case "$2" in
          true|false) PRERELEASE="$2" ;;
          *) die "--prerelease 只接受 true 或 false" ;;
        esac
        shift 2 ;;
      --push-tag)
        PUSH_TAG=1; shift ;;
      --push-main)
        MODE="main"; shift ;;
      --dry-run)
        DRY_RUN=1; shift ;;
      --help|-h)
        usage; exit 0 ;;
      *)
        die "未知参数: $1" ;;
    esac
  done

  need_cmd git sha256sum cmp stat
  TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/debnas-gitee.XXXXXX")
  chmod 700 "$TMP_DIR"

  case "$MODE" in
    main)
      if (( DRY_RUN )); then
        info "DRY-RUN：将快进推送 HEAD 到 Gitee main"
        return 0
      fi
      [[ -n "${GITEE_TOKEN:-}" ]] || die "缺少 GITEE_TOKEN"
      need_cmd curl jq
      push_main
      ok "Gitee main 已更新"
      ;;
    release)
      [[ -n "$TAG" ]] || die "release 模式需要 --tag"
      [[ -n "$DIST_DIR" ]] || die "release 模式需要 --dist-dir"
      publish_release "$TAG" "$DIST_DIR" "$BODY_FILE" "$PRERELEASE"
      ;;
  esac
}

main "$@"
