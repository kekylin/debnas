#!/usr/bin/env bash
# tools/check-docs.sh — 比对维护者文档中的计数与仓库实际值（只读）
#
# 用法:
#   bash tools/check-docs.sh
#
# 说明:
#   docs/ 按项目约定不入库（仅维护者本地存在）。未找到 docs/ 时输出 [SKIP]
#   并以 0 退出，可安全用于 CI 或发布前检查。
#   可用 DEBNAS_DOCS_DIR 指向仓库外文档目录（如 ../debnas-internal-docs/docs）；
#   可用 DEBNAS_TESTS_DIR 指向仓库外测试目录（如 ../debnas-internal-docs/tests）。
#
# 返回:
#   0 — 计数一致，或 docs/ 不存在而跳过
#   1 — 文档计数与仓库实际值不一致，或文档表行/句式不再匹配（模式必须恰好匹配 1 行）

set -euo pipefail
IFS=$'\n\t'

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DOCS="${DEBNAS_DOCS_DIR:-${ROOT}/docs}"
TESTS="${DEBNAS_TESTS_DIR:-${ROOT}/tests}"

if [[ ! -d "$DOCS" ]]; then
  echo "[SKIP] 未找到 ${DOCS}（可用 DEBNAS_DOCS_DIR 指向仓库外文档目录）"
  exit 0
fi
if [[ ! -d "$TESTS" ]]; then
  echo "[SKIP] 未找到 ${TESTS}（可用 DEBNAS_TESTS_DIR 指向仓库外测试目录）"
  exit 0
fi

_fail=0

# 比较一项：$1 标签，$2 实际值，$3 文档值
_expect() {
  local label="$1" actual="$2" expected="$3"
  if [[ "$actual" == "$expected" ]]; then
    echo "[OK]   ${label}: ${actual}"
  else
    echo "[DIFF] ${label}: 实际 ${actual}，文档 ${expected}"
    _fail=1
  fi
}

_count() { wc -l | tr -d ' '; }

_modules=$(( $(find "${ROOT}/modules" -maxdepth 1 -name '*.sh' | _count) \
  + $(find "${ROOT}/modules" -mindepth 2 -maxdepth 2 -name 'module.sh' | _count) ))
_interactive=$(grep -rh '^# @interactive: true' "${ROOT}/modules" | _count)
_lib=$(find "${ROOT}/lib" -name '*.sh' | _count)
_bats_files=$(find "${TESTS}" -name '*.bats' | _count)
_bats_tests=$(grep -rh '^@test' "${TESTS}" --include='*.bats' | _count)
_int_files=$(find "${TESTS}/integration" -name '*.bats' | _count)
_int_tests=$(grep -rh '^@test' "${TESTS}/integration" --include='*.bats' | _count)

# 单元测试按套件（lib/modules/ui）统计，对应 TESTING_GUIDE 的清单与目录树两种表述
_unit_lib_files=$(find "${TESTS}/unit/lib" -maxdepth 1 -name '*.bats' 2>/dev/null | _count || true)
_unit_lib_tests=$(grep -rh '^@test' "${TESTS}/unit/lib" --include='*.bats' 2>/dev/null | _count || true)
_unit_modules_files=$(find "${TESTS}/unit/modules" -maxdepth 1 -name '*.bats' 2>/dev/null | _count || true)
_unit_modules_tests=$(grep -rh '^@test' "${TESTS}/unit/modules" --include='*.bats' 2>/dev/null | _count || true)
_unit_ui_files=$(find "${TESTS}/unit/ui" -maxdepth 1 -name '*.bats' 2>/dev/null | _count || true)
_unit_ui_tests=$(grep -rh '^@test' "${TESTS}/unit/ui" --include='*.bats' 2>/dev/null | _count || true)

# 按文档中的固定表行/句式提取计数。
# 模式必须恰好匹配一行（不能靠"第一个数字"猜测），且第 N 个捕获组为计数；
# 文档漂移导致匹配 0 次或多于 1 次时输出 [DIFF] 并返回非零，而不是静默比较错误数值。
# 参数：$1 - 标签  $2 - 文档文件  $3 - ERE  $4 - 捕获组序号（默认 1）
_extract() {
  local label="$1" file="$2" regex="$3" group="${4:-1}" line
  local -a hits=()
  _extracted=""
  if [[ -f "$file" ]]; then
    mapfile -t hits < <(grep -E -- "$regex" "$file" 2>/dev/null || true)
  fi
  if [[ "${#hits[@]}" -ne 1 ]]; then
    echo "[DIFF] ${label}: ${file} 中匹配到 ${#hits[@]} 行（应为 1 行；模式：${regex}）"
    _fail=1
    return 1
  fi
  line="${hits[0]}"
  if [[ ! "$line" =~ $regex ]]; then
    echo "[DIFF] ${label}: 无法从文档行提取计数：${line}"
    _fail=1
    return 1
  fi
  _extracted="${BASH_REMATCH[$group]}"
  return 0
}

# 提取并比较：$1 标签  $2 文件  $3 ERE  $4 实际值  $5 捕获组（默认 1）
_check() {
  local label="$1" file="$2" regex="$3" actual="$4" group="${5:-1}"
  _extract "$label" "$file" "$regex" "$group" || return 0
  _expect "$label" "$actual" "$_extracted"
}

_extracted=""
_check "PROJECT_OVERVIEW 功能模块" "${DOCS}/PROJECT_OVERVIEW.md" \
  '^\| 功能模块 \| ([0-9]+) 个' "$_modules"
_check "PROJECT_OVERVIEW 公共库文件" "${DOCS}/PROJECT_OVERVIEW.md" \
  '^\| 公共库文件 \| ([0-9]+) 个' "$_lib"
_check "PROJECT_OVERVIEW BATS 测试文件" "${DOCS}/PROJECT_OVERVIEW.md" \
  '^\| BATS 测试文件 \| ([0-9]+) 个' "$_bats_files"
_check "ARCHITECTURE 功能模块" "${DOCS}/ARCHITECTURE.md" \
  '^├── modules/[^#]*# 功能模块（([0-9]+) 个）' "$_modules"
_check "ARCHITECTURE 交互模块" "${DOCS}/ARCHITECTURE.md" \
  '@interactive: true` 标记（([0-9]+) 个模块使用）' "$_interactive"

_debt_re='^- .*当前有 ([0-9]+) 个 BATS 文件、([0-9]+) 个用例'
_check "TECH_DEBT BATS 文件" "${DOCS}/TECH_DEBT.md" "$_debt_re" "$_bats_files" 1
_check "TECH_DEBT BATS 用例" "${DOCS}/TECH_DEBT.md" "$_debt_re" "$_bats_tests" 2

_int_re='^- `tests/integration/`：([0-9]+) 个文件、([0-9]+) 用例'
_check "TESTING_GUIDE 集成测试文件" "${DOCS}/TESTING_GUIDE.md" "$_int_re" "$_int_files" 1
_check "TESTING_GUIDE 集成测试用例" "${DOCS}/TESTING_GUIDE.md" "$_int_re" "$_int_tests" 2

# 单元测试套件：清单句 "tests/unit/<area>/：N 个文件、M 用例"
_unit_lib_re='^- `tests/unit/lib/`：([0-9]+) 个文件、([0-9]+) 用例'
_check "TESTING_GUIDE 单元测试 lib 文件" "${DOCS}/TESTING_GUIDE.md" "$_unit_lib_re" "$_unit_lib_files" 1
_check "TESTING_GUIDE 单元测试 lib 用例" "${DOCS}/TESTING_GUIDE.md" "$_unit_lib_re" "$_unit_lib_tests" 2
_unit_modules_re='^- `tests/unit/modules/`：([0-9]+) 个文件、([0-9]+) 用例'
_check "TESTING_GUIDE 单元测试 modules 文件" "${DOCS}/TESTING_GUIDE.md" "$_unit_modules_re" "$_unit_modules_files" 1
_check "TESTING_GUIDE 单元测试 modules 用例" "${DOCS}/TESTING_GUIDE.md" "$_unit_modules_re" "$_unit_modules_tests" 2
_unit_ui_re='^- `tests/unit/ui/`：([0-9]+) 个文件、([0-9]+) 用例'
_check "TESTING_GUIDE 单元测试 ui 文件" "${DOCS}/TESTING_GUIDE.md" "$_unit_ui_re" "$_unit_ui_files" 1
_check "TESTING_GUIDE 单元测试 ui 用例" "${DOCS}/TESTING_GUIDE.md" "$_unit_ui_re" "$_unit_ui_tests" 2

# 单元测试套件：目录树行 "├── lib/  # 公共库单元测试（N 文件 M 用例）"（ui 为树末行 └──）
_unit_lib_tree_re='├── lib/.*# 公共库单元测试（([0-9]+) 文件 ([0-9]+) 用例）'
_check "TESTING_GUIDE 目录树 lib 文件" "${DOCS}/TESTING_GUIDE.md" "$_unit_lib_tree_re" "$_unit_lib_files" 1
_check "TESTING_GUIDE 目录树 lib 用例" "${DOCS}/TESTING_GUIDE.md" "$_unit_lib_tree_re" "$_unit_lib_tests" 2
_unit_modules_tree_re='├── modules/.*# 模块单元测试（([0-9]+) 文件 ([0-9]+) 用例）'
_check "TESTING_GUIDE 目录树 modules 文件" "${DOCS}/TESTING_GUIDE.md" "$_unit_modules_tree_re" "$_unit_modules_files" 1
_check "TESTING_GUIDE 目录树 modules 用例" "${DOCS}/TESTING_GUIDE.md" "$_unit_modules_tree_re" "$_unit_modules_tests" 2
_unit_ui_tree_re='└── ui/.*# UI 组件测试（([0-9]+) 文件 ([0-9]+) 用例）'
_check "TESTING_GUIDE 目录树 ui 文件" "${DOCS}/TESTING_GUIDE.md" "$_unit_ui_tree_re" "$_unit_ui_files" 1
_check "TESTING_GUIDE 目录树 ui 用例" "${DOCS}/TESTING_GUIDE.md" "$_unit_ui_tree_re" "$_unit_ui_tests" 2

# ARCHITECTURE 的 lib 目录树清单：新增/删除/改名 lib 文件时必须同步文档，避免列出已删除文件
# 文档没有 lib 目录树时跳过（测试用的最小文档只校验计数）
_arch_lib_block=$(sed -n '/^├── lib\//,/^├── modules\//p' "${DOCS}/ARCHITECTURE.md")
if [[ -z "$_arch_lib_block" ]]; then
  echo "[SKIP] ARCHITECTURE 公共库清单（文档无 lib 目录树）"
else
  _arch_libs=$(printf '%s\n' "$_arch_lib_block" | grep -oP '^[│ ]*[├└]── \K[a-z0-9][a-z0-9._-]*\.sh' | sort -u || true)
  _actual_libs=$(find "${ROOT}/lib" -name '*.sh' -printf '%f\n' | sort -u)
  # 计数按实际文件数（lib/system 与 lib/ui 各有一个 layout.sh，basename 集合只有 33 个）
  _actual_libs_count=$(find "${ROOT}/lib" -name '*.sh' | grep -c . || true)
  # comm 需要两侧都按行排序；文档缺的 = 仅实际存在，文档多余的 = 仅文档列出
  _arch_missing=$(comm -23 <(printf '%s\n' "$_actual_libs") <(printf '%s\n' "$_arch_libs") || true)
  _arch_extra=$(comm -13 <(printf '%s\n' "$_actual_libs") <(printf '%s\n' "$_arch_libs") || true)
  if [[ -z "$_arch_missing" && -z "$_arch_extra" ]]; then
    echo "[OK]   ARCHITECTURE 公共库清单: ${_actual_libs_count}"
  else
    [[ -n "$_arch_missing" ]] && echo "[DIFF] ARCHITECTURE 缺少公共库: $(tr '\n' ' ' <<< "$_arch_missing")"
    [[ -n "$_arch_extra" ]] && echo "[DIFF] ARCHITECTURE 多余公共库: $(tr '\n' ' ' <<< "$_arch_extra")"
    _fail=1
  fi
fi

if (( _fail )); then
  echo "[FAIL] 文档计数与实现不一致"
  exit 1
fi
echo "[PASS] 文档计数与实现一致"
