#!/bin/bash
# @module: sources
# @name: 配置软件源
# @category: 基础系统
# @depends:
# @ready_check: apt_source_ready
# @version: 1.3.0
# @order: 10
# @interactive: true
# 功能：配置 Debian 软件源（DEB822 格式）；一键部署/非交互自动探测，交互运行时直接选择镜像站并同步 docker.sources

set -euo pipefail
IFS=$'\n\t'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${SCRIPT_DIR}/lib/bootstrap.sh"

# ==================== 常量 ====================

# 软件源文件路径（由 lib/system/apt.sh 统一维护；变量本身可在测试中覆盖）
DEB822_PATH="$APT_DEB822_FILE"
TRADITIONAL_PATH="$APT_LEGACY_LIST_FILE"
# Docker CE 软件源与 debian.sources 同目录；测试可通过覆盖 DEB822_PATH 或此变量注入
DOCKER_822_PATH="${DEBNAS_APT_DOCKER_SOURCES_FILE:-${DEB822_PATH%/*}/docker.sources}"

# 自动探测最多尝试的候选数；每个候选先探测再写入，apt update 失败时换下一个
readonly SOURCES_MAX_ATTEMPTS=3

# 本次运行写入前的状态（apt update 失败时据此恢复，见 _sources_restore_backup）
_SOURCES_DEB822_EXISTED=0
_SOURCES_PRE_DEB822_TMP=""
# Docker 软件源本次运行前的状态（仅手动切换且存在生效 Docker 源时捕获）
_SOURCES_DOCKER_EXISTED=0
_SOURCES_PRE_DOCKER_TMP=""

# 记录当前软件源状态，供任何一步写入/刷新失败时恢复（自动与交互路径共用）。
_sources_capture_backup_state() {
  _SOURCES_DEB822_EXISTED=0
  _SOURCES_PRE_DEB822_TMP=""
  _SOURCES_DOCKER_EXISTED=0
  _SOURCES_PRE_DOCKER_TMP=""
  _APT_SOURCE_LEGACY_MOVED=0
  _APT_SOURCE_LEGACY_BAK=""
  if [[ -f "$DEB822_PATH" ]]; then
    _SOURCES_DEB822_EXISTED=1
    _SOURCES_PRE_DEB822_TMP=$(create_temp_file "sources-pre") || _SOURCES_PRE_DEB822_TMP=""
    if [[ -n "$_SOURCES_PRE_DEB822_TMP" ]]; then
      cp -a -- "$DEB822_PATH" "$_SOURCES_PRE_DEB822_TMP" || _SOURCES_PRE_DEB822_TMP=""
    fi
  fi
}

# 捕获 docker.sources 备份（在预检确认有生效 Docker 源、写入任何文件之前调用）
# 返回：0 成功（或文件不存在），1 创建临时文件或复制失败
_sources_capture_docker_backup_state() {
  local tmp=""
  _SOURCES_DOCKER_EXISTED=0
  _SOURCES_PRE_DOCKER_TMP=""
  [[ -f "$DOCKER_822_PATH" ]] || return 0
  _SOURCES_DOCKER_EXISTED=1
  tmp=$(create_temp_file "docker-sources-pre") || tmp=""
  if [[ -z "$tmp" ]] || ! cp -a -- "$DOCKER_822_PATH" "$tmp"; then
    [[ -n "$tmp" ]] && rm -f -- "$tmp"
    return 1
  fi
  _SOURCES_PRE_DOCKER_TMP="$tmp"
  return 0
}

# wget/curl 用于镜像站连通性探测；如果不可用则跳过探测，使用默认镜像
# 检测放在 main 中执行（_sources_detect_probe_tool），加载/只读探测阶段不输出日志
_HAS_PROBE_TOOL=1
_sources_detect_probe_tool() {
  if ! command -v wget &>/dev/null && ! command -v curl &>/dev/null; then
    log_warning "无下载工具（wget/curl），使用默认镜像站"
    _HAS_PROBE_TOOL=0
  fi
  return 0
}

CODENAME=""

# 检测 APT 镜像站连通性（基于 urls.sh 的 probe_url，追加 Release 路径验证）
probe_mirror() {
  local mirror_url="$1"
  probe_url "${mirror_url}/debian/dists/${CODENAME}/Release"
}

# 按来源生成候选顺序（cn 国内优先，global 官方优先）
# 参数：$1 - region（cn|global，默认 cn）
# 输出：每行一个镜像站 URL
_sources_candidates() {
  local region="${1:-cn}" mirror
  if [[ "$region" == "cn" ]]; then
    for mirror in "${APT_MIRRORS[@]}"; do printf '%s\n' "$mirror"; done
    printf '%s\n' "$APT_OFFICIAL_MIRROR"
  else
    printf '%s\n' "$APT_OFFICIAL_MIRROR"
    for mirror in "${APT_MIRRORS[@]}"; do printf '%s\n' "$mirror"; done
  fi
}

# 输出最多 SOURCES_MAX_ATTEMPTS 个可达镜像站（按来源顺序）
# 参数：$1 - region（cn|global）
# 说明：全部不可达时输出兜底镜像站（cn 官方 / global 国内首选），由调用方尝试写入
sources_reachable_candidates() {
  local region="${1:-cn}" mirror count=0

  if [[ "${_HAS_PROBE_TOOL}" -eq 0 ]]; then
    if [[ "$region" == "cn" ]]; then
      printf '%s\n' "${APT_MIRRORS[0]}"
    else
      printf '%s\n' "$APT_OFFICIAL_MIRROR"
    fi
    return 0
  fi

  while IFS= read -r mirror; do
    probe_mirror "$mirror" || continue
    printf '%s\n' "$mirror"
    count=$((count + 1))
    (( count >= SOURCES_MAX_ATTEMPTS )) && return 0
  done < <(_sources_candidates "$region")

  (( count > 0 )) && return 0
  if [[ "$region" == "cn" ]]; then
    printf '%s\n' "$APT_OFFICIAL_MIRROR"
  else
    printf '%s\n' "${APT_MIRRORS[0]}"
  fi
  return 0
}

# apt update 失败：取回本次运行前捕获的 debian.sources，并把传统 sources.list 从 .bak 改回
# 返回：0 已恢复，1 有文件无法恢复（已记录错误）
_sources_restore_backup() {
  local content rc=0 wrc=0
  if [[ -n "${_SOURCES_PRE_DEB822_TMP}" && -f "${_SOURCES_PRE_DEB822_TMP}" ]]; then
    content=$(< "${_SOURCES_PRE_DEB822_TMP}")
    write_file_if_changed "${DEB822_PATH}" "${content}" "" 1 || wrc=$?
    [[ "$wrc" -eq 0 || "$wrc" -eq 1 ]] || rc=1
  elif [[ "${_SOURCES_DEB822_EXISTED}" -eq 0 ]]; then
    # 运行前没有 debian.sources：删除本次新建的文件
    [[ -n "${DEB822_PATH}" ]] && { rm -f -- "${DEB822_PATH}" || rc=1; }
  else
    log_error "未能取回本次运行前的 ${DEB822_PATH}，无法自动恢复"
    rc=1
  fi

  if [[ "${_APT_SOURCE_LEGACY_MOVED}" -eq 1 ]]; then
    if [[ -n "${_APT_SOURCE_LEGACY_BAK}" && -f "${_APT_SOURCE_LEGACY_BAK}" ]]; then
      mv -- "${_APT_SOURCE_LEGACY_BAK}" "${TRADITIONAL_PATH}" || rc=1
    else
      log_error "未能取回 ${TRADITIONAL_PATH} 的 .bak 文件，无法自动恢复"
      rc=1
    fi
  fi
  # 仅当本次手动切换捕获过 docker.sources 时才恢复；自动选择路径不触碰该文件
  if [[ -n "${_SOURCES_PRE_DOCKER_TMP:-}" && -f "${_SOURCES_PRE_DOCKER_TMP:-}" ]]; then
    content=$(< "${_SOURCES_PRE_DOCKER_TMP}")
    wrc=0
    write_file_if_changed "${DOCKER_822_PATH}" "${content}" "" 1 || wrc=$?
    [[ "$wrc" -eq 0 || "$wrc" -eq 1 ]] || rc=1
  elif [[ "${_SOURCES_DOCKER_EXISTED:-0}" -eq 1 ]]; then
    log_error "未能取回本次运行前的 ${DOCKER_822_PATH}，无法自动恢复"
    rc=1
  fi
  return "${rc}"
}

# 自动选择：按来源顺序探测，写入后刷新，失败换下一个；全部失败恢复原源
# 返回：0 完成（包括已是最新与恢复后继续部署），1 写入失败或恢复失败
_sources_auto() {
  local region mirror name rc=0
  local -a reachable=()

  resolve_release_context
  region="$_DEBNAS_RESOLVED_REGION"

  # 记录运行前状态：写入或 apt update 失败时据此恢复
  _sources_capture_backup_state

  # 探镜与 apt update 之间可能静默数秒，先给用户一条进度提示
  log_info "正在检测可用的软件源（探测镜像站可能需要几秒）…"

  mapfile -t reachable < <(sources_reachable_candidates "$region")

  for mirror in "${reachable[@]}"; do
    name=$(_sources_mirror_display "$mirror")

    rc=0
    apt_source_write "$mirror" "$CODENAME" || rc=$?
    case "$rc" in
      2)
        log_error "无法将软件源切换为 ${name}，${DEB822_PATH} 写入失败"
        if _sources_restore_backup; then
          log_warning "已恢复写入前的软件源配置"
        else
          log_error "自动恢复软件源失败，请检查 ${DEB822_PATH} 与 ${TRADITIONAL_PATH}"
        fi
        return 1
        ;;
      1)
        log_info "软件源已是 ${name}，无需变更"
        module_mark_action
        return 0
        ;;
    esac

    # 写入成功后立即提示，用户不必等 apt update 跑完才知道换成了哪个镜像
    log_info "软件源已切换为 ${name}"
    if apt_update_safe; then
      log_info "软件包列表已刷新"
      module_mark_action
      return 0
    fi
    log_warning "镜像站 ${name} 无法刷新软件包列表"
  done

  # 所有候选都失败：恢复运行前的软件源，部署继续（不中断）；恢复失败属于状态异常，需中止
  if _sources_restore_backup; then
    log_warning "未能通过任何镜像站刷新软件包列表，已恢复原有软件源"
    if apt_update_safe; then
      log_info "已使用原有软件源刷新软件包列表"
    else
      log_warning "原有软件源未能刷新软件包列表，请检查网络后手动执行 apt update"
    fi
    module_mark_action
    return 0
  fi
  log_error "未能通过任何镜像站刷新软件包列表，自动恢复原软件源未完成，请检查 ${DEB822_PATH}"
  return 1
}

# ==================== 交互选择（人工操作，原样替换） ====================

# 是否进入交互选择：一键部署、定时任务与非终端环境一律走自动选择
_sources_interactive() {
  [[ "${DEBNAS_SOLUTION_MODE:-0}" != "1" ]] || return 1
  [[ "${DEBNAS_CRON_MODE:-0}" != "1" ]] || return 1
  [[ -t 0 ]]
}

# 归一化用户输入的镜像地址：去掉首尾空白、末尾 /，以及误填的 /debian、/debian-security 后缀
# 参数：$1 - 原始输入
# 输出：归一化后的地址
_sources_normalize_url() {
  local url="$1"
  url="${url#"${url%%[![:space:]]*}"}"
  url="${url%"${url##*[![:space:]]}"}"
  while [[ "$url" == */ ]]; do
    url="${url%/}"
  done
  url="${url%/debian-security}"
  url="${url%/debian}"
  printf '%s' "$url"
}

# 校验镜像地址格式：单个 http(s) 地址，主机非空，不含空白、查询参数或片段
_sources_valid_url() {
  [[ "${1:-}" =~ ^https?://[^/?#[:space:]]+(/[^?#[:space:]]*)?$ ]]
}

# 从软件源 URI 提取镜像站根地址（去掉末尾 / 与 /debian、/debian-security 后缀）
_sources_base_url() {
  local url="${1:-}"
  url="${url%/}"
  url="${url%/debian-security}"
  url="${url%/debian}"
  printf '%s' "$url"
}

# 镜像站统一显示格式：站名（地址）
# 未知/自定义地址没有站名，显示为 自定义镜像（地址），与预置站保持同一格式
# 参数：$1 - 镜像站根地址
_sources_mirror_display() {
  local url="${1:-}" name
  [[ -n "$url" ]] || return 0
  name=$(apt_source_mirror_label "$url")
  if [[ "$name" == "$url" ]]; then
    printf '自定义镜像（%s）' "$url"
  else
    printf '%s（%s）' "$name" "$url"
  fi
}

# 生成所选镜像对应的 Docker CE 仓库地址（urls.sh 的预置镜像均提供 docker-ce 仓库）
# 参数：$1 - 所选镜像站根地址
# 输出：Docker CE 仓库 URI
_sources_docker_mirror_uri() {
  local mirror="${1%/}"
  case "$mirror" in
    "$APT_OFFICIAL_MIRROR"|http://deb.debian.org|https://ftp.debian.org|http://ftp.debian.org)
      # Debian 官方站不提供 docker-ce 仓库，Docker 官方源是 download.docker.com
      printf '%s' "$DOCKER_OFFICIAL_MIRROR"
      ;;
    *)
      printf '%s/docker-ce/linux/debian' "$mirror"
      ;;
  esac
}

# 定点改写 docker.sources 的 URIs 字段（读取原文件，改写结果输出到 stdout）
# 参数：$1 - docker.sources 路径；$2 - 目标 Docker CE 仓库地址
# 返回：0 成功（存在启用段落及 URIs）；4 无生效条目（跳过同步）；其他 预检失败
# 约束：仅接受合法 DEB822；只改写启用段落的 URIs，保留其余内容；无法识别的 URI 判失败
_sources_render_docker_sources() {
  local file="$1" target="$2"
  awk -v target="$target" '
    function fail(msg) {
      bad = 1
      if (err == "") err = msg
    }
    function trim(s) {
      sub(/^[ \t]+/, "", s)
      sub(/[ \t]+$/, "", s)
      return s
    }
    function is_docker_uri(uri,    low, rest, slash, host, path, suffix) {
      low = tolower(uri)
      if (substr(low, 1, 7) == "http://") rest = substr(uri, 8)
      else if (substr(low, 1, 8) == "https://") rest = substr(uri, 9)
      else return 0
      if (rest == "" || index(rest, "?") > 0 || index(rest, "#") > 0) return 0
      slash = index(rest, "/")
      if (slash == 0) return 0
      host = tolower(substr(rest, 1, slash - 1))
      path = substr(rest, slash)
      while (path != "" && substr(path, length(path)) == "/") {
        path = substr(path, 1, length(path) - 1)
      }
      if (host == "download.docker.com" && path == "/linux/debian") return 1
      suffix = "/docker-ce/linux/debian"
      if (length(path) >= length(suffix) && substr(path, length(path) - length(suffix) + 1) == suffix) return 1
      return 0
    }
    function rewrite_tokens(stanza_no, s,    out, i, n, c, tok) {
      out = ""
      i = 1
      n = length(s)
      while (i <= n) {
        c = substr(s, i, 1)
        if (c == " " || c == "\t") {
          out = out c
          i++
          continue
        }
        tok = ""
        while (i <= n) {
          c = substr(s, i, 1)
          if (c == " " || c == "\t") break
          tok = tok c
          i++
        }
        if (is_docker_uri(tok)) {
          out = out target
          effective++
          stanza_tokens[stanza_no]++
        } else {
          fail("包含无法识别的软件源地址：" tok)
          out = out tok
        }
      }
      return out
    }
    {
      raw = $0
      cr = ""
      if (length(raw) > 0 && substr(raw, length(raw)) == "\r") {
        cr = "\r"
        raw = substr(raw, 1, length(raw) - 1)
      }
      nr++
      raw_line[nr] = raw
      cr_line[nr] = cr
    }
    END {
      # 第一遍：校验 DEB822 字段结构，标记段落是否启用及 URIs 行
      current_stanza = 0
      in_stanza = 0
      cur_field = ""
      for (i = 1; i <= nr; i++) {
        line = raw_line[i]
        if (line ~ /^[ \t]*$/) {
          in_stanza = 0
          cur_field = ""
          continue
        }
        if (line ~ /^[ \t]*#/) continue
        if (line ~ /^[ \t]/) {
          if (!in_stanza || cur_field == "") {
            fail("第 " i " 行是没有字段归属的续行")
            continue
          }
          if (cur_field == "uris") {
            match(line, /^[ \t]+/)
            uri_prefix[i] = substr(line, 1, RLENGTH)
            uri_value[i] = substr(line, RLENGTH + 1)
            uri_line[i] = 1
            line_stanza[i] = current_stanza
            stanza_uri_lines[current_stanza]++
          }
          continue
        }
        if (match(line, /^[A-Za-z0-9][A-Za-z0-9-]*[ \t]*:/)) {
          if (!in_stanza) {
            in_stanza = 1
            current_stanza++
            stanza_enabled[current_stanza] = 1
            stanza_first[current_stanza] = i
            stanza_uri_lines[current_stanza] = 0
          }
          hlen = RLENGTH
          hdr = substr(line, 1, hlen)
          colon = index(hdr, ":")
          fname = tolower(substr(hdr, 1, colon - 1))
          gsub(/[ \t]/, "", fname)
          cur_field = fname
          line_stanza[i] = current_stanza
          if (fname == "enabled") {
            v = trim(substr(line, hlen + 1))
            if (tolower(v) == "no") stanza_enabled[current_stanza] = 0
          }
          if (fname == "uris") {
            uri_prefix[i] = substr(line, 1, hlen)
            uri_value[i] = substr(line, hlen + 1)
            uri_line[i] = 1
            stanza_uri_lines[current_stanza]++
          }
          continue
        }
        fail("第 " i " 行不是合法的字段行")
      }

      # 启用的源段落必须带 URIs 字段；禁用段落保持原样，不参与校验
      for (s = 1; s <= current_stanza; s++) {
        if (stanza_enabled[s] && stanza_uri_lines[s] == 0) {
          fail("第 " stanza_first[s] " 行开始的启用段落缺少 URIs 字段")
        }
      }

      # 第二遍：仅改写启用段落的 URIs，其余原样输出（保留 CRLF）
      for (i = 1; i <= nr; i++) {
        if (uri_line[i] && stanza_enabled[line_stanza[i]]) {
          out = uri_prefix[i] rewrite_tokens(line_stanza[i], uri_value[i])
        } else {
          out = raw_line[i]
        }
        printf "%s%s\n", out, cr_line[i]
      }

      for (s = 1; s <= current_stanza; s++) {
        if (stanza_enabled[s] && stanza_tokens[s] == 0) {
          fail("第 " stanza_first[s] " 行开始的启用段落没有有效的 URIs")
        }
      }

      if (bad) {
        print "Docker 软件源预检未通过：" err > "/dev/stderr"
        exit 1
      }
      if (effective == 0) exit 4
      exit 0
    }
  ' "$file"
}

# 判断传统单行格式的 .list / sources.list 是否含有 Docker CE 软件源条目（只读）
# 参数：$1 - 文件路径
# 返回：0 含有；1 不含或无法读取
_sources_legacy_list_has_docker() {
  local file="$1"
  awk '
    function is_docker_uri(uri,    low, rest, slash, host, path, suffix) {
      low = tolower(uri)
      if (substr(low, 1, 7) == "http://") rest = substr(uri, 8)
      else if (substr(low, 1, 8) == "https://") rest = substr(uri, 9)
      else return 0
      if (rest == "" || index(rest, "?") > 0 || index(rest, "#") > 0) return 0
      slash = index(rest, "/")
      if (slash == 0) return 0
      host = tolower(substr(rest, 1, slash - 1))
      path = substr(rest, slash)
      while (path != "" && substr(path, length(path)) == "/") {
        path = substr(path, 1, length(path) - 1)
      }
      if (host == "download.docker.com" && path == "/linux/debian") return 1
      suffix = "/docker-ce/linux/debian"
      if (length(path) >= length(suffix) && substr(path, length(path) - length(suffix) + 1) == suffix) return 1
      return 0
    }
    {
      line = $0
      sub(/\r$/, "", line)
      if (line ~ /^[ \t]*#/) next
      sub(/^[ \t]+/, "", line)
      if (line !~ /^deb(-src)?[ \t]+/) next
      gsub(/[ \t]+/, " ", line)
      n = split(line, tok, " ")
      i = 2
      if (i > n) next
      if (substr(tok[i], 1, 1) == "[") {
        while (i <= n && substr(tok[i], length(tok[i])) != "]") i++
        i++
      }
      if (i > n) next
      if (is_docker_uri(tok[i])) {
        found = 1
        exit
      }
    }
    END { exit(found ? 0 : 1) }
  ' "$file"
}

# 只读扫描旧格式（单行 deb）的 Docker 软件源并告警；不自动改写这些文件
_sources_warn_legacy_docker_sources() {
  local dir="${DOCKER_822_PATH%/*}" f
  local -a files=("${dir}"/*.list "$TRADITIONAL_PATH")
  for f in "${files[@]}"; do
    [[ -f "$f" && -r "$f" ]] || continue
    _sources_legacy_list_has_docker "$f" || continue
    log_warning "检测到旧格式 Docker 软件源：${f}，本次未自动同步；请手动修改，或先运行 docker-ce 模块转换后再切换软件源"
  done
  return 0
}

# 写入所选镜像并刷新软件包列表（人工选择：不探测替换；写入失败回滚，刷新失败保留所选配置且不换源）
# 参数：$1 - 镜像站根地址；$2 - 显示名
# 返回：0 成功或内容未变，1 写入或刷新失败
_sources_apply_selected() {
  local mirror="$1" label="$2" codename rc=0 docker_rc=0 docker_target
  local docker_new="" changed=0
  codename=$(get_system_codename 2>/dev/null) || codename=""
  if [[ -z "$codename" ]]; then
    log_error "无法识别系统代号，未修改软件源"
    return 1
  fi

  _sources_capture_backup_state

  # 写入前的只读预检：docker.sources 存在时，只有合法 DEB822 及其 Docker CE 仓库地址才自动同步；
  # 预检失败则本次切换整体中止（此时尚未写入任何文件）
  docker_target=$(_sources_docker_mirror_uri "$mirror")
  if [[ -f "$DOCKER_822_PATH" ]]; then
    if [[ ! -r "$DOCKER_822_PATH" ]]; then
      log_error "无法读取 ${DOCKER_822_PATH}，未修改任何软件源"
      return 1
    fi
    docker_new=$(_sources_render_docker_sources "$DOCKER_822_PATH" "$docker_target") || docker_rc=$?
    case "$docker_rc" in
      0)
        if ! _sources_capture_docker_backup_state; then
          log_error "无法备份 ${DOCKER_822_PATH}，未修改任何软件源"
          return 1
        fi
        ;;
      4)
        docker_new=""
        log_detail "未发现启用的 Docker 软件源条目，跳过同步"
        ;;
      *)
        log_error "无法同步 ${DOCKER_822_PATH}：不是有效的 DEB822 配置或包含无法识别的软件源地址，未修改任何软件源"
        return 1
        ;;
    esac
  fi

  # 旧格式 Docker 源仅检测并告警，不改写（在停用传统 sources.list 之前扫描）
  _sources_warn_legacy_docker_sources

  rc=0
  apt_source_write "$mirror" "$codename" || rc=$?
  case "$rc" in
    0)
      log_info "软件源已切换为 ${label}"
      changed=1
      ;;
    1)
      log_info "软件源已是 ${label}，无需变更"
      ;;
    *)
      log_error "无法将软件源切换为 ${label}，请检查 ${DEB822_PATH} 与 ${TRADITIONAL_PATH}"
      if _sources_restore_backup; then
        log_warning "已恢复写入前的软件源配置"
      else
        log_error "自动恢复软件源失败，请检查 ${DEB822_PATH} 与 ${TRADITIONAL_PATH}"
      fi
      return 1
      ;;
  esac

  # 预检通过的新内容在 Debian 软件源写入后落盘；失败则连同 debian.sources 一起回滚
  if [[ -n "$docker_new" ]]; then
    docker_rc=0
    write_file_if_changed "$DOCKER_822_PATH" "$docker_new" "" 1 || docker_rc=$?
    case "$docker_rc" in
      0)
        changed=1
        log_info "Docker 软件源已同步为 ${docker_target}"
        ;;
      1) ;;
      *)
        log_error "无法同步 Docker 软件源，${DOCKER_822_PATH} 写入失败"
        if _sources_restore_backup; then
          log_warning "已恢复写入前的软件源配置"
        else
          log_error "自动恢复软件源失败，请检查 ${DEB822_PATH}、${DOCKER_822_PATH} 与 ${TRADITIONAL_PATH}"
        fi
        return 1
        ;;
    esac
  fi

  # 仅 Debian 源与 Docker 源内容都已是目标时才跳过刷新
  if [[ "$changed" -eq 0 ]]; then
    module_mark_action
    return 0
  fi

  if apt_update_safe; then
    log_info "软件包列表已刷新"
  else
    log_error "软件源已按所选镜像写入，但刷新软件包列表失败，请检查网络或镜像地址"
    return 1
  fi

  module_mark_action
  return 0
}

# 读取一行镜像地址（逐键读取，Esc 立即返回，无需回车）
# 调用方负责打印提示行与输入行
# 输出：stdout 为输入内容
# 返回：0 已输入（Enter 确认），1 取消（Esc/EOF）
_sources_read_url() {
  local input="" ch next tail bytes
  while true; do
    if ! IFS= read -r -s -n 1 ch < /dev/tty; then
      return 1
    fi
    case "$ch" in
      # read -n 1 遇到换行时返回空串（详见 lib/ui/menu.sh read_key 注释），一并视为 Enter
      ''|$'\n'|$'\r')
        printf '%s' "$input"
        return 0
        ;;
      $'\e')
        # 方向键等 CSI 序列以 ESC 开头：消费并忽略，避免误判为取消
        if IFS= read -r -s -n 1 -t 0.05 next < /dev/tty && [[ "$next" == "[" || "$next" == "O" ]]; then
          bytes=0
          while IFS= read -r -s -n 1 -t 0.05 tail < /dev/tty; do
            bytes=$((bytes + 1))
            if (( bytes > 8 )) || [[ "$tail" =~ [A-Za-z~] ]]; then
              break
            fi
          done
          continue
        fi
        # 单独 Esc（或后跟普通字符）：立即取消
        return 1
        ;;
      $'\x7f'|$'\b')
        if [[ -n "$input" ]]; then
          input="${input%?}"
          printf '\b \b' > /dev/tty
        fi
        ;;
      *)
        # 忽略控制字符（Tab 等），其它字符回显并追加
        if [[ "$ch" == [[:cntrl:]] ]]; then
          continue
        fi
        input+="$ch"
        printf '%s' "$ch" > /dev/tty
        ;;
    esac
  done
}

# 自定义镜像源：显示示例与格式说明，校验通过后直接替换
_sources_custom_mirror() {
  local url="" rc=0
  while true; do
    {
      printf '\n'
      printf '    %b%s%b\n' "$COLOR_DIM" "示例：https://mirrors.tuna.tsinghua.edu.cn" "$COLOR_RESET"
      printf '    %b%s%b\n' "$COLOR_DIM" "      https://mirrors.aliyun.com" "$COLOR_RESET"
      printf '    %b%s%b\n' "$COLOR_DIM" "说明：填写镜像站根地址，不要带 /debian 或 /debian-security" "$COLOR_RESET"
      printf '    %s:\n' "镜像地址"
      printf '    %b%s%b\n' "$COLOR_DIM" "Enter 确认  Esc 返回" "$COLOR_RESET"
      # 回到输入行绘制提示，底部操作提示保持在输入行下方（与菜单底部提示风格一致）
      printf '\033[2A\r'
      printf '    %s: ' "镜像地址"
    } > /dev/tty

    rc=0
    url=$(_sources_read_url) || rc=$?
    # 离开输入行：下移清掉底部提示后换行
    printf '\033[B\r\033[K\n' > /dev/tty
    if [[ "$rc" -ne 0 ]]; then
      return 0
    fi

    url=$(_sources_normalize_url "$url")
    [[ -n "$url" ]] || return 0
    if _sources_valid_url "$url"; then
      break
    fi
    log_error "地址格式不正确，示例：https://mirrors.tuna.tsinghua.edu.cn"
  done
  _sources_apply_selected "$url" "$(_sources_mirror_display "$url")"
}

# 交互菜单：一层展示全部分组与镜像（官方源 → 高校源 → 商业源 → 自定义）
# 只做手动指定；自动选择属于一键部署/非交互执行
_sources_menu() {
  local current label choice action entry name url marker exit_code action_failed=0
  local -a items=() actions=()

  while true; do
    # 每次回到菜单都重新读取当前生效的软件源，并标注在对应项上
    current=$(apt_source_current_mirror)
    label=$(_sources_mirror_display "$current")
    if [[ -n "$label" ]]; then
      log_info "当前软件源：${label}"
    fi

    # items 与 actions 同索引：分组标题/分割线在 actions 中为空，不可被选中
    items=(); actions=()
    marker=""
    [[ "$APT_OFFICIAL_MIRROR" == "$current" ]] && marker="（当前）"
    items+=("--" "== 官方源" "${APT_OFFICIAL_MIRROR_NAME}${marker}")
    actions+=("" "" "$APT_OFFICIAL_MIRROR")
    items+=("--" "== 高校源")
    actions+=("" "")
    for entry in "${APT_MIRROR_ACADEMIC[@]}"; do
      url="${entry%%=*}"
      name="${entry#*=}"
      marker=""
      [[ "$url" == "$current" ]] && marker="（当前）"
      items+=("${name}${marker}")
      actions+=("$url")
    done
    items+=("--" "== 商业源")
    actions+=("" "")
    for entry in "${APT_MIRROR_COMMERCIAL[@]}"; do
      url="${entry%%=*}"
      name="${entry#*=}"
      marker=""
      [[ "$url" == "$current" ]] && marker="（当前）"
      items+=("${name}${marker}")
      actions+=("$url")
    done
    items+=("--" "自定义镜像源")
    actions+=("" "custom")

    UI_MENU_BLANK_BEFORE=1 ui_menu_select choice "sources-menu" "配置软件源" "${items[@]}" || {
      exit_code=$?
      case "$exit_code" in
        254|255) return "$action_failed" ;;
        *) return 1 ;;
      esac
    }
    action="${actions[$choice]:-}"
    case "$action" in
      "") ;;
      custom) _sources_custom_mirror || action_failed=1 ;;
      *) _sources_apply_selected "$action" "$(_sources_mirror_display "$action")" || action_failed=1 ;;
    esac
    echo ""
  done
}

# ==================== 只读探测契约（docs/ARCHITECTURE.md §4.5） ====================

# 当前状态：一行 "状态码|说明"（只读、不联网）
module_status() {
  local codename uri suites label legacy_uri
  codename=$(get_system_codename 2>/dev/null) || codename=""
  legacy_uri=$(apt_source_legacy_uri "$TRADITIONAL_PATH")

  if [[ ! -f "$DEB822_PATH" ]]; then
    if [[ -n "$legacy_uri" ]]; then
      label=$(_sources_mirror_display "$(_sources_base_url "$legacy_uri")")
      echo "absent|仍为旧格式软件源（${label:-$legacy_uri}），未切换新格式软件源"
    else
      echo "warn|未找到新格式软件源文件，旧格式软件源也无生效条目"
    fi
    return 0
  fi
  if [[ ! -r "$DEB822_PATH" ]]; then
    echo "unknown|无权限读取 ${DEB822_PATH}"
    return 0
  fi

  uri=$(apt_source_deb822_field uris "$DEB822_PATH")
  uri="${uri%% *}"
  suites=$(apt_source_deb822_field suites "$DEB822_PATH")
  if [[ -z "$uri" ]]; then
    echo "warn|${DEB822_PATH} 中没有源地址条目"
    return 0
  fi
  label=$(_sources_mirror_display "$(_sources_base_url "$uri")")
  if [[ -n "$codename" && " ${suites} " != *" ${codename} "* ]]; then
    echo "warn|新格式软件源指向 ${label}，套件（${suites:-空}）与系统 ${codename} 不符"
  elif [[ -n "$legacy_uri" ]]; then
    echo "partial|新格式软件源指向 ${label}，但旧格式软件源仍有生效条目（可能重复）"
  else
    echo "applied|新格式软件源，${label}"
  fi
}

# 预演：每行 "类型|目标|备注"（只读：不探测镜像站、不 apt update）
module_plan() {
  local IFS=$' \n\t'
  local os_id codename current="" uri mirror region docker_rc=0
  local -a names=()
  os_id=$(_get_os_id 2>/dev/null) || os_id=""
  codename=$(get_system_codename 2>/dev/null) || codename=""
  if [[ "$os_id" != "debian" ]]; then
    echo "info|-|当前系统不是 Debian（${os_id:-未知}），执行时直接跳过，不修改系统"
    return 0
  fi

  resolve_release_context
  region="$_DEBNAS_RESOLVED_REGION"
  for mirror in "${APT_MIRRORS[@]}"; do
    names+=("$(get_mirror_name "$mirror")")
  done
  if [[ "$region" == "cn" ]]; then
    echo "info|镜像站|交互菜单按 Debian 官方源、高校镜像源、商业镜像源、自定义地址分级选择；自动选择按顺序探测 ${names[*]}，均不可用则使用 ${APT_OFFICIAL_MIRROR_NAME}"
  else
    echo "info|镜像站|交互菜单按 Debian 官方源、高校镜像源、商业镜像源、自定义地址分级选择；自动选择先探测 ${APT_OFFICIAL_MIRROR_NAME}，不可用则依次尝试 ${names[*]}"
  fi

  current=$(apt_source_current_mirror)
  [[ -n "$current" ]] && current=$(_sources_mirror_display "$current")
  [[ -n "$current" ]] || current="未配置"

  echo "write|${DEB822_PATH}|写入新格式软件源（${codename:-当前版本} 主仓库+安全仓库，main contrib non-free non-free-firmware）；内容未变则跳过，变更时原子写入"
  if [[ -f "$TRADITIONAL_PATH" ]]; then
    echo "write|${TRADITIONAL_PATH}|与 DEB822 重复时改名为同目录 .bak 停用（APT 忽略该后缀）"
  fi
  if [[ -f "$DOCKER_822_PATH" ]]; then
    # 只读预检：0 有可同步的启用条目；4 无生效条目；其他为格式无法识别
    _sources_render_docker_sources "$DOCKER_822_PATH" "https://example.invalid" >/dev/null 2>&1 || docker_rc=$?
    case "$docker_rc" in
      0)
        echo "write|${DOCKER_822_PATH}|手动选择时同步其中的 Docker 镜像源（仅改启用段落的 URIs，其他内容保留；内容未变则跳过）"
        ;;
      4) ;;
      *)
        echo "risk|${DOCKER_822_PATH}|Docker 软件源不是有效的 DEB822 或含无法识别的地址：手动切换会中止，且不修改任何软件源"
        ;;
    esac
  fi
  echo "info|刷新软件包列表|软件源内容变化时执行（需联网；自动选择失败会换下一个镜像站，最终恢复原配置）"
  echo "risk|软件源|替换系统主软件源（当前：${current}）；新格式软件源中的手工修改会被覆盖，旧格式软件源中的条目停用；所选镜像不可达时刷新失败但配置保留"
  return 0
}

main() {
  if ! verify_debian_12_13_support; then
    return 0
  fi

  _sources_detect_probe_tool
  CODENAME=$(get_system_codename)

  if _sources_interactive; then
    _sources_menu
    return 0
  fi

  _sources_auto
}

# 契约守卫：DEBNAS_MODULE_ACTION=status|plan 时只加载函数供只读探测，不执行 main（docs/ARCHITECTURE.md §4.5）
if [[ "${DEBNAS_MODULE_ACTION:-run}" == "run" ]]; then main "$@"; fi
