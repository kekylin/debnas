#!/bin/bash
# 功能：通用用户界面工具库 — 菜单交互与输入
# Phase 2: 新增 read_key() 方向键捕获 + ui_menu() 交互菜单（局部刷新）

set -euo pipefail
IFS=$'\n\t'

# 依赖: core/logging.sh, ui/styles.sh（由 bootstrap.sh 加载）

# ═══════════════════════════════════════════════════════════════
# Phase 2 新增函数 — 方向键导航菜单
# ═══════════════════════════════════════════════════════════════

# 读取单个键盘按键（含方向键、Vim 兼容键）
# 输出（stdout）：UP / DOWN / ENTER / ESC / Q / REDRAW / NUM:n / OTHER:c
# 非终端 stdin 读到 EOF → 输出 "EOF" 并返回 1（安全退出）
# Phase 4: SIGWINCH 感知 — 检测 _UI_NEEDS_REDRAW 标志，返回 "REDRAW"
# 最后一次 read_key() 结果（供调用方读取，替代命令替换以规避子 shell 问题）
_READ_KEY_RESULT=""

read_key() {
  # Phase 4: 检查是否有待处理的 SIGWINCH 重绘
  if [[ "${_UI_NEEDS_REDRAW:-0}" -eq 1 ]]; then
    _READ_KEY_RESULT="REDRAW"
    return 0
  fi

  local key read_rc=0 read_ok=1
  if IFS= read -r -s -n 1 key; then
    read_ok=0
  else
    read_rc=$?
  fi
  if [[ "$read_ok" -ne 0 ]]; then
    if [[ "${_UI_NEEDS_REDRAW:-0}" -eq 1 ]]; then
      _READ_KEY_RESULT="REDRAW"
      return 0
    fi
    # SIGWINCH 标记优先；其余 >128 为被捕获信号（EINTR），1 才是 EOF/Pipe
    if (( read_rc > 128 )); then
      _READ_KEY_RESULT="EINTR"
    elif (( read_rc == 1 )); then
      _READ_KEY_RESULT="EOF"
    else
      _READ_KEY_RESULT="IOERR"
    fi
    return 1
  fi

  # 空 key：用户直接按 Enter（未输入任何字符），read -n 1 遇到分隔符 \n 立即返回
  # Bash 行为：读到分隔符之前没有普通字符 → key 为空串，退出码为 0
  if [[ -z "$key" ]]; then
    _READ_KEY_RESULT="ENTER"; return 0
  fi

  # ESC 序列：尝试读取更多字节（方向键为多字节序列）
  if [[ "$key" == $'\033' ]]; then
    local seq_prefix seq_final
    # 只读取一个引导字节（[ 或 O），避免连发方向键时吞掉后续完整序列
    if ! IFS= read -r -s -n 1 -t 0.05 seq_prefix; then
      _READ_KEY_RESULT="ESC"
      return 0
    fi
    if [[ "$seq_prefix" != "[" && "$seq_prefix" != "O" ]]; then
      _READ_KEY_RESULT="ESC"
      return 0
    fi
    if ! IFS= read -r -s -n 1 -t 0.05 seq_final; then
      _READ_KEY_RESULT="ESC"
      return 0
    fi
    # 带修饰键的方向键是 CSI 参数序列（如 \033[1;5A），把剩余参数字节消费掉，
    # 避免残留的 ";5A" 被后续 read_key 解析成 OTHER/数字跳转
    local seq_tail seq_bytes=0
    while [[ "$seq_final" =~ ^[0-9\;]$ ]]; do
      seq_bytes=$((seq_bytes + 1))
      if [[ $seq_bytes -gt 8 ]] || ! IFS= read -r -s -n 1 -t 0.05 seq_tail; then
        seq_final=""
        break
      fi
      seq_final="$seq_tail"
    done
    case "$seq_final" in
      A) _READ_KEY_RESULT="UP";    return 0 ;;  # 上（ANSI + 应用模式）
      B) _READ_KEY_RESULT="DOWN";  return 0 ;;  # 下
      C) _READ_KEY_RESULT="RIGHT"; return 0 ;;  # 右（预留）
      D) _READ_KEY_RESULT="LEFT";  return 0 ;;  # 左（预留）
      *) _READ_KEY_RESULT="ESC";   return 0 ;;  # 非方向键序列，不输出乱码
    esac
  elif [[ "$key" == $'\n' || "$key" == $'\r' ]]; then
    _READ_KEY_RESULT="ENTER"; return 0
  elif [[ "$key" == "q" || "$key" == "Q" ]]; then
    _READ_KEY_RESULT="Q"; return 0
  elif [[ "$key" == "j" || "$key" == "J" ]]; then
    _READ_KEY_RESULT="DOWN"; return 0    # Vim 风格：j = 下
  elif [[ "$key" == "k" || "$key" == "K" ]]; then
    _READ_KEY_RESULT="UP"; return 0      # Vim 风格：k = 上
  elif [[ "$key" =~ ^[1-9]$ ]]; then
    _READ_KEY_RESULT="NUM:$key"; return 0
  fi
  # 其他按键：输出 OTHER:c，由调用方决定是否处理（ui_confirm 依赖 OTHER:y / OTHER:n；
  # 旧实现返回空串，导致确认框的 Y/N 快捷键永远不生效）。ui_menu 对 OTHER 静默忽略（§5.4）
  _READ_KEY_RESULT="OTHER:$key"
  return 0
}


# ==================== ui_menu 状态与渲染辅助 ====================
# 状态放在 _UIM_* 全局变量中（ui_menu 进入时重置），辅助函数可用显式全局状态实现，
# 便于单测与复用；ui_menu 不支持同进程重入（菜单动作返回后才可能再次调用）。
# 计算可见窗口与滚动参数
_ui_menu_calc_visible() {
  _UIM_MAX_VISIBLE=$(( LINES - _UIM_HEADER_H - _UIM_CRUMB_LINES - _UIM_BOTTOM_LINES - _UIM_FOOTER_H ))
  [[ $_UIM_MAX_VISIBLE -lt 1 ]] && _UIM_MAX_VISIBLE=1
  if [[ $_UIM_COUNT -gt $_UIM_MAX_VISIBLE ]]; then
    _UIM_NEEDS_SCROLL=1
  else
    _UIM_NEEDS_SCROLL=0
    _UIM_SCROLL=0
    _UIM_TOP_IND=0; _UIM_BOT_IND=0
    _UIM_SLOTS=$_UIM_COUNT
    return
  fi

  # 计算指示器与可见槽位
  _UIM_TOP_IND=0; _UIM_BOT_IND=0
  [[ $_UIM_SCROLL -gt 0 ]] && _UIM_TOP_IND=1
  _UIM_SLOTS=$(( _UIM_MAX_VISIBLE - _UIM_TOP_IND ))
  if [[ $(( _UIM_SCROLL + _UIM_SLOTS )) -lt $_UIM_COUNT ]]; then
    _UIM_BOT_IND=1
    _UIM_SLOTS=$(( _UIM_MAX_VISIBLE - _UIM_TOP_IND - _UIM_BOT_IND ))
  fi
  [[ $_UIM_SLOTS -lt 1 ]] && _UIM_SLOTS=1
  return 0  # 避免以 && 结尾时返回 1（set -e 下会终止调用方）
}

# 确保焦点在可见窗口内（必要时调整 scroll_offset）
_ui_menu_clamp_scroll() {
  [[ $_UIM_NEEDS_SCROLL -eq 0 ]] && return
  # 焦点在可见窗口上方 → 向上滚动
  if [[ $_UIM_FOCUS -lt $_UIM_SCROLL ]]; then
    _UIM_SCROLL=$_UIM_FOCUS
  fi
  # 焦点在可见窗口下方 → 向下滚动
  if [[ $_UIM_FOCUS -ge $(( _UIM_SCROLL + _UIM_SLOTS )) ]]; then
    _UIM_SCROLL=$(( _UIM_FOCUS - _UIM_SLOTS + 1 ))
  fi
  # 边界钳位
  [[ $_UIM_SCROLL -lt 0 ]] && _UIM_SCROLL=0
  local max_offset=$(( _UIM_COUNT - _UIM_SLOTS ))
  [[ $max_offset -lt 0 ]] && max_offset=0
  [[ $_UIM_SCROLL -gt $max_offset ]] && _UIM_SCROLL=$max_offset
  # 重新计算指示器
  _UIM_TOP_IND=0; _UIM_BOT_IND=0
  [[ $_UIM_SCROLL -gt 0 ]] && _UIM_TOP_IND=1
  [[ $(( _UIM_SCROLL + _UIM_SLOTS )) -lt $_UIM_COUNT ]] && _UIM_BOT_IND=1
  return 0  # 避免以 && 结尾时返回 1（set -e 下会终止调用方）
}

# 判断项索引是否在可见窗口内
_ui_menu_item_visible() {
  local idx=$1
  if [[ $_UIM_NEEDS_SCROLL -eq 0 ]]; then
    return 0
  fi
  [[ $idx -ge $_UIM_SCROLL && $idx -lt $(( _UIM_SCROLL + _UIM_SLOTS )) ]]
}

# ---- 分组标题 / 分割线（不可选行） ----
# 约定：以 "==" 开头的项是分组标题（显示时去掉前缀）；内容恰为 "--" 的项是分割线。
# 两者都只占用一行、不参与焦点，也不会作为 ui_menu 的返回值。
_ui_menu_row_kind() {
  local idx="${1:-}" s=""
  [[ "$idx" =~ ^[0-9]+$ ]] && s="${_UIM_ITEMS[$idx]:-}"
  if [[ "$s" == "=="* ]]; then
    printf 'title'
  elif [[ "$s" == "--" ]]; then
    printf 'divider'
  else
    printf 'item'
  fi
}

_ui_menu_is_selectable() {
  local idx="${1:-}" s=""
  [[ "$idx" =~ ^[0-9]+$ ]] || return 1
  s="${_UIM_ITEMS[$idx]:-}"
  [[ -n "$s" && "$s" != "=="* && "$s" != "--" ]]
}

# 构建可选项序号表：_UIM_ORDINAL[项索引]=1..N（标题/分割线为 0），_UIM_SELECTABLE=可选项数
_ui_menu_build_ordinals() {
  local i n=0
  _UIM_ORDINAL=()
  for (( i = 0; i < _UIM_COUNT; i++ )); do
    if _ui_menu_is_selectable "$i"; then
      n=$((n + 1))
      _UIM_ORDINAL[$i]=$n
    else
      _UIM_ORDINAL[$i]=0
    fi
  done
  _UIM_SELECTABLE=$n
  return 0
}

# 从当前焦点沿方向查找下一个可选项（循环），结果写入 _UI_MENU_NEXT
# 参数：$1 - 1（向下）或 -1（向上）
_ui_menu_step_focus() {
  local dir="${1:-1}" i=$_UIM_FOCUS k
  for (( k = 0; k < _UIM_COUNT; k++ )); do
    i=$(( (i + dir + _UIM_COUNT) % _UIM_COUNT ))
    if _ui_menu_is_selectable "$i"; then
      _UI_MENU_NEXT=$i
      return 0
    fi
  done
  return 1
}

# 第一个可选项索引写入 _UI_MENU_NEXT；没有可选项时返回 1
_ui_menu_first_selectable() {
  local i
  for (( i = 0; i < _UIM_COUNT; i++ )); do
    if _ui_menu_is_selectable "$i"; then
      _UI_MENU_NEXT=$i
      return 0
    fi
  done
  return 1
}

# 按可选项序号（1-based）取项索引，写入 _UI_MENU_NEXT；越界返回 1
_ui_menu_index_by_ordinal() {
  local target="${1:-}" i
  [[ "$target" =~ ^[0-9]+$ ]] || return 1
  for (( i = 0; i < _UIM_COUNT; i++ )); do
    if [[ "${_UIM_ORDINAL[$i]:-0}" == "$target" ]]; then
      _UI_MENU_NEXT=$i
      return 0
    fi
  done
  return 1
}

# 重算可见窗口 + 滚动钳位 + 总行数
# 钳位后指示器出现会再缩小可见槽位，必须再钳位一次，否则焦点可能落在窗口外
_ui_menu_refresh_layout() {
  local prev_off=$_UIM_SCROLL prev_top=$_UIM_TOP_IND prev_bot=$_UIM_BOT_IND prev_slots=$_UIM_SLOTS
  local _iter
  for _iter in 1 2 3; do
    _ui_menu_calc_visible
    local cur_off=$_UIM_SCROLL cur_top=$_UIM_TOP_IND cur_bot=$_UIM_BOT_IND cur_slots=$_UIM_SLOTS
    _ui_menu_clamp_scroll
    if [[ $_UIM_SCROLL -eq $cur_off && $_UIM_TOP_IND -eq $cur_top \
      && $_UIM_BOT_IND -eq $cur_bot && $_UIM_SLOTS -eq $cur_slots ]]; then
      break
    fi
  done
  _ui_menu_calc_visible
  _UIM_SCROLL_CHANGED=0
  if [[ $_UIM_SCROLL -ne $prev_off || $_UIM_TOP_IND -ne $prev_top \
    || $_UIM_BOT_IND -ne $prev_bot || $_UIM_SLOTS -ne $prev_slots ]]; then
    _UIM_SCROLL_CHANGED=1
  fi
  if [[ $_UIM_NEEDS_SCROLL -eq 0 ]]; then
    _UIM_TOTAL_LINES=$(( _UIM_CRUMB_LINES + _UIM_COUNT + _UIM_BOTTOM_LINES ))
    _UI_MENU_VISIBLE_LINES=$_UIM_COUNT
  else
    _UIM_TOTAL_LINES=$(( _UIM_CRUMB_LINES + _UIM_TOP_IND + _UIM_SLOTS + _UIM_BOT_IND + _UIM_BOTTOM_LINES ))
    _UI_MENU_VISIBLE_LINES=$(( _UIM_TOP_IND + _UIM_SLOTS + _UIM_BOT_IND ))
  fi
}

# ---- 行号映射（0-based，Content 区域内） ----
# 0: 面包屑, 1: (空行), _UIM_CRUMB_LINES+...: 菜单项/指示器, _UIM_TOTAL_LINES-1: 底部标签
_ui_menu_item_to_line() {
  local idx=$1
  if [[ $_UIM_NEEDS_SCROLL -eq 0 ]]; then
    echo $(( _UIM_CRUMB_LINES + idx ))
  else
    echo $(( _UIM_CRUMB_LINES + _UIM_TOP_IND + idx - _UIM_SCROLL ))
  fi
}

# ---- 按内容栏宽度截断菜单项，避免窄终端折行破坏行数假设 ----
_UI_MENU_FIT_TEXT=""
_ui_menu_fit_item() {
  local idx=$1 focused=0 avail num digits text kind
  kind=$(_ui_menu_row_kind "$idx")
  [[ "${_UI_CONTENT_WIDTH:-0}" -gt 0 ]] || _ui_compute_width
  text="${_UIM_ITEMS[$idx]}"

  # 分组标题：去掉 "==" 前缀，按普通项缩进显示（不参与焦点样式）
  if [[ "$kind" == "title" ]]; then
    text="${text#==}"
    text="${text# }"
    avail=$(( _UI_CONTENT_WIDTH - _UI_ITEM_X ))
    (( avail < 1 )) && avail=1
    _ui_fit_text "$text" "$avail"
    _UI_MENU_FIT_TEXT="$_UI_FIT_TEXT"
    return 0
  fi
  # 分割线由 _ui_menu_rule_text 生成，不按项宽截断
  if [[ "$kind" == "divider" ]]; then
    _UI_MENU_FIT_TEXT=""
    return 0
  fi

  [[ "$idx" -eq "$_UIM_FOCUS" ]] && focused=1
  if [[ "${_UI_COMPACT_MODE:-0}" -eq 1 ]]; then
    num="${_UIM_ORDINAL[$idx]:-$((idx + 1))}"; digits=${#num}
    avail=$(( _UI_CONTENT_WIDTH - _UI_COMPACT_X - digits - 2 ))
  elif [[ "$focused" -eq 1 ]]; then
    avail=$(( _UI_CONTENT_WIDTH - _UI_BREAD_X - 2 ))
  else
    avail=$(( _UI_CONTENT_WIDTH - _UI_ITEM_X ))
  fi
  (( avail < 1 )) && avail=1
  _ui_fit_text "$text" "$avail"
  _UI_MENU_FIT_TEXT="$_UI_FIT_TEXT"
}

# 分割线字符：UTF-8 locale 用 ─，其它环境回退为 -
_ui_menu_rule_char() {
  local loc="${LC_ALL:-${LC_CTYPE:-${LANG:-}}}"
  loc="${loc,,}"
  if [[ "$loc" == *utf-8* || "$loc" == *utf8* ]]; then
    printf '─'
  else
    printf '-'
  fi
}

# 生成指定宽度的分割线到 _UI_MENU_RULE_TEXT
_ui_menu_rule_text() {
  local width="${1:-0}" ch pad
  if (( width < 1 )); then
    _UI_MENU_RULE_TEXT=""
    return 0
  fi
  ch=$(_ui_menu_rule_char)
  printf -v pad '%*s' "$width" ''
  _UI_MENU_RULE_TEXT="${pad// /$ch}"
  return 0
}

# 按行类型输出一行（供全量渲染与局部刷新共用）
_ui_menu_print_row() {
  local idx="${1:-}" kind
  kind=$(_ui_menu_row_kind "$idx")
  [[ "${_UI_CONTENT_WIDTH:-0}" -gt 0 ]] || _ui_compute_width

  if [[ "$kind" == "divider" ]]; then
    # 紧凑模式隐藏分割线，但保留占位行数，避免布局行数错位
    if [[ "${_UI_COMPACT_MODE:-0}" -eq 1 ]]; then
      _ui_print '\n'
      return 0
    fi
    _ui_menu_rule_text $(( _UI_CONTENT_WIDTH - _UI_ITEM_X ))
    _ui_print '%*s%b%s%b\n' "$_UI_ITEM_X" '' "$COLOR_DIM" "$_UI_MENU_RULE_TEXT" "$COLOR_RESET"
    return 0
  fi

  _ui_menu_fit_item "$idx"
  if [[ "$kind" == "title" ]]; then
    _ui_print '%*s%b%s%b\n' "$_UI_ITEM_X" '' "$COLOR_DIM" "$_UI_MENU_FIT_TEXT" "$COLOR_RESET"
    return 0
  fi

  if [[ "${_UI_COMPACT_MODE:-0}" -eq 1 ]]; then
    local num="${_UIM_ORDINAL[$idx]:-$((idx + 1))}"
    if [[ $idx -eq $_UIM_FOCUS ]]; then
      _ui_print '%*s%b%d. %s%b\n' "$_UI_COMPACT_X" '' "$COLOR_CYAN" "$num" "$_UI_MENU_FIT_TEXT" "$COLOR_RESET"
    else
      _ui_print '%*s%d. %s\n' "$_UI_COMPACT_X" '' "$num" "$_UI_MENU_FIT_TEXT"
    fi
  else
    if [[ $idx -eq $_UIM_FOCUS ]]; then
      _ui_print '%*s%b> %s%b\n' "$_UI_BREAD_X" '' "$COLOR_CYAN" "$_UI_MENU_FIT_TEXT" "$COLOR_RESET"
    else
      _ui_print '%*s%s\n' "$_UI_ITEM_X" '' "$_UI_MENU_FIT_TEXT"
    fi
  fi
}

# ---- 全量渲染 Content 区域 ----
_ui_menu_render_all() {
  local i
  # 面包屑
  if [[ -n "$_UIM_BREADCRUMB" ]]; then
    [[ "${_UI_CONTENT_WIDTH:-0}" -gt 0 ]] || _ui_compute_width
    _ui_fit_text "$_UIM_BREADCRUMB" "$(( _UI_CONTENT_WIDTH - _UI_BREAD_X ))"
    _ui_print '%*s%b%s%b\n' "$_UI_BREAD_X" '' "$COLOR_DIM" "$_UI_FIT_TEXT" "$COLOR_RESET"
  fi

  if [[ $_UIM_NEEDS_SCROLL -eq 0 ]]; then
    # 无滚动：渲染全部项
    for i in "${!_UIM_ITEMS[@]}"; do
      _ui_menu_print_row "$i"
    done
  else
    # 滚动模式：只渲染可见项 + 指示器
    if [[ $_UIM_TOP_IND -eq 1 ]]; then
      _ui_print '%*s%b↑ 更多%b\n' "$_UI_ITEM_X" '' "$COLOR_DIM" "$COLOR_RESET"
    fi
    for (( i = _UIM_SCROLL; i < _UIM_SCROLL + _UIM_SLOTS; i++ )); do
      _ui_menu_print_row "$i"
    done
    if [[ $_UIM_BOT_IND -eq 1 ]]; then
      _ui_print '%*s%b↓ 更多%b\n' "$_UI_ITEM_X" '' "$COLOR_DIM" "$COLOR_RESET"
    fi
  fi

  # 底部标签（仅一级菜单在"有新版本"时显示绿点）
  if [[ -n "$_UIM_BACK_LABEL" ]]; then
    _UI_FOOTER_UPDATE_DOT=0
    _ui_render ui_footer "↑↓ 选择  Enter 确认  Esc 返回"
  elif [[ "$_UIM_ENABLE_QUIT" -eq 1 ]]; then
    if [[ -z "$_UIM_BREADCRUMB" && -n "${_UI_UPDATE_HINT:-}" ]]; then
      _UI_FOOTER_UPDATE_DOT=1
    else
      _UI_FOOTER_UPDATE_DOT=0
    fi
    _ui_render ui_footer "↑↓ 选择  Enter 确认  Q 退出"
  fi
}

# ---- 局部刷新：重绘单行 ----
# $1 = 渲染行号 (0-based), $2 = 行类型 (item/breadcrumb/bottom/scroll_indicator)
# $3 = 项索引 (仅 item 类型，scroll_indicator 时传递 "top" 或 "bottom")
_ui_menu_draw_line() {
  local line=$1 type=$2 idx=$3

  local up_count=$(( _UIM_TOTAL_LINES - line ))
  _ui_print '\033[%dA' "$up_count"
  _ui_print '\r\033[K'

  case "$type" in
    _UIM_BREADCRUMB)
      _ui_print '%*s%b%s%b\n' "$_UI_BREAD_X" '' "$COLOR_DIM" "$_UIM_BREADCRUMB" "$COLOR_RESET"
      ;;
    bottom)
      if [[ -n "$_UIM_BACK_LABEL" ]]; then
        _UI_FOOTER_UPDATE_DOT=0
        _ui_render ui_footer "↑↓ 选择  Enter 确认  Esc 返回"
      elif [[ "$_UIM_ENABLE_QUIT" -eq 1 ]]; then
        if [[ -z "$_UIM_BREADCRUMB" && -n "${_UI_UPDATE_HINT:-}" ]]; then
          _UI_FOOTER_UPDATE_DOT=1
        else
          _UI_FOOTER_UPDATE_DOT=0
        fi
        _ui_render ui_footer "↑↓ 选择  Enter 确认  Q 退出"
      fi
      ;;
    scroll_indicator)
      if [[ "$idx" == "top" ]]; then
        _ui_print '%*s%b↑ 更多%b\n' "$_UI_ITEM_X" '' "$COLOR_DIM" "$COLOR_RESET"
      else
        _ui_print '%*s%b↓ 更多%b\n' "$_UI_ITEM_X" '' "$COLOR_DIM" "$COLOR_RESET"
      fi
      ;;
    item)
      _ui_menu_print_row "$idx"
      ;;
  esac
}

# ---- 局部刷新：焦点移动（仅重写旧行和新行） ----
# 若滚动窗口发生变化，局部刷新会留下旧窗口/指示器，必须整块重绘
_ui_menu_move_focus() {
  local old_idx=$1 new_idx=$2

  if [[ $_UIM_SCROLL_CHANGED -eq 1 ]]; then
    _ui_menu_redraw_in_place
    return
  fi

  if ! _ui_menu_item_visible "$old_idx"; then
    _ui_menu_redraw_in_place
    return
  fi

  local old_item_line new_item_line
  old_item_line=$(_ui_menu_item_to_line "$old_idx")
  new_item_line=$(_ui_menu_item_to_line "$new_idx")

  _ui_print '\033[u'
  _ui_menu_draw_line "$old_item_line" "item" "$old_idx"
  _ui_print '\033[u'
  _ui_menu_draw_line "$new_item_line" "item" "$new_idx"
  _ui_print '\033[u'
}

# ---- 整块重绘菜单内容（滚动窗口/指示器/行数变化时使用） ----
_ui_menu_redraw_in_place() {
  if [[ "${_UI_CURSOR_SAVED:-0}" -eq 1 ]]; then
    _ui_print '\033[u'
    [[ $_UIM_LAST_TOTAL -gt 0 ]] && _ui_print '\033[%dA' "$_UIM_LAST_TOTAL"
    _ui_print '\r\033[J'
  else
    _ui_print '\033[H\033[J'
    ui_header
  fi
  _ui_menu_refresh_layout
  _ui_menu_render_all
  _ui_print '\033[s'
  _UI_CURSOR_SAVED=1
  _UIM_LAST_TOTAL=$_UIM_TOTAL_LINES
}

# ---- 全量重绘辅助（更新 _UIM_TOTAL_LINES + 渲染 + 保存光标） ----
_ui_menu_full_redraw() {
  _ui_menu_refresh_layout
  _ui_menu_render_all
  _ui_print '\033[s'
  _UI_CURSOR_SAVED=1
  _UIM_LAST_TOTAL=$_UIM_TOTAL_LINES
}

# ═══════════════════════════════════════════════════════════════
# ui_menu — 交互式菜单（方向键导航 + 局部刷新）
# ═══════════════════════════════════════════════════════════════

# 交互式菜单（方向键导航 + 局部刷新）
# 参数：$1           — 面包屑标题（空串 = 主菜单，不显示面包屑）
#       shift 后剩余  — 菜单项列表
# 环境变量：
#   UI_MENU_QUIT=1          — 启用 Q 退出（仅主菜单设置）
#   UI_MENU_BACK_LABEL      — 返回按钮标签（默认 ""；子菜单传空时回退为 "← 返回上级"，
#                             保证任何有面包屑的菜单都能按 Esc 退出）
# 输出（stdout）：选中的索引（0-based）
# 退出码：0=正常选择, 254=返回上级(Esc), 255=退出程序(Q)
ui_menu() {
  if declare -F _ui_register_cursor_trap &>/dev/null; then _ui_register_cursor_trap; fi
  _UIM_BREADCRUMB="${1:-}"
  if (( $# )); then
    shift
  fi
  _UIM_ITEMS=("$@")
  _UIM_COUNT="${#_UIM_ITEMS[@]}"
  _UIM_BACK_LABEL="${UI_MENU_BACK_LABEL:-}"
  _UIM_ENABLE_QUIT="${UI_MENU_QUIT:-0}"

  # 子菜单（有面包屑）必须始终可返回：调用方遗漏 UI_MENU_BACK_LABEL 时使用默认值，
  # 否则 Esc 与 Q 都不生效，用户只能 Ctrl+C 退出（bbr 子菜单曾因此无法退出）
  if [[ -n "$_UIM_BREADCRUMB" && -z "$_UIM_BACK_LABEL" && "$_UIM_ENABLE_QUIT" -ne 1 ]]; then
    _UIM_BACK_LABEL="← 返回上级"
  fi

  # 导出菜单快照静态数据（供 _ui_print_menu_snapshot() 使用）
  _UI_MENU_SNAPSHOT_ITEMS=("${_UIM_ITEMS[@]}")
  _UI_MENU_SNAPSHOT_BREADCRUMB="$_UIM_BREADCRUMB"

  # 空菜单：直接返回
  if [[ $_UIM_COUNT -eq 0 ]]; then
    return 254
  fi

  # 构建可选项序号表，并定位第一个可选项（全是标题/分割线时按空菜单处理）
  _ui_menu_build_ordinals
  if ! _ui_menu_first_selectable; then
    return 254
  fi

  ui_detect_size
  _ui_terminal_echo_off
  # 菜单期间隐藏光标：否则菜单底部会留下一个闪烁的光标/空行，看起来像输入行，
  # 与一级/二级菜单（ui_screen_init 隐藏光标）风格不一致
  cursor_hide
  if [[ "${UI_MENU_BLANK_BEFORE:-0}" -eq 1 ]]; then
    _ui_print '\n'
  fi

  _UIM_FOCUS=$_UI_MENU_NEXT  # 当前焦点（_UIM_ITEMS 数组索引，必定是可选项）
  _UIM_OLD_FOCUS=-1      # 上一次焦点（用于局部刷新）
  _UIM_TOTAL_LINES=0     # 渲染总行数（面包屑 + 菜单项/指示器 + 底部标签）

  # ---- 计算渲染行数 ----
  # Phase 4: 紧凑模式下面包屑后无空行（_UIM_CRUMB_LINES 由 2 降为 1）
  _UIM_CRUMB_LINES=0
  if [[ -n "$_UIM_BREADCRUMB" ]]; then
    if [[ "${_UI_COMPACT_MODE:-0}" -eq 1 ]]; then
      _UIM_CRUMB_LINES=1  # 仅面包屑文字，无空行
    else
      _UIM_CRUMB_LINES=1  # 仅面包屑文字，无空行
    fi
  fi
  _UIM_BOTTOM_LINES=0
  if [[ -n "$_UIM_BACK_LABEL" || "$_UIM_ENABLE_QUIT" -eq 1 ]]; then
    _UIM_BOTTOM_LINES=1
  fi

  # ---- 长菜单滚动状态（§4.2.3） ----
  _UIM_HEADER_H=4   # 正常模式：1 空行 + DebNAS + 2 空行
  if [[ "${_UI_COMPACT_MODE:-0}" -eq 1 ]]; then
    _UIM_HEADER_H=3       # 紧凑模式：1 空行 + DebNAS + 1 空行
  fi
  _UIM_FOOTER_H=1
  _UIM_SCROLL=0   # 首个可见项索引
  _UIM_MAX_VISIBLE=0     # 可见窗口可容纳的最大项数
  _UIM_NEEDS_SCROLL=0    # 是否需要滚动
  _UIM_TOP_IND=0         # 顶部指示器行数（0/1）
  _UIM_BOT_IND=0         # 底部指示器行数（0/1）
  _UIM_SLOTS=0   # 实际可见项数（扣除指示器后）
  _UIM_SCROLL_CHANGED=0  # 本次布局调整是否改变了滚动窗口
  _UIM_LAST_TOTAL=0

  # ═══════════════ 首次渲染 ═══════════════
  _ui_menu_full_redraw
  if [[ -n "$_UIM_BREADCRUMB" ]]; then
    _ui_a11y_announce "子菜单: ${_UIM_BREADCRUMB}，共 ${_UIM_SELECTABLE} 项，当前焦点: ${_UIM_ITEMS[$_UIM_FOCUS]}"
  else
    _ui_a11y_announce "主菜单，共 ${_UIM_SELECTABLE} 项，当前焦点: ${_UIM_ITEMS[$_UIM_FOCUS]}"
  fi

  # ═══════════════ 主循环 ═══════════════
  while true; do
    local key
    # EOF 时 read_key 返回 1，结果仍通过 _READ_KEY_RESULT="EOF" 传递
    read_key || true
    key="$_READ_KEY_RESULT"

    case "$key" in
      EOF)
        _UI_MENU_SNAPSHOT_FOCUSED=$_UIM_FOCUS
        _ui_terminal_echo_on
        cursor_show
        return 255
        ;;
      EINTR)
        # 被捕获的中断信号（例如 resize/INT 处理已返回）：继续等待输入，不映射成 Q/EOF。
        continue
        ;;
      IOERR)
        _UI_MENU_SNAPSHOT_FOCUSED=$_UIM_FOCUS
        _ui_terminal_echo_on
        cursor_show
        return 1
        ;;
      REDRAW)
        _UI_NEEDS_REDRAW=0
        # 尺寸变化后整屏重绘：清屏 → 重新检测尺寸/紧凑模式 → Header → 菜单
        # 只重绘菜单内容会在旧帧下方再叠一帧，屏幕上出现重复菜单
        ui_detect_size
        if ui_is_compact_mode; then
          _UI_COMPACT_MODE=1
          _UIM_HEADER_H=3
        else
          _UI_COMPACT_MODE=0
          _UIM_HEADER_H=4
        fi
        # 面包屑固定占 1 行（紧凑模式同样无空行）
        _UIM_CRUMB_LINES=0
        if [[ -n "$_UIM_BREADCRUMB" ]]; then
          _UIM_CRUMB_LINES=1
        fi
        _ui_print '\033[H\033[J'
        ui_header
        _ui_menu_full_redraw
        _ui_a11y_announce "屏幕已刷新，焦点: ${_UIM_ITEMS[$_UIM_FOCUS]} ($((_UIM_ORDINAL[$_UIM_FOCUS]))/${_UIM_SELECTABLE})"
        ;;
      UP)
        _UIM_OLD_FOCUS=$_UIM_FOCUS
        if _ui_menu_step_focus -1; then
          _UIM_FOCUS=$_UI_MENU_NEXT
        fi
        _ui_menu_refresh_layout
        _ui_menu_move_focus "$_UIM_OLD_FOCUS" "$_UIM_FOCUS"
        _ui_a11y_announce "焦点: ${_UIM_ITEMS[$_UIM_FOCUS]} ($((_UIM_ORDINAL[$_UIM_FOCUS]))/${_UIM_SELECTABLE})"
        ;;
      DOWN)
        _UIM_OLD_FOCUS=$_UIM_FOCUS
        if _ui_menu_step_focus 1; then
          _UIM_FOCUS=$_UI_MENU_NEXT
        fi
        _ui_menu_refresh_layout
        _ui_menu_move_focus "$_UIM_OLD_FOCUS" "$_UIM_FOCUS"
        _ui_a11y_announce "焦点: ${_UIM_ITEMS[$_UIM_FOCUS]} ($((_UIM_ORDINAL[$_UIM_FOCUS]))/${_UIM_SELECTABLE})"
        ;;
      ENTER)
        _UI_MENU_SNAPSHOT_FOCUSED=$_UIM_FOCUS
        _ui_terminal_echo_on
        cursor_show
        if [[ -n "${UI_MENU_RESULT_FILE:-}" ]]; then
          if ! printf '%s\n' "$_UIM_FOCUS" 2>/dev/null > "$UI_MENU_RESULT_FILE"; then
            # 结果文件写失败时不能回退 stdout（调用方读的是文件，会拿到空值）；
            # 明确返回非 0，由 ui_menu_select 报错，调用方不得执行任何默认动作。
            if declare -F log_warning &>/dev/null; then
              log_warning "写入菜单结果文件失败：${UI_MENU_RESULT_FILE}"
            fi
            return 1
          fi
        else
          printf '%s\n' "$_UIM_FOCUS"
        fi
        return 0
        ;;
      ESC)
        if [[ -n "$_UIM_BACK_LABEL" ]]; then
          _UI_MENU_SNAPSHOT_FOCUSED=$_UIM_FOCUS
          _ui_terminal_echo_on
          cursor_show
          return 254
        fi
        ;;
      Q)
        if [[ "$_UIM_ENABLE_QUIT" -eq 1 ]]; then
          _UI_MENU_SNAPSHOT_FOCUSED=$_UIM_FOCUS
          _ui_terminal_echo_on
          cursor_show
          return 255
        fi
        ;;
      NUM:*)
        local num="${key#NUM:}"
        # 数字键按“第 N 个可选项”跳转，标题/分割线不计入序号
        if _ui_menu_index_by_ordinal "$num"; then
          _UIM_OLD_FOCUS=$_UIM_FOCUS
          _UIM_FOCUS=$_UI_MENU_NEXT
          _ui_menu_refresh_layout
          _ui_menu_move_focus "$_UIM_OLD_FOCUS" "$_UIM_FOCUS"
          _ui_a11y_announce "跳转至: ${_UIM_ITEMS[$_UIM_FOCUS]} ($((_UIM_ORDINAL[$_UIM_FOCUS]))/${_UIM_SELECTABLE})"
        fi
        ;;
    esac
  done
}

# ==================== 子菜单选择器 ====================

# 显示子菜单并把选择写入调用方变量（结果临时文件由本函数创建与清理）
# 用法：ui_menu_select <结果变量> <临时文件前缀> <面包屑> [菜单项...]
# 环境：UI_MENU_BLANK_BEFORE / UI_MENU_QUIT 照常生效；
#       UI_MENU_RESULT_SUFFIX 可覆盖临时文件后缀（默认 .tmp）
# 返回：0 已选择（结果变量为选择文本）
#       254 Esc / 255 Q 等 ui_menu 返回码原样透传，由调用方决定返回上级或退出
#       1 临时文件创建失败
ui_menu_select() {
  local __var="${1:?ui_menu_select: 缺少结果变量名}"
  local prefix="${2:?ui_menu_select: 缺少临时文件前缀}"
  local breadcrumb="${3:-}"
  if (( $# < 3 )); then
    log_error "ui_menu_select: 缺少菜单项"
    return 1
  fi
  shift 3
  # 内部变量名不能用 choice：调用方通常有同名 local，printf -v 会写进本函数的局部变量
  local file rc=0 value=""
  file=$(create_temp_file "$prefix" "${UI_MENU_RESULT_SUFFIX:-.tmp}") || {
    log_error "无法创建菜单临时文件"
    return 1
  }
  UI_MENU_RESULT_FILE="$file" ui_menu "$breadcrumb" "$@" || rc=$?
  if (( rc == 0 )); then
    value=$(cat -- "$file" 2>/dev/null) || value=""
  fi
  rm -f -- "$file"
  (( rc == 0 )) || return "$rc"
  if [[ ! "$value" =~ ^[0-9]+$ ]] || (( 10#$value >= $# )); then
    log_error "菜单返回无效结果（期望 0..$(($# - 1))，实际：${value:-空}）"
    return 1
  fi
  value=$((10#$value))
  printf -v "$__var" '%s' "$value"
  return 0
}
