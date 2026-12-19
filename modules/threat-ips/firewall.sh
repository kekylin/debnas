#!/bin/bash
# threat-ips: Firewalld 集成模块（含 IPSet 管理）

set -euo pipefail
IFS=$'\n\t'

# ==================== 防火墙状态快照 ====================
# 每次运行开始时读取一次，运行内复用（设计 §6.2）：
#   - 永久 IPSet 的存在性与条目直接解析 ipsets/<名>.xml，不调用 firewall-cmd；
#   - zone 的存在性与绑定读取 zones/<zone>.xml，不调用 firewall-cmd；
#   - 运行时存在性用一次 --get-ipsets；运行时条目每协议族一次 --get-entries。
# 查询失败（firewalld 未运行/无权限）返回 2，绝不当作"不存在/为空"。

_FW_STATE_LOADED=0
_FW_STATE_RC=0
# fw_sync_scope 成功写入任一作用域时置 1；update_threat_ips 据此区分“已更新”与“无变化”
_FW_SYNC_CHANGED=0

# 创建快照临时文件：优先复用公共 create_temp_file，独立加载/测试时回退 mktemp
_fw_state_tmp() {
  if declare -F create_temp_file &>/dev/null; then
    create_temp_file "$1" ".txt"
  else
    mktemp "${TMPDIR:-/tmp}/$1.XXXXXX"
  fi
}

# 把可能以空格或换行分隔的条目规范为每行一条并排序
_fw_state_normalize_stdin() {
  LC_ALL=C tr ' ' '\n' | LC_ALL=C awk 'NF' | LC_ALL=C sort -u
}

# 解析永久 IPSet XML 的 <entry>：0 已解析，1 文件不存在，2 存在但不可解析
_fw_state_read_perm_xml() {
  local xml="$1" out="$2" dir base
  dir=$(dirname "$xml")
  base="${_THREAT_FW_DIR:-/etc/firewalld}"
  # 基础目录本身存在但不可读/不可执行：无法判断集合是否存在，按查询失败处理，不当作不存在
  if [[ -e "$base" && ( ! -r "$base" || ! -x "$base" ) ]]; then
    return 2
  fi
  # ipsets 目录存在但不可读/不可执行：同样无法判断
  if [[ -d "$dir" && ( ! -r "$dir" || ! -x "$dir" ) ]]; then
    return 2
  fi
  [[ -e "$xml" ]] || return 1
  [[ -r "$xml" ]] || return 2
  # 缺少闭合标签视为结构不完整，交给调用方回退查询
  LC_ALL=C grep -q '</ipset>' "$xml" 2>/dev/null || return 2
  {
    LC_ALL=C grep -o '<entry>[^<]*</entry>' "$xml" 2>/dev/null || true
  } | LC_ALL=C sed 's#<entry>\(.*\)</entry>#\1#' | LC_ALL=C sort -u > "$out" || return 2
  return 0
}

# 返回本地 zone 文件路径（自定义目录优先，其次 firewalld 内置目录）
_fw_state_zone_file() {
  local zone="$1" fw_dir="${_THREAT_FW_DIR:-/etc/firewalld}"
  if [[ -f "${fw_dir}/zones/${zone}.xml" ]]; then
    printf '%s\n' "${fw_dir}/zones/${zone}.xml"
    return 0
  fi
  if [[ -f "/usr/lib/firewalld/zones/${zone}.xml" ]]; then
    printf '%s\n' "/usr/lib/firewalld/zones/${zone}.xml"
    return 0
  fi
  return 1
}

# zone XML 是否绑定了指定 ipset（0 已绑定，1 未绑定/文件缺失）
# 允许标签内的连续空白（`<source   ipset="…"  />`），ipset 名仍按固定串语义精确匹配；
# 注释行中的同名片段可能被误判为绑定，接受该残余风险。
_fw_state_zone_bound() {
  local zone="$1" ipset="$2" f
  f=$(_fw_state_zone_file "$zone") || return 1
  LC_ALL=C grep -qE "<source[[:space:]]+ipset=\"${ipset}\"[[:space:]]*/>" "$f" 2>/dev/null
}

# 读取单个协议族的永久条目：XML 优先，解析失败回退查询；0 成功，2 查询失败
_fw_state_load_perm() {
  local name="$1" entries="$2" flag_var="$3" rc=0 out
  local xml="${_THREAT_FW_DIR:-/etc/firewalld}/ipsets/${name}.xml"
  _fw_state_read_perm_xml "$xml" "$entries" || rc=$?
  if [[ ${rc} -eq 0 ]]; then
    printf -v "$flag_var" '%s' 1
    return 0
  fi
  if [[ ${rc} -eq 1 ]]; then
    printf -v "$flag_var" '%s' 0
    return 0
  fi
  # XML 存在但不可解析：回退到 firewall-cmd 永久查询
  if ! out=$(firewall-cmd --permanent --ipset="${name}" --get-entries 2>/dev/null); then
    return 2
  fi
  printf '%s\n' "$out" | _fw_state_normalize_stdin > "$entries"
  printf -v "$flag_var" '%s' 1
  return 0
}

# 快照条目数（空行为 0）
_fw_state_count() {
  LC_ALL=C awk 'END { print NR + 0 }' "$1"
}

# 读取永久 IPSet XML 的 maxelem（缺失/不可解析时输出空串）
# 在包含 name="maxelem" 的 <option> 片段内提取 value，不依赖属性顺序；
# 兼容 <option name="maxelem" value="N"/>、<option value="N" name="maxelem"/> 与 maxelem="N" 属性
_fw_state_perm_maxelem() {
  local name="$1" xml v
  xml="${_THREAT_FW_DIR:-/etc/firewalld}/ipsets/${name}.xml"
  [[ -r "$xml" ]] || return 0
  v=$(LC_ALL=C tr '<' '\n' < "$xml" 2>/dev/null \
    | grep 'name="maxelem"' | sed -n '1p' \
    | grep -oE 'value="[0-9]+"' | grep -oE '[0-9]+') || v=""
  if [[ -z "$v" ]]; then
    v=$(LC_ALL=C grep -oE 'maxelem="[0-9]+"' "$xml" 2>/dev/null \
      | sed -n '1p' | grep -oE '[0-9]+') || v=""
  fi
  [[ "$v" =~ ^[0-9]+$ ]] || return 0
  printf '%s' "$v"
}

# 读取一次防火墙状态：0 成功，2 运行时查询失败
fw_state_load() {
  _FW_STATE_LOADED=1
  _FW_STATE_RC=0
  local zone="${ZONE:-drop}" out
  local name4="${IPSET_NAME_IPV4:-ipthreat_block_ipv4}"
  local name6="${IPSET_NAME_IPV6:-ipthreat_block_ipv6}"

  _FW_PERM_V4=0; _FW_PERM_V6=0
  _FW_RUNTIME_V4=0; _FW_RUNTIME_V6=0
  _FW_BOUND_V4=0; _FW_BOUND_V6=0
  _FW_PERM_MAXELEM_V4=""; _FW_PERM_MAXELEM_V6=""

  _FW_PERM_ENTRIES_V4=$(_fw_state_tmp "fw_perm_v4") || { _FW_STATE_RC=2; return 2; }
  _FW_PERM_ENTRIES_V6=$(_fw_state_tmp "fw_perm_v6") || { _FW_STATE_RC=2; return 2; }
  _FW_RUNTIME_ENTRIES_V4=$(_fw_state_tmp "fw_runtime_v4") || { _FW_STATE_RC=2; return 2; }
  _FW_RUNTIME_ENTRIES_V6=$(_fw_state_tmp "fw_runtime_v6") || { _FW_STATE_RC=2; return 2; }
  : > "$_FW_PERM_ENTRIES_V4"; : > "$_FW_PERM_ENTRIES_V6"
  : > "$_FW_RUNTIME_ENTRIES_V4"; : > "$_FW_RUNTIME_ENTRIES_V6"

  if ! _fw_state_load_perm "$name4" "$_FW_PERM_ENTRIES_V4" _FW_PERM_V4 \
    || ! _fw_state_load_perm "$name6" "$_FW_PERM_ENTRIES_V6" _FW_PERM_V6; then
    _FW_STATE_RC=2
    return 2
  fi
  # maxelem 只从永久 XML 读取；缺失时留空（视为未知，不触发重建）
  if [[ ${_FW_PERM_V4} -eq 1 ]]; then
    _FW_PERM_MAXELEM_V4=$(_fw_state_perm_maxelem "$name4") || _FW_PERM_MAXELEM_V4=""
  fi
  if [[ ${_FW_PERM_V6} -eq 1 ]]; then
    _FW_PERM_MAXELEM_V6=$(_fw_state_perm_maxelem "$name6") || _FW_PERM_MAXELEM_V6=""
  fi

  # 运行时存在性：一次 --get-ipsets
  if ! out=$(firewall-cmd --get-ipsets 2>/dev/null); then
    _FW_STATE_RC=2
    return 2
  fi
  if LC_ALL=C grep -qwF "$name4" <<< "$out"; then _FW_RUNTIME_V4=1; fi
  if LC_ALL=C grep -qwF "$name6" <<< "$out"; then _FW_RUNTIME_V6=1; fi

  # 运行时条目：每协议族一次 --get-entries。get-ipsets 已判定存在性，
  # 因此"不存在"时的查询失败代表无集合，仅当判定存在却查询失败时返回 2。
  if out=$(firewall-cmd --ipset="${name4}" --get-entries 2>/dev/null); then
    printf '%s\n' "$out" | _fw_state_normalize_stdin > "$_FW_RUNTIME_ENTRIES_V4"
  elif [[ ${_FW_RUNTIME_V4} -eq 1 ]]; then
    _FW_STATE_RC=2
    return 2
  fi
  if out=$(firewall-cmd --ipset="${name6}" --get-entries 2>/dev/null); then
    printf '%s\n' "$out" | _fw_state_normalize_stdin > "$_FW_RUNTIME_ENTRIES_V6"
  elif [[ ${_FW_RUNTIME_V6} -eq 1 ]]; then
    _FW_STATE_RC=2
    return 2
  fi

  # zone 存在性与绑定：本地文件，0 次调用
  if _fw_state_zone_file "$zone" >/dev/null 2>&1; then _FW_ZONE_OK=1; else _FW_ZONE_OK=0; fi
  if _fw_state_zone_bound "$zone" "$name4"; then _FW_BOUND_V4=1; fi
  if _fw_state_zone_bound "$zone" "$name6"; then _FW_BOUND_V6=1; fi

  _FW_PERM_COUNT_V4=$(_fw_state_count "$_FW_PERM_ENTRIES_V4")
  _FW_PERM_COUNT_V6=$(_fw_state_count "$_FW_PERM_ENTRIES_V6")
  _FW_RUNTIME_COUNT_V4=$(_fw_state_count "$_FW_RUNTIME_ENTRIES_V4")
  _FW_RUNTIME_COUNT_V6=$(_fw_state_count "$_FW_RUNTIME_ENTRIES_V6")
  return 0
}

# 确保快照已加载；加载失败时返回 2（不重复查询）
_fw_state_ensure() {
  if [[ "${_FW_STATE_LOADED:-0}" -eq 1 ]]; then
    return "${_FW_STATE_RC:-0}"
  fi
  fw_state_load
}

# 使快照失效：下次 check_* 重新读取（设计 §6.2：写入后显式失效并重读受影响项）
fw_state_invalidate() {
  _FW_STATE_LOADED=0
  _FW_STATE_RC=0
}

# 按 IPSet 名更新快照中的永久存在标志
_fw_state_mark_perm() {
  local ipset_name="$1" value="$2"
  if [[ "$ipset_name" == "${IPSET_NAME_IPV4:-ipthreat_block_ipv4}" ]]; then
    _FW_PERM_V4=$value
  elif [[ "$ipset_name" == "${IPSET_NAME_IPV6:-ipthreat_block_ipv6}" ]]; then
    _FW_PERM_V6=$value
  fi
}

# 按 IPSet 名更新快照中的绑定标志
_fw_state_mark_bound() {
  local ipset_name="$1" value="$2"
  if [[ "$ipset_name" == "${IPSET_NAME_IPV4:-ipthreat_block_ipv4}" ]]; then
    _FW_BOUND_V4=$value
  elif [[ "$ipset_name" == "${IPSET_NAME_IPV6:-ipthreat_block_ipv6}" ]]; then
    _FW_BOUND_V6=$value
  fi
}

# 写入后更新快照对应条目文件与计数：0 成功，1 参数/文件无效
fw_state_set_entries() {
  local scope="$1" family="$2" file="$3" target="" count_var="" flag_var=""
  [[ -r "$file" ]] || return 1
  case "${scope}:${family}" in
    permanent:IPv4|permanent:ipv4)
      target="${_FW_PERM_ENTRIES_V4:-}"; count_var="_FW_PERM_COUNT_V4"; flag_var="_FW_PERM_V4" ;;
    permanent:IPv6|permanent:ipv6)
      target="${_FW_PERM_ENTRIES_V6:-}"; count_var="_FW_PERM_COUNT_V6"; flag_var="_FW_PERM_V6" ;;
    runtime:IPv4|runtime:ipv4)
      target="${_FW_RUNTIME_ENTRIES_V4:-}"; count_var="_FW_RUNTIME_COUNT_V4"; flag_var="_FW_RUNTIME_V4" ;;
    runtime:IPv6|runtime:ipv6)
      target="${_FW_RUNTIME_ENTRIES_V6:-}"; count_var="_FW_RUNTIME_COUNT_V6"; flag_var="_FW_RUNTIME_V6" ;;
    *) return 1 ;;
  esac
  [[ -n "$target" ]] || return 1
  LC_ALL=C sort -u "$file" > "$target"
  printf -v "$count_var" '%s' "$(_fw_state_count "$target")"
  printf -v "$flag_var" '%s' 1
  return 0
}

# 测试/诊断 API：生产路径统一读取状态快照，不再调用本函数；请勿在业务逻辑中依赖
# 返回：0 存在，1 不存在，2 查询失败（Firewalld 未运行/无权限等）
check_ipset_exists() {
  local ipset_name="$1" rc=0
  _fw_state_ensure || rc=$?
  if [[ ${rc} -ne 0 ]]; then return 2; fi
  local name4="${IPSET_NAME_IPV4:-ipthreat_block_ipv4}"
  local name6="${IPSET_NAME_IPV6:-ipthreat_block_ipv6}"
  if [[ "$ipset_name" == "$name4" ]]; then
    [[ ${_FW_PERM_V4:-0} -eq 1 ]]
  elif [[ "$ipset_name" == "$name6" ]]; then
    [[ ${_FW_PERM_V6:-0} -eq 1 ]]
  else
    return 1
  fi
}

# 测试/诊断 API：生产路径统一读取状态快照，不再调用本函数；请勿在业务逻辑中依赖
# 返回：0 已绑定，1 未绑定，2 查询失败
check_ipset_bound() {
  local ipset_name="$1" zone="$2" rc=0 bound=0
  _fw_state_ensure || rc=$?
  if [[ ${rc} -ne 0 ]]; then return 2; fi
  local name4="${IPSET_NAME_IPV4:-ipthreat_block_ipv4}"
  local name6="${IPSET_NAME_IPV6:-ipthreat_block_ipv6}"
  if [[ "$zone" == "${ZONE:-drop}" ]]; then
    case "$ipset_name" in
      "$name4") bound=${_FW_BOUND_V4:-0} ;;
      "$name6") bound=${_FW_BOUND_V6:-0} ;;
      *) bound=0 ;;
    esac
  elif _fw_state_zone_bound "$zone" "$ipset_name"; then
    bound=1
  fi
  [[ ${bound} -eq 1 ]]
}

# ==================== IPSet 管理 ====================

# 待重试重载标记：上限重建成功但 reload 失败时写入，下一轮运行强制 reload 并清除。
# 写入/删除失败只告警，不阻断主流程。
_fw_reload_pending_write() {
  local f rc=0
  [[ -n "${DATA_DIR:-}" ]] || return 0
  f="${DATA_DIR}/reload.pending"
  write_file_if_changed "$f" "reload_pending=1" "644" 1 || rc=$?
  [[ ${rc} -eq 0 || ${rc} -eq 1 ]]
}

_fw_reload_pending_clear() {
  local f
  [[ -n "${DATA_DIR:-}" ]] || return 0
  f="${DATA_DIR}/reload.pending"
  [[ -e "$f" ]] || return 0
  rm -f -- "$f" 2>/dev/null
}

# 依据状态快照确保 IPSet 结构与 drop 区绑定存在；结构变化或运行时缺失时 reload 一次
# 参数：无（读取 ZONE / IPSET_NAME_IPV4 / IPSET_NAME_IPV6 与快照）
# 返回：0 成功（含无需变更），1 失败（查询失败或创建/绑定/reload 失败）
# 说明：reload 后运行时集合由永久配置重建，直接镜像快照而不额外查询（查询成本只在结构变化时发生）
# 从重建前备份恢复永久 IPSet 与 zone XML，然后 reload 回到原状态。
_fw_restore_structure_backup() {
  local backup_dir="${1:-}" zone="${2:-drop}" f rc=0 dir="${_THREAT_FW_DIR:-/etc/firewalld}"
  [[ -n "$backup_dir" && -d "$backup_dir" ]] || return 1
  if [[ -d "$backup_dir/ipsets" ]]; then
    for f in "$backup_dir/ipsets"/*.xml; do
      [[ -f "$f" ]] || continue
      cp -a -- "$f" "${dir}/ipsets/" || rc=1
    done
  fi
  if [[ -d "$backup_dir/zones" ]]; then
    for f in "$backup_dir/zones"/*.xml; do
      [[ -f "$f" ]] || continue
      cp -a -- "$f" "${dir}/zones/" || rc=1
    done
  fi
  if ! reload_firewalld 1; then
    log_error "恢复重建前配置后 Firewalld 重载失败，请手动执行 firewall-cmd --reload"
    rc=1
  fi
  return "$rc"
}

fw_ensure_structure() {
  local zone="${ZONE:-drop}"
  local name4="${IPSET_NAME_IPV4:-ipthreat_block_ipv4}"
  local name6="${IPSET_NAME_IPV6:-ipthreat_block_ipv6}"
  local rc=0 _FW_NEED_RELOAD=0 rebuilt=0 pending=0
  local pending_file="${DATA_DIR:-}/reload.pending"

  _fw_state_ensure || rc=$?
  if [[ ${rc} -ne 0 ]]; then
    log_error "无法读取防火墙状态（Firewalld 未运行或无权限），无法确保 IPSet 结构"
    return 1
  fi

  # 升限重建会先删旧集合，属于破坏性操作；在动任何配置前备份旧永久 XML（含条目与绑定），
  # 任一步失败都恢复并 reload，避免旧集合丢失后只报错不恢复。
  local rebuild_backup="" _fw_backup_src="" _fw_backup_dst=""
  local _fw_dir="${_THREAT_FW_DIR:-/etc/firewalld}"
  local need_rebuild_v4=0 need_rebuild_v6=0
  if [[ "${_FW_PERM_V4:-0}" -eq 1 && "${_FW_PERM_MAXELEM_V4:-}" =~ ^[0-9]+$ \
    && "${_FW_PERM_MAXELEM_V4}" -lt "${MAX_IP_LIMIT}" ]]; then
    need_rebuild_v4=1
  fi
  if [[ "${_FW_PERM_V6:-0}" -eq 1 && "${_FW_PERM_MAXELEM_V6:-}" =~ ^[0-9]+$ \
    && "${_FW_PERM_MAXELEM_V6}" -lt "${MAX_IP_LIMIT}" ]]; then
    need_rebuild_v6=1
  fi
  if (( need_rebuild_v4 || need_rebuild_v6 )); then
    rebuild_backup=$(create_temp_dir "fw-rebuild") || { log_error "无法创建 IPSet 重建备份目录，已中止"; return 1; }
    mkdir -p -- "${rebuild_backup}/ipsets" "${rebuild_backup}/zones" \
      || { log_error "无法创建 IPSet 重建备份子目录，已中止"; return 1; }
    for _fw_backup_src in "${_fw_dir}/ipsets/${name4}.xml" "${_fw_dir}/ipsets/${name6}.xml" "${_fw_dir}/zones/${zone}.xml"; do
      [[ -f "$_fw_backup_src" ]] || continue
      if [[ "$_fw_backup_src" == */ipsets/* ]]; then
        _fw_backup_dst="${rebuild_backup}/ipsets/${_fw_backup_src##*/}"
      else
        _fw_backup_dst="${rebuild_backup}/zones/${_fw_backup_src##*/}"
      fi
      cp -a -- "$_fw_backup_src" "$_fw_backup_dst" \
        || { log_error "备份防火墙重建前配置失败：${_fw_backup_src}"; return 1; }
    done
  fi

  # 上一轮重建成功但 reload 失败：本轮强制再 reload 一次
  if [[ -n "${DATA_DIR:-}" && -e "${pending_file}" ]]; then
    pending=1
  fi

  # 创建缺失的永久 IPSet
  if [[ "${_FW_PERM_V4:-0}" -ne 1 ]]; then
    if ! firewall-cmd --permanent --new-ipset="${name4}" --type=hash:net \
      --option=family=inet --option=maxelem="${MAX_IP_LIMIT}" &>/dev/null; then
      log_error "创建 IPv4 IPSet 失败：${name4}"
      return 1
    fi
    _fw_state_mark_perm "${name4}" 1
    _FW_NEED_RELOAD=1
    log_info "配置 IPv4 IPSet 于 ${zone} 区域"
  fi
  if [[ "${_FW_PERM_V6:-0}" -ne 1 ]]; then
    if ! firewall-cmd --permanent --new-ipset="${name6}" --type=hash:net \
      --option=family=inet6 --option=maxelem="${MAX_IP_LIMIT}" &>/dev/null; then
      log_error "创建 IPv6 IPSet 失败：${name6}"
      return 1
    fi
    _fw_state_mark_perm "${name6}" 1
    _FW_NEED_RELOAD=1
    log_info "配置 IPv6 IPSet 于 ${zone} 区域"
  fi

  # 现有永久 IPSet 的 maxelem 小于当前上限：firewalld 不支持原地调整，需解绑→删除→重建→重绑；
  # 否则调大 THREAT_MAX_ENTRIES 后写入会因 hash full 失败。
  # 重建后集合为空，同步清空永久快照，交由本轮 fw_apply 重新写入新列表。
  if [[ "${_FW_PERM_V4:-0}" -eq 1 && "${_FW_PERM_MAXELEM_V4:-}" =~ ^[0-9]+$ \
    && "${_FW_PERM_MAXELEM_V4}" -lt "${MAX_IP_LIMIT}" ]]; then
    if [[ "${_FW_BOUND_V4:-0}" -eq 1 ]]; then
      if ! firewall-cmd --permanent --zone="${zone}" \
        --remove-source="ipset:${name4}" &>/dev/null; then
        log_error "提高封禁上限时解绑 IPv4 IPSet 失败：${name4}"
        _fw_restore_structure_backup "$rebuild_backup" "$zone" || log_error "恢复重建前配置未完成"
        return 1
      fi
    fi
    if ! firewall-cmd --permanent --delete-ipset="${name4}" &>/dev/null; then
      log_error "提高封禁上限时删除 IPv4 IPSet 失败：${name4}"
      _fw_restore_structure_backup "$rebuild_backup" "$zone" || log_error "恢复重建前配置未完成"
      return 1
    fi
    if ! firewall-cmd --permanent --new-ipset="${name4}" --type=hash:net \
      --option=family=inet --option=maxelem="${MAX_IP_LIMIT}" &>/dev/null; then
      log_error "提高封禁上限时重建 IPv4 IPSet 失败：${name4}"
      _fw_restore_structure_backup "$rebuild_backup" "$zone" || log_error "恢复重建前配置未完成"
      return 1
    fi
    if ! firewall-cmd --permanent --zone="${zone}" \
      --add-source="ipset:${name4}" &>/dev/null; then
      log_error "提高封禁上限时重新绑定 IPv4 IPSet 失败：${name4}"
      _fw_restore_structure_backup "$rebuild_backup" "$zone" || log_error "恢复重建前配置未完成"
      return 1
    fi
    _FW_PERM_V4=1; _FW_BOUND_V4=1; _FW_PERM_MAXELEM_V4="${MAX_IP_LIMIT}"
    : > "${_FW_PERM_ENTRIES_V4}"; _FW_PERM_COUNT_V4=0
    _FW_NEED_RELOAD=1
    rebuilt=1
    log_info "封禁上限提高，重建 IPv4 IPSet"
  fi
  if [[ "${_FW_PERM_V6:-0}" -eq 1 && "${_FW_PERM_MAXELEM_V6:-}" =~ ^[0-9]+$ \
    && "${_FW_PERM_MAXELEM_V6}" -lt "${MAX_IP_LIMIT}" ]]; then
    if [[ "${_FW_BOUND_V6:-0}" -eq 1 ]]; then
      if ! firewall-cmd --permanent --zone="${zone}" \
        --remove-source="ipset:${name6}" &>/dev/null; then
        log_error "提高封禁上限时解绑 IPv6 IPSet 失败：${name6}"
        _fw_restore_structure_backup "$rebuild_backup" "$zone" || log_error "恢复重建前配置未完成"
        return 1
      fi
    fi
    if ! firewall-cmd --permanent --delete-ipset="${name6}" &>/dev/null; then
      log_error "提高封禁上限时删除 IPv6 IPSet 失败：${name6}"
      _fw_restore_structure_backup "$rebuild_backup" "$zone" || log_error "恢复重建前配置未完成"
      return 1
    fi
    if ! firewall-cmd --permanent --new-ipset="${name6}" --type=hash:net \
      --option=family=inet6 --option=maxelem="${MAX_IP_LIMIT}" &>/dev/null; then
      log_error "提高封禁上限时重建 IPv6 IPSet 失败：${name6}"
      _fw_restore_structure_backup "$rebuild_backup" "$zone" || log_error "恢复重建前配置未完成"
      return 1
    fi
    if ! firewall-cmd --permanent --zone="${zone}" \
      --add-source="ipset:${name6}" &>/dev/null; then
      log_error "提高封禁上限时重新绑定 IPv6 IPSet 失败：${name6}"
      _fw_restore_structure_backup "$rebuild_backup" "$zone" || log_error "恢复重建前配置未完成"
      return 1
    fi
    _FW_PERM_V6=1; _FW_BOUND_V6=1; _FW_PERM_MAXELEM_V6="${MAX_IP_LIMIT}"
    : > "${_FW_PERM_ENTRIES_V6}"; _FW_PERM_COUNT_V6=0
    _FW_NEED_RELOAD=1
    rebuilt=1
    log_info "封禁上限提高，重建 IPv6 IPSet"
  fi

  # 补缺失的 zone 绑定
  if [[ "${_FW_BOUND_V4:-0}" -ne 1 ]]; then
    if ! firewall-cmd --permanent --zone="${zone}" --add-source="ipset:${name4}" &>/dev/null; then
      log_error "绑定 IPv4 IPSet 到 ${zone} 区域失败：${name4}"
      return 1
    fi
    _fw_state_mark_bound "${name4}" 1
    _FW_NEED_RELOAD=1
  fi
  if [[ "${_FW_BOUND_V6:-0}" -ne 1 ]]; then
    if ! firewall-cmd --permanent --zone="${zone}" --add-source="ipset:${name6}" &>/dev/null; then
      log_error "绑定 IPv6 IPSet 到 ${zone} 区域失败：${name6}"
      return 1
    fi
    _fw_state_mark_bound "${name6}" 1
    _FW_NEED_RELOAD=1
  fi

  # 运行时缺失只能通过 reload 重建
  if [[ "${_FW_RUNTIME_V4:-0}" -ne 1 || "${_FW_RUNTIME_V6:-0}" -ne 1 ]]; then
    _FW_NEED_RELOAD=1
  fi
  # 待重试标记优先于其他判断：即使本轮无需重建也强制 reload
  if [[ "${pending}" -eq 1 ]]; then
    _FW_NEED_RELOAD=1
  fi

  if [[ "${_FW_NEED_RELOAD}" -eq 1 ]]; then
    if ! reload_firewalld 1; then
      log_error "Firewalld 重载失败"
      # 任何已修改永久配置/运行时缺失的重载失败都写入待重试标记（不再只限 rebuilt=1），
      # 否则新增绑定后 reload 失败时下一轮会误以为无需重载。
      if ! _fw_reload_pending_write; then
        log_warning "记录待重试重载标记失败：${pending_file}"
      fi
      return 1
    fi
    # reload 后运行时集合由永久配置重建：直接同步快照，避免额外查询
    fw_state_set_entries runtime IPv4 "${_FW_PERM_ENTRIES_V4}" || return 1
    fw_state_set_entries runtime IPv6 "${_FW_PERM_ENTRIES_V6}" || return 1
  fi
  # reload 已成功（含带标记的强制重试）：清除标记；删除失败只告警
  if [[ "${pending}" -eq 1 ]] && ! _fw_reload_pending_clear; then
    log_warning "清除待重试重载标记失败：${pending_file}"
  fi
  return 0
}

validate_zone() {
  local zone="${ZONE:-drop}"
  # 只检查本地 zone 文件，不调用 firewall-cmd
  if _fw_state_zone_file "$zone" >/dev/null 2>&1; then
    return 0
  fi
  log_error "无效 Firewalld 区域：${ZONE:-}"
  exit "${ERROR_GENERAL:-1}"
}

# ==================== Firewalld 集成 ====================

reload_firewalld() {
  local need_reload="${1:-0}"
  if [[ ${need_reload} -eq 1 ]]; then
    local cmd_output
    if ! cmd_output=$(firewall-cmd --reload 2>&1); then
      log_error "Firewalld 规则重载失败：${cmd_output}"
      return 1
    fi
    log_info "Firewalld 规则重载成功"
    # --reload 会清空 fail2ban（firewallcmd-ipset）写入的运行时规则，重启 fail2ban 让封禁恢复
    if service_is_active fail2ban; then
      service_ensure fail2ban restarted \
        || log_warning "Fail2ban 重启失败，其封禁规则可能未恢复，请手动重启 Fail2ban"
    fi
  fi
}


# 把待移除条目分成两组：与待新增条目重叠的（必须先删，否则 firewalld 判重叠拒绝新增）与其余的
# 参数：$1 - 待新增文件，$2 - 待移除文件，$3/$4 - 输出：先删组 / 后删组
_split_conflicting_removals() {
  local add_file="$1" del_file="$2" first_file="$3" rest_file="$4"
  {
    LC_ALL=C awk "${_THREAT_NET_AWK}"'netparse($1) { printf "%s %03d A %s\n", NKEY, NM, $1 }' "${add_file}"
    LC_ALL=C awk "${_THREAT_NET_AWK}"'{ if (netparse($1)) printf "%s %03d D %s\n", NKEY, NM, $1; else printf "~ 999 D %s\n", $1 }' "${del_file}"
  } | LC_ALL=C sort -k1,1 -k2,2n -k3,3 | LC_ALL=C awk -v first="${first_file}" -v rest="${rest_file}" "${_THREAT_NET_AWK}"'
    # 按网络地址、前缀升序扫描，栈中保存包含当前条目的上级网段；A/D 互为祖先即重叠
    {
      k = $1; m = $2 + 0; t = $3; o = $4
      if (k == "~") { dl[++nd] = o; next }
      while (sp > 0 && !netcontains(SK[sp], SM[sp], k, m)) { if (ST[sp] == "A") na--; sp-- }
      if (t == "D") { dl[++nd] = o; if (na > 0) hit[o] = 1 }
      else for (i = 1; i <= sp; i++) if (ST[i] == "D") hit[SO[i]] = 1
      sp++; SK[sp] = k; SM[sp] = m; ST[sp] = t; SO[sp] = o
      if (t == "A") na++
    }
    END {
      printf "" > first; printf "" > rest
      for (i = 1; i <= nd; i++) print dl[i] > (dl[i] in hit ? first : rest)
    }
  '
}

# 删除同步过程中创建的临时文件（缺失或空路径忽略）
_fw_sync_rm() {
  local f
  for f in "$@"; do
    if [[ -n "${f}" ]]; then
      rm -f -- "${f}" 2>/dev/null || true
    fi
  done
  return 0
}

# 同步单个作用域：按"期望集合 vs 当前集合"选择最小写入（设计 §6.3）
# 参数：$1 - permanent|runtime；$2 - IPSet 名；$3 - IPv4|IPv6；$4 - 新列表（每行一条）；$5 - 替换阈值
# 返回：0 成功（含无差异），1 失败（含写入失败与恢复失败）
# 语义：
#   - 无差异：不写入；
#   - 仅新增：一次 --add-entries-from-file；
#   - 有删除且当前集合条目数 <= 阈值：冲突先删 -> 新增 -> 其余删除，无空窗；
#   - 有删除且当前集合条目数 > 阈值：保存旧条目 -> 一次删除全部旧条目 -> 一次添加新文件，失败时用旧条目恢复。
fw_sync_scope() {
  local scope="${1:-}" ipset="${2:-}" family="${3:-}" new_file="${4:-}" threshold="${5:-}"
  local scope_desc="" old_entries="" old_count=0
  local -a scope_args=()
  local old_sorted="" new_sorted="" del_file="" add_file="" first_file="" rest_file="" old_backup=""
  local del_count=0 add_count=0 state_rc=0

  # 供 fw_apply_family 汇总本协议族的写入结论（每次进入本函数时重置）
  _FW_SCOPE_CHANGED=0
  _FW_SCOPE_ADD=0
  _FW_SCOPE_DEL=0

  case "${scope}" in
    permanent) scope_desc="永久配置"; scope_args=(--permanent) ;;
    runtime) scope_desc="运行时" ;;
    *) return 1 ;;
  esac
  case "${family}" in
    IPv4|ipv4) family="IPv4" ;;
    IPv6|ipv6) family="IPv6" ;;
    *) return 1 ;;
  esac
  [[ -n "${ipset}" && -r "${new_file}" ]] || return 1
  [[ "${threshold}" =~ ^[0-9]+$ ]] || threshold=4096

  # 独立调用时也先加载快照，避免把当前集合误当作空集（与 fw_apply_family 一致）
  _fw_state_ensure || state_rc=$?
  if [[ ${state_rc} -ne 0 ]]; then
    log_error "无法读取防火墙状态（Firewalld 未运行或无权限），跳过 ${family} IPSet（${scope_desc}）同步"
    return 1
  fi

  # 从快照取当前条目文件与规模（规模取当前 IPSet 条目数，代价由删除旧条目决定）
  if [[ "${scope}" == "permanent" ]]; then
    if [[ "${family}" == "IPv4" ]]; then
      old_entries="${_FW_PERM_ENTRIES_V4:-}"; old_count="${_FW_PERM_COUNT_V4:-0}"
    else
      old_entries="${_FW_PERM_ENTRIES_V6:-}"; old_count="${_FW_PERM_COUNT_V6:-0}"
    fi
  else
    if [[ "${family}" == "IPv4" ]]; then
      old_entries="${_FW_RUNTIME_ENTRIES_V4:-}"; old_count="${_FW_RUNTIME_COUNT_V4:-0}"
    else
      old_entries="${_FW_RUNTIME_ENTRIES_V6:-}"; old_count="${_FW_RUNTIME_COUNT_V6:-0}"
    fi
  fi
  [[ "${old_count}" =~ ^[0-9]+$ ]] || old_count=0

  old_sorted=$(_fw_state_tmp "fw_sync_old") || return 1
  new_sorted=$(_fw_state_tmp "fw_sync_new") || return 1
  del_file=$(_fw_state_tmp "fw_sync_del") || return 1
  add_file=$(_fw_state_tmp "fw_sync_add") || return 1
  first_file=$(_fw_state_tmp "fw_sync_first") || return 1
  rest_file=$(_fw_state_tmp "fw_sync_rest") || return 1
  : > "${old_sorted}"; : > "${new_sorted}"; : > "${del_file}"; : > "${add_file}"
  : > "${first_file}"; : > "${rest_file}"

  # 新文件为网段键序，快照条目为插入序；比较前各自按字节序排序再 comm
  if [[ -n "${old_entries}" && -r "${old_entries}" ]]; then
    LC_ALL=C sort -u -- "${old_entries}" > "${old_sorted}" || return 1
  fi
  LC_ALL=C sort -u -- "${new_file}" > "${new_sorted}" || return 1
  LC_ALL=C comm -23 "${old_sorted}" "${new_sorted}" > "${del_file}" || return 1
  LC_ALL=C comm -13 "${old_sorted}" "${new_sorted}" > "${add_file}" || return 1
  del_count=$(_fw_state_count "${del_file}")
  add_count=$(_fw_state_count "${add_file}")

  # 1) 无差异：不写入，也不改动快照（避免把不存在的集合标记为存在）
  if [[ "${del_count}" -eq 0 && "${add_count}" -eq 0 ]]; then
    log_detail "${family} IPSet（${scope_desc}）无差异，跳过写入（共 ${old_count} 条）"
    _fw_sync_rm "${old_sorted}" "${new_sorted}" "${del_file}" "${add_file}" "${first_file}" "${rest_file}"
    return 0
  fi

  # 2) 仅新增：每作用域一次 add
  if [[ "${del_count}" -eq 0 ]]; then
    if ! firewall-cmd "${scope_args[@]}" --ipset="${ipset}" \
      --add-entries-from-file="${add_file}" &>/dev/null; then
      log_error "向 ${family} IPSet（${scope_desc}）添加 ${add_count} 条新条目失败：${ipset}（现有封禁保持不变）"
      return 1
    fi
    fw_state_set_entries "${scope}" "${family}" "${new_file}" || return 1
    _FW_SYNC_CHANGED=1
    _FW_SCOPE_CHANGED=1; _FW_SCOPE_ADD=${add_count}; _FW_SCOPE_DEL=0
    log_detail "${family} IPSet（${scope_desc}）增量新增：新增 ${add_count} 条，移除 0 条（当前集合 ${old_count} 条）"
    _fw_sync_rm "${old_sorted}" "${new_sorted}" "${del_file}" "${add_file}" "${first_file}" "${rest_file}"
    return 0
  fi

  # 3) 有删除且当前集合 <= 阈值：冲突先删 -> 新增 -> 其余删除，无空窗
  if [[ "${old_count}" -le "${threshold}" ]]; then
    cp -- "${del_file}" "${rest_file}" || return 1
    if [[ -s "${add_file}" && -s "${del_file}" ]]; then
      if ! _split_conflicting_removals "${add_file}" "${del_file}" "${first_file}" "${rest_file}"; then
        log_error "计算 ${family} IPSet（${scope_desc}）冲突条目失败：${ipset}"
        return 1
      fi
    fi
    if [[ -s "${first_file}" ]] && ! firewall-cmd "${scope_args[@]}" --ipset="${ipset}" \
      --remove-entries-from-file="${first_file}" &>/dev/null; then
      log_error "从 ${family} IPSet（${scope_desc}）移除与新条目重叠的旧条目失败：${ipset}（现有封禁保持不变）"
      return 1
    fi
    if [[ -s "${add_file}" ]] && ! firewall-cmd "${scope_args[@]}" --ipset="${ipset}" \
      --add-entries-from-file="${add_file}" &>/dev/null; then
      log_error "向 ${family} IPSet（${scope_desc}）添加 ${add_count} 条条目失败：${ipset}（未移除其余旧条目）"
      if [[ -s "${first_file}" ]] && ! firewall-cmd "${scope_args[@]}" --ipset="${ipset}" \
        --add-entries-from-file="${first_file}" &>/dev/null; then
        log_warning "恢复已移除的 $(wc -l < "${first_file}") 条重叠旧条目失败：${ipset}"
      fi
      return 1
    fi
    if [[ -s "${rest_file}" ]] && ! firewall-cmd "${scope_args[@]}" --ipset="${ipset}" \
      --remove-entries-from-file="${rest_file}" &>/dev/null; then
      log_error "从 ${family} IPSet（${scope_desc}）移除 $(wc -l < "${rest_file}") 条过期条目失败：${ipset}（新条目已添加）"
      return 1
    fi
    fw_state_set_entries "${scope}" "${family}" "${new_file}" || return 1
    _FW_SYNC_CHANGED=1
    _FW_SCOPE_CHANGED=1; _FW_SCOPE_ADD=${add_count}; _FW_SCOPE_DEL=${del_count}
    log_detail "${family} IPSet（${scope_desc}）增量同步：新增 ${add_count} 条，移除 ${del_count} 条（当前集合 ${old_count} 条 ≤ 阈值 ${threshold}）"
    _fw_sync_rm "${old_sorted}" "${new_sorted}" "${del_file}" "${add_file}" "${first_file}" "${rest_file}"
    return 0
  fi

  # 4) 有删除且当前集合 > 阈值：保存旧条目 -> 一次删除全部 -> 一次添加新文件
  old_backup=$(_fw_state_tmp "fw_sync_backup") || return 1
  cp -- "${old_sorted}" "${old_backup}" || return 1
  if ! firewall-cmd "${scope_args[@]}" --ipset="${ipset}" \
    --remove-entries-from-file="${old_backup}" &>/dev/null; then
    log_error "从 ${family} IPSet（${scope_desc}）删除全部旧条目失败：${ipset}（现有封禁保持不变，未执行新增）"
    return 1
  fi
  if [[ -s "${new_sorted}" ]] && ! firewall-cmd "${scope_args[@]}" --ipset="${ipset}" \
    --add-entries-from-file="${new_sorted}" &>/dev/null; then
    log_error "向 ${family} IPSet（${scope_desc}）批量添加条目失败：${ipset}，正在恢复旧条目"
    if firewall-cmd "${scope_args[@]}" --ipset="${ipset}" \
      --add-entries-from-file="${old_backup}" &>/dev/null; then
      log_warning "已恢复 ${family} IPSet（${scope_desc}）旧条目：${ipset}"
    else
      log_error "恢复 ${family} IPSet（${scope_desc}）旧条目失败：${ipset}，将由下一轮重试"
    fi
    return 1
  fi
  fw_state_set_entries "${scope}" "${family}" "${new_file}" || return 1
  _FW_SYNC_CHANGED=1
  _FW_SCOPE_CHANGED=1; _FW_SCOPE_ADD=${add_count}; _FW_SCOPE_DEL=${del_count}
  log_detail "${family} IPSet（${scope_desc}）全量替换：新增 ${add_count} 条，移除 ${del_count} 条"
  _fw_sync_rm "${old_sorted}" "${new_sorted}" "${del_file}" "${add_file}" "${first_file}" "${rest_file}" "${old_backup}"
  return 0
}

# 应用一个协议族：先永久配置、后运行时；永久配置失败时不触碰运行时
# 参数：$1 - IPv4|IPv6；$2 - 新列表文件；返回：0 成功，1 失败
# 两个作用域都完成后，若能观察到差异则输出一行用户可读的结论（无变化不打印）
fw_apply_family() {
  local family="${1:-}" new_file="${2:-}" ipset="" threshold="" rc=0
  local rows=0 add_count=0 del_count=0 changed=0

  case "${family}" in
    IPv4|ipv4) family="IPv4" ;;
    IPv6|ipv6) family="IPv6" ;;
    *) return 1 ;;
  esac
  [[ -n "${new_file}" && -r "${new_file}" ]] || return 1

  _fw_state_ensure || rc=$?
  if [[ ${rc} -ne 0 ]]; then
    log_error "无法读取防火墙状态（Firewalld 未运行或无权限），跳过 ${family} 同步"
    return 1
  fi

  rows=$(_fw_state_count "${new_file}") || rows=0

  threshold="${THREAT_REPLACE_THRESHOLD:-4096}"
  if [[ "${family}" == "IPv4" ]]; then
    ipset="${IPSET_NAME_IPV4:-ipthreat_block_ipv4}"
  else
    ipset="${IPSET_NAME_IPV6:-ipthreat_block_ipv6}"
  fi

  if ! fw_sync_scope permanent "${ipset}" "${family}" "${new_file}" "${threshold}"; then
    log_error "${family} 永久配置同步失败，未修改运行时配置"
    return 1
  fi
  if [[ "${_FW_SCOPE_CHANGED:-0}" -eq 1 ]]; then
    changed=1; add_count="${_FW_SCOPE_ADD:-0}"; del_count="${_FW_SCOPE_DEL:-0}"
  fi
  if ! fw_sync_scope runtime "${ipset}" "${family}" "${new_file}" "${threshold}"; then
    log_error "${family} 运行时配置同步失败（永久配置已更新）"
    return 1
  fi
  if [[ "${_FW_SCOPE_CHANGED:-0}" -eq 1 && "${changed}" -eq 0 ]]; then
    changed=1; add_count="${_FW_SCOPE_ADD:-0}"; del_count="${_FW_SCOPE_DEL:-0}"
  fi
  if [[ "${changed}" -eq 1 ]]; then
    log_info "${family} 规则已更新：现有 ${rows} 条（新增 ${add_count} 条，移除 ${del_count} 条）"
  fi
  return 0
}

# 清理 drop 区域配置：仅在区域完全清空时删除自定义配置文件
cleanup_drop_zone_config() {
  local fw_dir="${_THREAT_FW_DIR:-/etc/firewalld}"
  local drop_xml_file="${fw_dir}/zones/${ZONE}.xml"
  local remaining_sources drop_zone_info need_reload=0 query_ok=1

  # 查询失败（firewalld 未运行/未安装）时不能把“查不到”当成“区域为空”，否则会误删用户配置
  if ! remaining_sources=$(firewall-cmd --permanent --zone="${ZONE}" --list-sources 2>/dev/null); then
    query_ok=0
    remaining_sources=""
  fi
  remaining_sources=$(printf '%s\n' "$remaining_sources" | grep -v '^$' || true)
  if ! drop_zone_info=$(firewall-cmd --permanent --zone="${ZONE}" --list-all 2>/dev/null); then
    query_ok=0
    drop_zone_info=""
  fi
  if [[ "$query_ok" -eq 0 ]]; then
    log_warning "无法确认 drop 区域状态（firewalld 查询失败），保留 ${drop_xml_file}，请手动检查"
    return 2
  fi

  # 非空的 services/ports/protocols/rich rules 行（为空时 firewall-cmd 输出 "  services: "）
  local has_rules
  has_rules=$(grep -E '^  (services|ports|protocols|rich rules):' <<< "${drop_zone_info}" \
    | grep -vE '^  (services|ports|protocols|rich rules): $' || true)

  if [[ -z "${remaining_sources}" && -z "${has_rules}" ]]; then
    if [[ -f "${drop_xml_file}" ]]; then
      # 只处理含 DebNAS ipset 引用的文件；用户自定义内容不能随文件一起删除
      local ipset_ref_re="<source[[:space:]]+ipset=\"(${IPSET_NAME_IPV4}|${IPSET_NAME_IPV6})\""
      if ! grep -qE "${ipset_ref_re}" "${drop_xml_file}" 2>/dev/null; then
        # firewalld 移除 source 后会把文件重写为系统默认内容；与系统定义完全一致时
        # 说明没有用户自定义内容，可以安全删除，避免留下与系统默认重复的 drop.xml
        local sys_drop_file="${_THREAT_SYS_ZONES_DIR:-/usr/lib/firewalld/zones}/${ZONE}.xml"
        if [[ -f "${sys_drop_file}" ]] && cmp -s -- "${drop_xml_file}" "${sys_drop_file}"; then
          log_info "drop 区域配置与系统默认一致，删除自定义文件：${drop_xml_file}"
          if ! rm -f "${drop_xml_file}"; then
            log_warning "删除 drop 区域配置文件失败：${drop_xml_file}，继续执行清理"
          fi
          return 0
        fi
        log_warning "drop 区域配置文件不是 DebNAS 生成，保留：${drop_xml_file}"
        return 0
      fi

      # 先剥离 DebNAS 的 ipset 引用；若文件仍有其他内容（short/description/
      # target/interface、服务规则或用户注释），保留文件，避免丢失用户配置。
      local filtered remainder
      filtered=$(grep -vE "^[[:space:]]*${ipset_ref_re}[[:space:]]*/?>[[:space:]]*$" \
        "${drop_xml_file}" 2>/dev/null || true)
      remainder=$(printf '%s\n' "${filtered}" \
        | grep -vE '^[[:space:]]*(<zone([[:space:]][^>]*)?>|</zone>)?[[:space:]]*$' || true)

      if [[ -n "${remainder}" ]]; then
        local wrc=0
        write_file_if_changed "${drop_xml_file}" "${filtered}"$'\n' "" 1 || wrc=$?
        if [[ ${wrc} -eq 0 ]]; then
          need_reload=1
          log_info "drop 区域仍有自定义配置，已仅移除 DebNAS ipset 引用：${drop_xml_file}"
        elif [[ ${wrc} -eq 1 ]]; then
          log_info "drop 区域配置文件无需改动：${drop_xml_file}"
        else
          log_warning "移除 drop 区域 ipset 引用失败：${drop_xml_file}"
          return 2
        fi
      else
        log_info "drop 区域已清空，删除自定义配置文件：${drop_xml_file}"
        if rm -f "${drop_xml_file}"; then
          need_reload=1
          local drop_old_file="${fw_dir}/zones/${ZONE}.xml.old"
          if [[ -f "${drop_old_file}" ]]; then
            rm -f "${drop_old_file}" 2>/dev/null || true
          fi
        else
          log_warning "删除 drop 区域配置文件失败：${drop_xml_file}，继续执行清理"
        fi
      fi
    fi
  elif [[ -n "${remaining_sources}" ]]; then
    log_info "drop 区域仍有其他来源，保留配置文件"
  fi
  [[ ${need_reload} -eq 1 ]]
}

remove_all_ips() {
  local zone="${ZONE:-drop}"
  local name4="${IPSET_NAME_IPV4:-ipthreat_block_ipv4}"
  local name6="${IPSET_NAME_IPV6:-ipthreat_block_ipv6}"
  local need_reload=0 cleanup_failed=0 rc=0 i label name perm bound entries old_file runtime
  local fam_labels=(IPv4 IPv6)
  local fam_names=("${name4}" "${name6}")
  local fam_perm=()
  local fam_bound=()
  local fam_runtime=()
  local fam_entries=()

  # 每次禁用都重新读取一次状态快照；查询失败立即终止，绝不把失败当作“不存在”
  fw_state_invalidate
  fw_state_load || rc=$?
  if [[ ${rc} -ne 0 ]]; then
    log_error "无法读取防火墙状态（Firewalld 未运行或无权限），未执行清理；请启动 Firewalld 后重试"
    fw_state_invalidate
    return 1
  fi

  if [[ "${_FW_PERM_V4:-0}" -ne 1 && "${_FW_PERM_V6:-0}" -ne 1 \
    && "${_FW_RUNTIME_V4:-0}" -ne 1 && "${_FW_RUNTIME_V6:-0}" -ne 1 \
    && "${_FW_BOUND_V4:-0}" -ne 1 && "${_FW_BOUND_V6:-0}" -ne 1 ]]; then
    log_info "未配置 IPSet"
    fw_state_invalidate
    return 0
  fi

  fam_perm=("${_FW_PERM_V4:-0}" "${_FW_PERM_V6:-0}")
  fam_bound=("${_FW_BOUND_V4:-0}" "${_FW_BOUND_V6:-0}")
  fam_runtime=("${_FW_RUNTIME_V4:-0}" "${_FW_RUNTIME_V6:-0}")
  fam_entries=("${_FW_PERM_ENTRIES_V4:-}" "${_FW_PERM_ENTRIES_V6:-}")

  # 对快照中存在的协议族依次执行：移除条目 -> 解绑（仅已绑定）-> 删除 IPSet
  for i in 0 1; do
    label="${fam_labels[$i]}"
    name="${fam_names[$i]}"
    perm="${fam_perm[$i]}"
    bound="${fam_bound[$i]}"
    runtime="${fam_runtime[$i]}"
    entries="${fam_entries[$i]}"
    old_file="${_THREAT_FW_DIR:-/etc/firewalld}/ipsets/${name}.xml.old"

    # 该协议族永久配置不存在但运行时仍有残留：不能早退报告成功，至少强制 reload 清掉运行时集合。
    # 同样仅清理可能残留的 .old 文件。
    if [[ "${perm}" -ne 1 ]]; then
      if [[ "${runtime}" -eq 1 || "${bound}" -eq 1 ]]; then
        need_reload=1
      fi
      if [[ -f "${old_file}" ]]; then
        rm -f "${old_file}" 2>/dev/null || true
      fi
      continue
    fi

    # 1) 移除条目：使用快照中的旧条目文件一次完成，不逐条、不重复查询
    if [[ -n "${entries}" && -s "${entries}" ]]; then
      if firewall-cmd --permanent --ipset="${name}" \
        --remove-entries-from-file="${entries}" &>/dev/null; then
        # 条目已从永久配置移除即标记 reload：即使随后解绑/删除失败，
        # reload 也会应用空集合，从而解除运行时仍生效的旧封禁。
        need_reload=1
      else
        # 仅在集合最终仍残留时才计为失败（删除失败会单独置位）；
        # 删除成功后条目已被清空，该失败降级为告警。
        log_warning "移除 ${label} IP 失败，继续执行清理"
      fi
    fi

    # 2) 解绑：仅在快照显示已绑定时执行
    if [[ "${bound}" -eq 1 ]]; then
      if firewall-cmd --permanent --zone="${zone}" \
        --remove-source="ipset:${name}" &>/dev/null; then
        need_reload=1
      else
        log_warning "解绑 ${label} IPSet 失败，继续执行清理"
        cleanup_failed=1
      fi
    fi

    # 3) 删除 IPSet
    if firewall-cmd --permanent --delete-ipset="${name}" &>/dev/null; then
      need_reload=1
      if [[ -f "${old_file}" ]]; then
        rm -f "${old_file}" 2>/dev/null || true
      fi
    else
      log_warning "删除 ${label} IPSet 失败，继续执行清理"
      cleanup_failed=1
    fi
  done

  # 4) 清理 drop 区域配置（保留用户自定义内容，仅骨架时删除文件）
  rc=0
  cleanup_drop_zone_config || rc=$?
  if [[ ${rc} -eq 2 ]]; then
    cleanup_failed=1
  elif [[ ${rc} -eq 0 ]]; then
    need_reload=1
  fi

  # 5) 按需 reload 一次，保持 reload 后重启 fail2ban 的既有语义
  #    reload 失败视为清理失败：运行时仍按旧条目 drop，不能报告已禁用
  if ! reload_firewalld "${need_reload}"; then
    log_warning "Firewalld 重载失败，运行时仍可能按旧条目封禁"
    cleanup_failed=1
  fi

  fw_state_invalidate
  if [[ ${cleanup_failed} -ne 0 ]]; then
    log_error "部分封禁条目未能清理（见上方错误），威胁 IP 未完全禁用"
    return 1
  fi
  log_success "已移除所有封禁 IP"
}


# 把 firewall-cmd --permanent 写出的永久配置登记到文件清单（debnas files 可见）
# 这些文件由 firewalld 自己写，不经 write_file_if_changed，只登记路径、不改写入方式；
# 重复登记由 manifest_add 忽略；禁用后记录保留（清单约定：文件删除后显示"已不存在"）
register_threat_manifest() {
  declare -F manifest_add &>/dev/null || return 0
  local fw_dir="${_THREAT_FW_DIR:-/etc/firewalld}" f
  for f in "${fw_dir}/ipsets/${IPSET_NAME_IPV4}.xml" "${fw_dir}/ipsets/${IPSET_NAME_IPV6}.xml" \
    "${fw_dir}/zones/${ZONE}.xml"; do
    [[ -f "$f" ]] && manifest_add "$f" "threat-ips"
  done
  return 0
}
