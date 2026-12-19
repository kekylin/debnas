#!/bin/bash
# 功能：UI样式库，提供UI相关的样式函数和语义化颜色映射

set -euo pipefail
IFS=$'\n\t'

# 依赖: core/colors.sh（由 bootstrap.sh 加载）

# 样式函数：带颜色的文本输出
# 参数：$1 - 颜色变量名，$2 - 文本内容
# 返回值：无
print_colored() {
  local color_var="$1"
  local text="$2"
  local color=""
  # 非法/未定义的颜色变量名静默回退为空，避免 set -u 下直接报错退出
  if [[ "$color_var" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
    color="${!color_var:-}"
  fi
  printf "%s%s%s\n" "$color" "$text" "$COLOR_RESET"
}

# 提示信息样式函数
# 参数：$1 - 文本内容
# 返回值：无
print_prompt() {
  print_colored "COLOR_BLUE" "$1" >&2
}
