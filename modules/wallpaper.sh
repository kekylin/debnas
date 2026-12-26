#!/bin/bash
# @module: wallpaper
# @name: 登录页壁纸
# @category: 管理面板
# @depends: curl
# @depend_modules: sources,cockpit
# @version: 1.0.2
# @order: 35
# @debian_min: 13
# @interactive: true
# @cron: true
# @cron_schedule: 45 0 * * *
# 功能：Cockpit 登录页必应每日壁纸自动管理

set -euo pipefail
IFS=$'\n\t'

# ==================== 库加载 ====================
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${SCRIPT_DIR}/lib/bootstrap.sh"

# ==================== 常量 ====================
readonly BRANDING_DIR="/etc/cockpit/branding"
readonly BRANDING_CSS="${BRANDING_DIR}/branding.css"
readonly WALLPAPER_FILE="${BRANDING_DIR}/login-bg.png"
readonly ISSUE_FILE="/etc/cockpit/issue.cockpit"
readonly DEFAULT_WALLPAPER_API_URL="https://www.bing.com/HPImageArchive.aspx?format=js&idx=0&n=1&mkt=zh-CN"
readonly WALLPAPER_API_MAX_BYTES=1048576     # API JSON 上限 1 MiB
readonly WALLPAPER_IMAGE_MAX_BYTES=20971520  # 壁纸图片上限 20 MiB

# 获取壁纸 API 地址（行为由代码固定，不读取配置文件）
get_wallpaper_api_url() {
  printf '%s' "$DEFAULT_WALLPAPER_API_URL"
}

# ==================== 工具函数 ====================

# ==================== Cockpit 版本检查 ====================
# 一次运行内多处调用（启用流程会连调 3 次），通过后缓存结果，避免重复执行 cockpit-bridge --version
_WP_COCKPIT_OK=0
check_cockpit_version() {
  [[ "$_WP_COCKPIT_OK" -eq 1 ]] && return 0
  local cockpit_version=0

  if command -v cockpit-bridge &>/dev/null; then
    cockpit_version=$(cockpit-bridge --version 2>/dev/null | grep -oP 'Version: \K[0-9]+' | head -n1 || echo "0")
  elif command -v cockpit-ws &>/dev/null; then
    cockpit_version=$(cockpit-ws --version 2>/dev/null | grep -oP 'Version: \K[0-9]+' | head -n1 || echo "0")
  elif command -v dpkg &>/dev/null; then
    cockpit_version=$(dpkg -l 2>/dev/null | grep -oP '^ii\s+cockpit\s+\K[0-9]+' | head -n1 | cut -d. -f1 || echo "0")
  fi

  if [[ "$cockpit_version" -eq 0 ]]; then
    log_error "Cockpit 未安装或版本检测失败"
    return 1
  fi

  if [[ "$cockpit_version" -lt 347 ]]; then
    log_error "Cockpit 版本过低（${cockpit_version}），需要 347 或更高版本"
    log_error "Debian 13 基础软件源仅提供 337：请先运行 sources 模块启用 trixie-backports 后升级 Cockpit"
    return 1
  fi

  _WP_COCKPIT_OK=1
  return 0
}

# ==================== 环境初始化 ====================
prepare_env() {
  install -d -m 755 "$BRANDING_DIR"
}

# ==================== 壁纸下载 ====================
# 校验图片文件头：只接受 PNG（89 50 4E 47 0D 0A 1A 0A）或 JPEG（FF D8 FF）
# 参数：$1 - 文件路径
# 返回：0 是 PNG/JPEG，1 不是或读取失败
_wp_image_magic_ok() {
  local magic
  magic=$(head -c 8 -- "$1" 2>/dev/null | od -An -tx1 | tr -d ' \n') || return 1
  [[ "$magic" == 89504e470d0a1a0a || "$magic" == ffd8ff* ]]
}

update_wallpaper() {
  check_cockpit_version || return 1
  prepare_env
  local bing_json bing_url bing_title bing_copyright full_url wallpaper_api_url
  wallpaper_api_url=$(get_wallpaper_api_url)
  bing_json=$(curl --fail --silent --location --max-time 30 --connect-timeout 10 \
    --max-filesize "$WALLPAPER_API_MAX_BYTES" "$wallpaper_api_url" 2>/dev/null) || return 1

  bing_url=$(grep -oP '(?<="url":")[^"]+' <<<"$bing_json" | head -n1 || true)
  bing_title=$(grep -oP '(?<="title":")[^"]+' <<<"$bing_json" | head -n1 || true)
  bing_copyright=$(grep -oP '(?<="copyright":")[^"]+' <<<"$bing_json" | head -n1 || true)
  # 外部标题写入 Cockpit 登录页；去掉换行/制表符等控制字符并限制长度
  bing_title=$(printf '%s' "$bing_title" | tr -d '\r\n\t' | sed 's/[[:cntrl:]]//g' | cut -c1-200)
  bing_copyright=$(printf '%s' "$bing_copyright" | tr -d '\r\n\t' | sed 's/[[:cntrl:]]//g' | cut -c1-200)
  [[ -n "$bing_url" ]] || return 1
  # 只接受站内路径：必须以 / 开头（不能是 //host 协议相对地址），且不含 @（防止拼成 https://www.bing.com@evil/）
  if [[ "$bing_url" != /* || "$bing_url" == //* || "$bing_url" == *@* ]]; then
    log_warning "壁纸 API 返回的图片地址不合法，已忽略：${bing_url:0:80}"
    return 1
  fi

  full_url="https://www.bing.com${bing_url}"

  # 下载保持安静：不显示进度条，避免进度行混进菜单输出（失败仍由 --show-error 报告）
  local tmp_img
  tmp_img=$(mktemp "${WALLPAPER_FILE}.XXXXXX") || return 1
  local -a curl_opts=(--fail --silent --location --show-error --max-time 60 --connect-timeout 10)
  if curl "${curl_opts[@]}" \
    --max-filesize "$WALLPAPER_IMAGE_MAX_BYTES" -o "$tmp_img" "$full_url"; then
    # 老版本 curl 的 --max-filesize 只看 Content-Length，没声明长度的响应要下载后再核对一次
    local img_size
    img_size=$(stat -c '%s' -- "$tmp_img" 2>/dev/null || echo 0)
    if [[ "$img_size" -gt "$WALLPAPER_IMAGE_MAX_BYTES" ]] || ! _wp_image_magic_ok "$tmp_img"; then
      log_warning "下载的壁纸超过大小上限或不是 PNG/JPEG 图片，已丢弃"
      rm -f -- "$tmp_img"
      return 1
    fi
    # mktemp 创建为 0600，mv 会原样保留该权限；Cockpit 的 cockpit-ws 以非 root
    # 动态用户运行，读不到该文件时 /cockpit/static/login-bg.png 返回 403，壁纸不显示
    if ! chmod 0644 -- "$tmp_img"; then
      log_warning "设置壁纸文件权限失败，登录页可能无法显示壁纸"
      rm -f -- "$tmp_img"
      return 1
    fi
    if ! mv -f -- "$tmp_img" "$WALLPAPER_FILE"; then
      log_error "安装壁纸文件失败：${WALLPAPER_FILE}"
      rm -f -- "$tmp_img"
      return 1
    fi
    local issue_rc=0
    write_file_if_changed "$ISSUE_FILE" "$(printf '%s\n%s\n' "$bing_title" "$bing_copyright")" || issue_rc=$?
    if [[ $issue_rc -eq 2 ]]; then
      log_error "写入 ${ISSUE_FILE} 失败"
      return 1
    fi
    return 0
  fi
  rm -f "$tmp_img"
  return 1
}

# ==================== CSS 生成 ====================
# 样式内容变化时置 _CSS_CHANGED=1（内容未变不重写文件）
_CSS_CHANGED=0
generate_css() {
  check_cockpit_version || return 1
  local css_content
  css_content=$(cat <<CSSEOF
/* Cockpit 登录页样式（自动生成） */
body.login, body.login-pf {
  background: url("login-bg.png") no-repeat center center fixed !important;
  background-size: cover !important;
  --color-background: rgba(255, 255, 255, 0.18) !important;
  --color-input-background: rgba(255, 255, 255, 0.12) !important;
  --color-border: rgba(255, 255, 255, 0.22) !important;
  --color-text: #ffffff !important;
  --color-text-light: #ffffff !important;
  --color-text-lighter: #ffffff !important;
  --color-secondary-text: #ffffff !important;
}

#brand::before {
  content: "\${NAME}";
  font-size: 18pt;
  text-transform: uppercase;
}

#login label, #login input, #login .control-label, #login .button-text, #login-note {
  color: #ffffff !important;
  text-shadow: 0 1px 2px rgba(0,0,0,0.4);
}

#login input {
  background-color: rgba(255,255,255,0.12) !important;
  border: 1px solid rgba(255,255,255,0.22) !important;
}

#login .login-button {
  background: var(--color-primary, #06c) !important;
  border: 1px solid rgba(255,255,255,0.25) !important;
  color: #fff !important;
}

#login .login-password-toggle {
  background: none !important;
  border: 1px solid rgba(255,255,255,0.22) !important;
  color: #fff !important;
}

body.login-pf #banner {
  position: absolute !important;
  top: 20px !important;
  left: 20px !important;
  margin: 0 !important;
  max-width: 40%;
  text-align: left !important;
  background-color: transparent !important;
  border: none !important;
  box-shadow: none !important;
  z-index: 1000;
}

body.login-pf #banner, body.login-pf #banner * {
  color: #ffffff !important;
  text-shadow: 0 1px 2px rgba(0,0,0,0.4);
}

body.login-pf .pf-v6-c-alert__icon {
  display: none !important;
}

@media (max-width: 992px) {
  body.login, body.login-pf {
    background-position: center top !important;
  }
  body.login-pf #banner {
    top: 16px !important;
    left: 16px !important;
    max-width: 60%;
  }
}

@media (max-width: 768px) {
  body.login, body.login-pf {
    background-position: center top !important;
    background-size: cover !important;
  }
  body.login-pf #banner {
    position: static !important;
    margin: 16px auto 0 auto !important;
    padding: 0 16px !important;
    max-width: 100%;
    text-align: left !important;
  }
}
CSSEOF
)
  local wrc=0
  write_file_if_changed "$BRANDING_CSS" "$css_content" 644 1 || wrc=$?
  if [[ "$wrc" -eq 0 ]]; then
    _CSS_CHANGED=1
  elif [[ "$wrc" -eq 2 ]]; then
    log_error "写入 ${BRANDING_CSS} 失败"
    return 1
  fi
  return 0
}

# ==================== Cockpit 服务管理 ====================
cockpit_service_active() {
  if systemctl is-active --quiet cockpit 2>/dev/null; then
    return 0
  fi
  systemctl is-active --quiet cockpit.socket 2>/dev/null
}

restart_cockpit() {
  if systemctl is-active --quiet cockpit 2>/dev/null; then
    if ! service_ensure cockpit restarted; then
      log_error "Cockpit 重启失败"
      return 1
    fi
    log_detail "Cockpit 已重启"
    return 0
  fi
  if systemctl is-active --quiet cockpit.socket 2>/dev/null; then
    if ! service_ensure cockpit.socket restarted; then
      log_error "Cockpit socket 重启失败"
      return 1
    fi
    log_detail "Cockpit 已重启"
    return 0
  fi
  log_warning "Cockpit 未运行"
  return 1
}

# ==================== 启用/禁用 ====================

enable_bing_wallpaper() {
  ensure_module_deps wallpaper || return 1
  check_cockpit_version || return 1
  if ! cockpit_service_active; then
    log_error "Cockpit 未运行，壁纸未启用"
    return 1
  fi

  local schedule
  schedule=$(cron_select_schedule wallpaper)

  prepare_env
  log_info "获取 Bing 每日壁纸"
  if ! update_wallpaper; then
    log_error "壁纸下载失败"
    return 1
  fi
  if ! generate_css; then
    log_error "生成壁纸样式失败"
    return 1
  fi

  feature_enable "wallpaper" || { log_error "记录壁纸启用状态失败"; return 1; }
  if ! cron_register "wallpaper" "${schedule}"; then
    log_error "注册定时任务失败，壁纸未启用"
    feature_disable "wallpaper" 2>/dev/null || true
    return 1
  fi
  log_detail "每日自动更新已开启：${schedule}（$(cron_describe "${schedule}")）"
  log_success "登录页壁纸已启用"
  module_mark_action
  # Cockpit 重启会断开当前 Web 终端，必须放在状态与定时任务写入完成之后
  if ! restart_cockpit; then
    log_error "Cockpit 重启失败，壁纸配置已保存，请手动重启 Cockpit 使登录页生效"
    return 1
  fi
}

# 删除 DebNAS 管理的壁纸/品牌样式文件（禁用壁纸时调用）；
# 不递归删除整个 /etc/cockpit/branding，保留管理员手工放入的其他品牌资产。
_wp_remove_branding_dir() {
  [[ -n "${BRANDING_DIR:-}" && -d "$BRANDING_DIR" && ! -L "$BRANDING_DIR" ]] || return 0
  local wallpaper="${WALLPAPER_FILE:-${BRANDING_DIR}/login-bg.png}"
  local css="${BRANDING_CSS:-${BRANDING_DIR}/branding.css}"
  local f
  for f in "$wallpaper" "$css"; do
    if [[ -e "$f" || -L "$f" ]]; then
      rm -f -- "$f" || return 1
    fi
  done
  # 仅当目录已空时移除；有其他品牌资产则保留目录
  rmdir -- "$BRANDING_DIR" 2>/dev/null || true
  return 0
}

disable_bing_wallpaper() {
  local old_schedule=""
  old_schedule=$(cron_get_schedule "wallpaper" 2>/dev/null) || old_schedule=""
  if ! cron_unregister "wallpaper"; then
    log_error "移除壁纸定时任务失败，壁纸未完全禁用"
    return 1
  fi
  if ! _wp_remove_branding_dir; then
    log_error "移除壁纸品牌文件失败，壁纸未完全禁用"
    [[ -n "$old_schedule" ]] && cron_register "wallpaper" "$old_schedule" 2>/dev/null || true
    return 1
  fi
  # 与 cockpit 模块的默认横幅保持一致：使用系统名，而不是写死 "Debian"
  local issue_rc=0 system_name
  system_name=$(get_system_name 2>/dev/null) || system_name=""
  [[ -n "$system_name" ]] || system_name="Debian"
  write_file_if_changed "$ISSUE_FILE" "基于${system_name}搭建 DebNAS" || issue_rc=$?
  [[ $issue_rc -eq 2 ]] && log_warning "写入 ${ISSUE_FILE} 失败"
  if ! feature_disable "wallpaper"; then
    log_error "记录壁纸禁用状态失败，请重试"
    return 1
  fi
  log_success "壁纸已禁用"
  module_mark_action
  # Cockpit 重启会断开当前 Web 终端，放在状态与文件清理完成之后；Cockpit 未运行时已告警但禁用照常完成
  restart_cockpit || true
}

# ==================== 自动更新模式（cron 调用） ====================
# 说明：Cockpit 每次请求都从磁盘读取 branding 文件与 issue.cockpit，壁纸/横幅更新
# 无需重启；仅当样式文件变化时才重启，避免每天定时重启断开已登录的用户会话。
auto_update_mode() {
  if ! feature_enabled "wallpaper" 2>/dev/null; then
    log_detail "壁纸功能未启用，跳过自动更新"
    return 0
  fi
  update_wallpaper || return 1
  _CSS_CHANGED=0
  generate_css
  if [[ "$_CSS_CHANGED" -eq 1 ]]; then
    restart_cockpit
  fi
}

# ==================== 交互菜单 ====================
main_menu() {
  local -a items=("启用壁纸" "禁用壁纸")
  local choice exit_code
  while true; do
    UI_MENU_BLANK_BEFORE=1 UI_MENU_BACK_LABEL="← 返回上级" ui_menu_select choice "wallpaper-menu" "登录页壁纸" "${items[@]}" || {
      exit_code=$?
      case $exit_code in
        1)   return 1 ;;   # 临时文件创建失败
        254) return 0 ;;   # Esc：返回上级
        255) return 0 ;;   # Q：退出
        *)   return 0 ;;
      esac
    }

    case "$choice" in
      0) enable_bing_wallpaper ;;
      1) disable_bing_wallpaper ;;
    esac
    echo ""
  done
}

# ==================== 只读探测契约（docs/ARCHITECTURE.md §4.5） ====================

# Cockpit 是否已安装（只查命令/包，不调用 --version）
_wp_cockpit_installed() {
  command -v cockpit-bridge &>/dev/null || pkg_is_installed cockpit-ws
}

# 当前状态：一行 "状态码|说明"（只读、< 300ms、不联网）
module_status() {
  if ! _wp_cockpit_installed; then
    echo "absent|未安装 Cockpit"
    return 0
  fi
  local enabled=0 has_bg=0 has_css=0 cron updated="" cron_desc
  feature_enabled "wallpaper" 2>/dev/null && enabled=1
  [[ -f "$WALLPAPER_FILE" ]] && has_bg=1
  [[ -f "$BRANDING_CSS" ]] && has_css=1
  cron=$(cron_state "wallpaper")
  [[ "$has_bg" -eq 1 ]] && updated=$(date -r "$WALLPAPER_FILE" '+%Y-%m-%d' 2>/dev/null || true)
  case "$cron" in
    on)  cron_desc="每日更新已开启" ;;
    off) cron_desc="未开启定时更新" ;;
    *)   cron_desc="定时任务需 root 查看" ;;
  esac

  if [[ "$enabled" -eq 1 ]]; then
    if [[ "$has_bg" -eq 1 && "$has_css" -eq 1 ]]; then
      if [[ "$cron" == "on" ]]; then
        echo "running|已启用，${cron_desc}${updated:+，壁纸更新于 ${updated}}"
      else
        echo "applied|已启用，${cron_desc}${updated:+，壁纸更新于 ${updated}}"
      fi
    else
      echo "warn|已启用但品牌文件缺失（login-bg.png、branding.css）"
    fi
    return 0
  fi
  if [[ "$has_bg" -eq 1 || "$has_css" -eq 1 ]]; then
    echo "partial|品牌文件存在但功能未启用，${cron_desc}"
    return 0
  fi
  echo "absent|未启用"
}

# 预演：每行 "类型|目标|备注"（无副作用；交互式模块，列出菜单动作的影响范围）
module_plan() {
  local cron
  cron=$(cron_state "wallpaper")
  echo "info|动作范围|交互菜单：启用（询问每日更新定时并立即下载）/ 禁用；非交互调用直接启用；定时任务模式更新壁纸"
  _wp_cockpit_installed \
    || echo "risk|Cockpit|未安装：启用会失败（需先运行 Cockpit 面板模块，且版本不低于 347）"
  echo "info|Cockpit 版本|需 347+；Debian 13 基础源仅提供 337，依赖 sources 模块启用 trixie-backports"\
"后安装"
  command -v curl &>/dev/null || echo "pkg|下载工具|前置检查自动安装（@depends 声明）"
  echo "info|网络|启用/定时更新会访问壁纸 API（默认 bing.com）并下载图片"

  # 启用
  [[ -d "$BRANDING_DIR" ]] || echo "write|${BRANDING_DIR}/|启用：创建目录（755）"
  echo "write|${WALLPAPER_FILE}|启用/定时更新：下载后直接覆盖，不另做备份"
  echo "write|${BRANDING_CSS}|启用：登录页样式；内容变化时原子写入"
  echo "write|${ISSUE_FILE}|启用：写入壁纸标题与版权"
  echo "service|Cockpit 面板|启用/禁用：先写入状态与定时任务，再直接重启 Cockpit（或 cockpit.socket）；定时更新仅在样式变化时重启"
  case "$cron" in
    on)  echo "info|定时任务|已开启每日更新" ;;
    *)   echo "cron|定时任务|启用壁纸时询问定时表达式并注册定时任务（默认每天 00:45）；禁用时移除" ;;
  esac

  # 禁用
  echo "write|${BRANDING_DIR}|禁用：删除整个目录（含手工放入的品牌文件）"
  echo "write|${ISSUE_FILE}|禁用：恢复为默认横幅文字"
  echo "cron|定时任务|禁用：移除壁纸定时条目"
  echo "risk|Cockpit 会话|启用/禁用会重启 Cockpit，已登录的 Web 会话会断开（状态与定时任务先完成写入）"
  return 0
}

# ==================== 主入口 ====================
main() {
  if [[ "${1:-}" == "enable" ]]; then
    enable_bing_wallpaper
    return $?
  fi
  if [[ "${1:-}" == "disable" ]]; then
    disable_bing_wallpaper
    return $?
  fi

  if [[ "${DEBNAS_CRON_MODE:-0}" -eq 1 ]]; then
    auto_update_mode
  elif [[ -t 0 ]]; then
    main_menu
  else
    log_info "非交互式调用，启用必应壁纸"
    enable_bing_wallpaper
  fi
}

# 契约守卫：DEBNAS_MODULE_ACTION=status|plan 时只加载函数供只读探测，不执行 main（docs/ARCHITECTURE.md §4.5）
if [[ "${DEBNAS_MODULE_ACTION:-run}" == "run" ]]; then main "$@"; fi
