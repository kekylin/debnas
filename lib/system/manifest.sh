#!/bin/bash
# 功能：DebNAS 文件清单（记录被 DebNAS 写入/迁移过的系统文件，供 `debnas files` 展示）
# 说明：清单文件 ${DEBNAS_MANIFEST_FILE}（默认 /var/lib/debnas/manifest），每行一条：
#         <绝对路径>\t<首次登记时间>\t<来源模块>
#       同一路径只登记一次（保留首次时间与来源）；DebNAS 自有目录下的文件不登记。
#       登记失败从不影响调用方（清单是辅助信息，不能阻断配置写入）。
# 依赖: system/layout.sh（目录常量）

set -euo pipefail
IFS=$'\n\t'

# ==================== 内部函数 ====================

# DebNAS 自有目录列表（"路径|说明"），复用 layout.sh 的注册表
_manifest_own_dirs() {
  debnas_own_dirs
}

# 判断路径是否位于 DebNAS 自有目录内
# 参数：$1 - 绝对路径
# 返回：0 是，1 否
_manifest_is_own_path() {
  local path="$1" entry dir
  while IFS= read -r entry; do
    dir="${entry%%|*}"
    [[ -n "$dir" && "$dir" != "/" ]] || continue
    if [[ "$path" == "$dir" || "$path" == "$dir"/* ]]; then
      return 0
    fi
  done < <(_manifest_own_dirs)
  return 1
}

# 推断来源模块（优先 DEBNAS_MANIFEST_SOURCE，其次入口脚本路径）
# 输出：模块名
_manifest_source() {
  if [[ -n "${DEBNAS_MANIFEST_SOURCE:-}" ]]; then
    printf '%s' "$DEBNAS_MANIFEST_SOURCE"
    return 0
  fi
  # 参数展开取目录名/文件名（不 fork basename/dirname）
  local entry="${0:-unknown}" name
  case "$entry" in
    */modules/*/module.sh)
      name="${entry%/module.sh}"
      while [[ "$name" == */ ]]; do name="${name%/}"; done
      name="${name##*/}"
      ;;
    */modules/*.sh)
      name="${entry##*/}"
      name="${name%.sh}"
      ;;
    *)
      name="${entry%/}"
      name="${name##*/}"
      ;;
  esac
  printf '%s' "${name:-unknown}"
}

# 判断清单中是否已有该路径
# 参数：$1 - 路径
_manifest_has() {
  local path="$1"
  [[ -f "$DEBNAS_MANIFEST_FILE" ]] || return 1
  _DEBNAS_MF_PATH="$path" awk -F'\t' '
    BEGIN { p = ENVIRON["_DEBNAS_MF_PATH"]; found = 0 }
    $1 == p { found = 1; exit }
    END { exit(found ? 0 : 1) }
  ' "$DEBNAS_MANIFEST_FILE" 2>/dev/null
}

# ==================== 公共接口 ====================

# 登记一个被 DebNAS 写入/迁移的系统文件
# 参数：$1 - 绝对路径；$2 - 来源模块（可选，默认自动推断）
# 返回：始终 0
manifest_add() {
  local path="${1:-}" source="${2:-}"
  [[ -n "$path" && "$path" == /* ]] || return 0
  [[ "$path" != *$'\n'* && "$path" != *$'\t'* ]] || return 0
  [[ -n "${DEBNAS_MANIFEST_FILE:-}" ]] || return 0
  if _manifest_is_own_path "$path"; then
    return 0
  fi
  if _manifest_has "$path"; then
    return 0
  fi
  [[ -n "$source" ]] || source=$(_manifest_source)
  source="${source//[$'\t\n']/ }"

  local mf="$DEBNAS_MANIFEST_FILE" created=0
  if [[ ! -e "$mf" ]]; then
    mkdir -p -- "$(dirname -- "$mf")" 2>/dev/null || return 0
    created=1
  fi
  local ts
  printf -v ts '%(%Y-%m-%d %H:%M:%S)T' -1
  printf '%s\t%s\t%s\n' "$path" "$ts" "$source" >> "$mf" 2>/dev/null || return 0
  if [[ "$created" -eq 1 ]]; then
    chmod 640 -- "$mf" 2>/dev/null || true
  fi
  return 0
}

# 输出自有目录摘要（默认 debnas files 的第一段）
# 参数：无
# 返回：始终 0
_manifest_list_own_summary() {
  local dir desc state
  echo "== DebNAS 自有目录 =="
  while IFS='|' read -r dir desc; do
    [[ -n "$dir" ]] || continue
    if [[ -d "$dir" ]]; then state="存在"; else state="不存在"; fi
    printf '  %-32s %-8s %s\n' "$dir" "$state" "$desc"
  done < <(_manifest_own_dirs)
  echo
}

# 输出自有目录内文件明细（debnas files --all / --own）
# 参数：无
# 返回：始终 0
_manifest_list_own_files() {
  local path desc found type size mtime file link line
  echo "== DebNAS 自有目录（文件明细） =="
  while IFS='|' read -r path desc _ _; do
    [[ -n "$path" ]] || continue
    echo "  ${path}（${desc}）"
    if [[ ! -d "$path" ]]; then
      echo "    （不存在）"
      continue
    fi
    found=0
    while IFS= read -r line; do
      [[ -n "$line" ]] || continue
      found=1
      IFS=$'\t' read -r type size mtime file link <<< "$line"
      if [[ -n "$link" ]]; then
        printf '    %s %10s  %s  %s -> %s\n' "$type" "$size" "$mtime" "$file" "$link"
      else
        printf '    %s %10s  %s  %s\n' "$type" "$size" "$mtime" "$file"
      fi
    done < <(find "$path" \( -type f -o -type l \) \
      -printf '%y\t%s\t%TY-%Tm-%Td %TH:%TM\t%p\t%l\n' 2>/dev/null \
      | LC_ALL=C sort -t $'\t' -k4,4)
    [[ "$found" -eq 1 ]] || echo "    （空）"
  done < <(debnas_own_dir_specs)
  echo
}

# 输出修改过的系统文件
# 参数：无
# 返回：始终 0
_manifest_list_system() {
  local path first source exists
  echo "== 修改过的系统文件（原地修改，不保留原件） =="
  if [[ -s "$DEBNAS_MANIFEST_FILE" ]]; then
    # 读取时再去重一次（并发写入时可能出现重复行）
    while IFS=$'\t' read -r path first source; do
      [[ -n "$path" ]] || continue
      if [[ -e "$path" || -L "$path" ]]; then exists="存在"; else exists="已不存在"; fi
      printf '  %-44s %-8s 首次 %s  来源 %s\n' "$path" "$exists" "${first:-?}" "${source:-?}"
    done < <(awk -F'\t' '!seen[$1]++' "$DEBNAS_MANIFEST_FILE" 2>/dev/null | LC_ALL=C sort -t $'\t' -k1,1)
  else
    echo "  （暂无记录：清单只记录 v3 布局收敛之后写入的文件）"
  fi
  echo
}

# 输出 root crontab 中的 DebNAS 定时任务
# 参数：无
# 返回：始终 0
_manifest_list_cron() {
  local cron_lines="" marker="${CRON_MARKER:-# DEBNAS-CRON:}"
  echo "== 定时任务（root crontab 中的 DEBNAS-CRON 条目） =="
  cron_lines=$(crontab -l 2>/dev/null | grep -F "$marker" || true)
  if [[ -n "$cron_lines" ]]; then
    printf '%s\n' "$cron_lines" | sed 's/^/  /'
  else
    echo "  （无）"
  fi
  echo
}

# 输出审计目录
# 参数：无
# 返回：始终 0
_manifest_list_audit() {
  local hist_dir="${DEBNAS_HISTORY_DIR:-/var/log/history}" state
  echo "== 审计目录（原地保留） =="
  if [[ -d "$hist_dir" ]]; then state="存在"; else state="不存在"; fi
  printf '  %-32s %-8s %s\n' "$hist_dir" "$state" "命令历史审计（security 模块，/etc/profile 引用）"
}

# JSON 字符串转义（JSON Lines 输出使用）
# 参数：$1 - 原始字符串
# 输出：转义后的字符串
# 返回：始终 0
_manifest_json_escape() {
  local s="$1" out="" c hex="" i
  local LC_ALL=C
  for ((i = 0; i < ${#s}; i++)); do
    c="${s:i:1}"
    case "$c" in
      '\') out+='\\' ;;
      '"') out+='\"' ;;
      $'\n') out+='\n' ;;
      $'\r') out+='\r' ;;
      $'\t') out+='\t' ;;
      *)
        # JSON 字符串禁止原始 U+0000–001F 控制字符；其余控制字节转成 \uXXXX。
        if [[ "$c" < $'\x20' ]]; then
          printf -v hex '\\u%04x' "'$c"
          out+="$hex"
        else
          out+="$c"
        fi
        ;;
    esac
  done
  printf '%s' "$out"
}

# 输出 JSON Lines（每行一个对象，便于脚本逐行消费）
# 参数：$1-$4 - 是否输出自有目录/系统文件/定时任务/审计目录（0|1）
# 返回：始终 0
_manifest_list_json() {
  local show_own="$1" show_system="$2" show_cron="$3" show_audit="$4"
  local path desc perm retention exists type size mtime file link
  local first source line hist_dir

  if [[ "$show_own" -eq 1 ]]; then
    while IFS='|' read -r path desc perm retention; do
      [[ -n "$path" ]] || continue
      if [[ -d "$path" ]]; then exists=true; else exists=false; fi
      printf '{"kind":"own_dir","path":"%s","description":"%s","exists":%s,"permission":"%s","retention":"%s"}\n' \
        "$(_manifest_json_escape "$path")" "$(_manifest_json_escape "$desc")" \
        "$exists" "$(_manifest_json_escape "$perm")" "$(_manifest_json_escape "$retention")"
      [[ "$exists" == "true" ]] || continue
      while IFS= read -r line; do
        [[ -n "$line" ]] || continue
        IFS=$'\t' read -r type size mtime file link <<< "$line"
        [[ -n "$size" ]] || size=0
        printf '{"kind":"own_file","path":"%s","type":"%s","size":%s,"mtime":"%s","link":"%s"}\n' \
          "$(_manifest_json_escape "$file")" "$(_manifest_json_escape "$type")" \
          "$size" "$(_manifest_json_escape "$mtime")" "$(_manifest_json_escape "$link")"
      done < <(find "$path" \( -type f -o -type l \) \
        -printf '%y\t%s\t%TY-%Tm-%Td %TH:%TM\t%p\t%l\n' 2>/dev/null \
        | LC_ALL=C sort -t $'\t' -k4,4)
    done < <(debnas_own_dir_specs)
  fi

  if [[ "$show_system" -eq 1 && -s "$DEBNAS_MANIFEST_FILE" ]]; then
    while IFS=$'\t' read -r path first source; do
      [[ -n "$path" ]] || continue
      if [[ -e "$path" || -L "$path" ]]; then exists=true; else exists=false; fi
      printf '{"kind":"system_file","path":"%s","exists":%s,"first":"%s","source":"%s"}\n' \
        "$(_manifest_json_escape "$path")" "$exists" \
        "$(_manifest_json_escape "${first:-}")" "$(_manifest_json_escape "${source:-}")"
    done < <(awk -F'\t' '!seen[$1]++' "$DEBNAS_MANIFEST_FILE" 2>/dev/null | LC_ALL=C sort -t $'\t' -k1,1)
  fi

  if [[ "$show_cron" -eq 1 ]]; then
    while IFS= read -r line; do
      [[ -n "$line" ]] || continue
      printf '{"kind":"cron","line":"%s"}\n' "$(_manifest_json_escape "$line")"
    done < <(crontab -l 2>/dev/null | grep -F "${CRON_MARKER:-# DEBNAS-CRON:}" || true)
  fi

  if [[ "$show_audit" -eq 1 ]]; then
    hist_dir="${DEBNAS_HISTORY_DIR:-/var/log/history}"
    if [[ -d "$hist_dir" ]]; then exists=true; else exists=false; fi
    printf '{"kind":"audit_dir","path":"%s","exists":%s,"description":"命令历史审计"}\n' \
      "$(_manifest_json_escape "$hist_dir")" "$exists"
  fi
  return 0
}

# 输出分组文件清单
# 用法：manifest_list [--all|--own|--system|--cron|--audit] [--json]
#   --all     自有目录文件明细 + 系统文件 + 定时任务 + 审计目录（默认四段，但自有目录只列摘要）
#   --own     只列自有目录（含文件明细）
#   --system  只列修改过的系统文件
#   --cron    只列定时任务
#   --audit   只列审计目录
#   --json    以 JSON Lines 输出（每行一个对象）
# 返回：0 成功；1 未知参数
manifest_list() {
  local show_own=1 show_system=1 show_cron=1 show_audit=1 detailed=0 json=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --all)
        show_own=1; show_system=1; show_cron=1; show_audit=1; detailed=1
        shift
        ;;
      --own)
        show_own=1; show_system=0; show_cron=0; show_audit=0; detailed=1
        shift
        ;;
      --system)
        show_own=0; show_system=1; show_cron=0; show_audit=0
        shift
        ;;
      --cron)
        show_own=0; show_system=0; show_cron=1; show_audit=0
        shift
        ;;
      --audit)
        show_own=0; show_system=0; show_cron=0; show_audit=1
        shift
        ;;
      --json)
        json=1
        shift
        ;;
      *)
        log_warning "未知参数：$1"
        return 1
        ;;
    esac
  done

  if [[ "$json" -eq 1 ]]; then
    _manifest_list_json "$show_own" "$show_system" "$show_cron" "$show_audit"
    return 0
  fi

  if [[ "$show_own" -eq 1 ]]; then
    if [[ "$detailed" -eq 1 ]]; then
      _manifest_list_own_files
    else
      _manifest_list_own_summary
    fi
  fi
  [[ "$show_system" -eq 1 ]] && _manifest_list_system
  [[ "$show_cron" -eq 1 ]] && _manifest_list_cron
  [[ "$show_audit" -eq 1 ]] && _manifest_list_audit
  return 0
}
