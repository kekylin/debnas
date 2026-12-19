#!/bin/bash
# 功能：NetworkManager 与 systemd-networkd 共存守卫
# 说明：cockpit 的依赖会带入 NetworkManager。在 netplan / systemd-networkd 管理网络的系统（云镜像等）上，
#       NM 会给不在 ifupdown 里的网卡自动建 "Wired connection" 并 DHCP，同一网卡于是多出一个地址。
#       这里写 conf.d 片段让 NM 不接管 networkd 已管理的网卡；没有 networkd 管理网卡的系统
#       （ifupdown 的常规安装）不写该文件、行为不变。
# 消费方：modules/cockpit.sh（安装时调用）、modules/cockpit-net.sh（切换前预检与预演）。
# 覆盖：DEBNAS_NM_GUARD_CONF 可覆盖片段路径（测试用）。
# 依赖：core/logging.sh、system/utils.sh、system/manifest.sh（write_file_if_changed）、
#       system/service.sh（service_ensure）、networkctl / nmcli / nm-online

set -euo pipefail
IFS=$'\n\t'

NM_GUARD_CONF="${DEBNAS_NM_GUARD_CONF:-/etc/NetworkManager/conf.d/10-debnas-unmanaged.conf}"

# systemd-networkd 正在管理的网卡（只读）：networkctl list 的 SETUP 列为 configured / configuring，不含 lo
# 输出：每行一个网卡名（networkd 未运行、无 networkctl 时无输出）
nm_guard_networkd_ifaces() {
  command -v networkctl &>/dev/null || return 0
  systemctl is-active --quiet systemd-networkd 2>/dev/null || return 0
  local out link setup
  out=$(timeout 2 networkctl list --no-legend --no-pager 2>/dev/null) || return 0
  while IFS=$' \t' read -r _ link _ _ setup _; do
    [[ "$link" != "lo" && "$link" =~ ^[A-Za-z0-9._@-]+$ ]] || continue
    [[ "$setup" == "configured" || "$setup" == "configuring" ]] || continue
    printf '%s\n' "$link"
  done <<< "$out"
  return 0
}

# 生成片段内容（只读）
# 参数：$@ - 网卡名
# 写法（Debian 12 的 NM 1.42、Debian 13 的 NM 1.52 实测）：必须用 [keyfile] unmanaged-devices；
# [device] managed=0 会被 /run/NetworkManager/devices/ 里记下的"曾显式接管"状态盖过，重启后 NM 照样接管。
# 用 += 追加，不覆盖 NetworkManager.conf 或其他片段里已有的 unmanaged-devices
nm_guard_render() {
  local iface spec=""
  for iface in "$@"; do
    spec+="${spec:+,}interface-name:${iface}"
  done
  printf '%s\n' \
    "# 由 DebNAS 管理（cockpit 模块生成）：下列网卡已由 systemd-networkd 管理（netplan 默认 renderer 即 networkd），" \
    "# 这里让 NetworkManager 不再接管它们，否则同一网卡会被两边各配一个 DHCP 地址。" \
    "# 如果以后改由 NetworkManager 管理网络（例如把 netplan 的 renderer 改为 NetworkManager），本片段不再适用：" \
    "# 请先删除本文件并执行 systemctl reload NetworkManager，再 netplan apply；否则 NetworkManager 不会接管这些网卡。" \
    "[keyfile]" \
    "unmanaged-devices+=${spec}"
}

# 参数所列网卡中仍被 NetworkManager 接管的（只读；NM 未运行或无 nmcli 时无输出）
# 参数：$@ - 网卡名；输出：每行一个网卡名
nm_guard_managed_ifaces() {
  command -v nmcli &>/dev/null || return 0
  local out dev state iface
  out=$(timeout 3 nmcli -t -f DEVICE,STATE device status 2>/dev/null) || return 0
  while IFS=: read -r dev state; do
    [[ -n "$dev" && "$state" != "unmanaged" ]] || continue
    for iface in "$@"; do
      [[ "$dev" == "$iface" ]] && printf '%s\n' "$dev"
    done
  done <<< "$out"
  return 0
}

# 共存状态（只读）：一行 "<状态>|<网卡，逗号分隔>"
#   none     没有 networkd 管理的网卡（常规安装），无需片段
#   ok       片段已就位，NM 未接管这些网卡
#   missing  需要写入/更新片段（NM 未安装/未运行/尚未接管）
#   conflict 片段已就位，但运行中的 NM 仍接管着列出的网卡（需重启 NM 放开）
#   unwritten-conflict 片段未写入，且运行中的 NM 已接管列出的网卡（双重管理，即多出一个地址的现象）
#   stale    片段还在，但已没有 networkd 管理的网卡（如 renderer 已改为 NetworkManager），应删除
nm_guard_state() {
  local IFS=$' \n\t'
  local -a ifaces=() managed=()
  local want cur=""
  mapfile -t ifaces < <(nm_guard_networkd_ifaces)
  if [[ ${#ifaces[@]} -eq 0 ]]; then
    if [[ -e "$NM_GUARD_CONF" ]]; then echo "stale|"; else echo "none|"; fi
    return 0
  fi
  local IFS=','
  want=$(nm_guard_render "${ifaces[@]}")
  [[ -r "$NM_GUARD_CONF" ]] && cur=$(< "$NM_GUARD_CONF")
  mapfile -t managed < <(nm_guard_managed_ifaces "${ifaces[@]}")
  if [[ ${#managed[@]} -gt 0 ]]; then
    if [[ "$cur" != "$want" ]]; then echo "unwritten-conflict|${managed[*]}"; else echo "conflict|${managed[*]}"; fi
  elif [[ "$cur" != "$want" ]]; then
    echo "missing|${ifaces[*]}"
  else
    echo "ok|${ifaces[*]}"
  fi
}

# 预演行（只读，cockpit 与 cockpit-net 的 module_plan 共用）
nm_guard_plan() {
  local state ifaces
  state=$(nm_guard_state)
  ifaces="${state#*|}"
  state="${state%%|*}"
  case "$state" in
  missing | unwritten-conflict)
    echo "write|${NM_GUARD_CONF}|网卡 ${ifaces} 由 systemd-networkd 管理：写入片段让 NetworkManager 不接管（避免同一网卡两个 DHCP 地址）；内容未变则跳过，变更时原子写入"
    ;;&
  conflict | unwritten-conflict)
    echo "service|NetworkManager|仍接管 systemd-networkd 管理的网卡 ${ifaces}：重启一次使其放开，删除它自动建的连接并移除它 DHCP 到的多余地址（networkd 的地址、路由不动，SSH 不断）"
    ;;
  ok)
    echo "info|${NM_GUARD_CONF}|NetworkManager 已不接管 systemd-networkd 管理的网卡 ${ifaces}（已满足）；改由 NetworkManager 管理网络前需先删除该文件"
    ;;
  stale)
    echo "info|${NM_GUARD_CONF}|已没有 systemd-networkd 管理的网卡，该片段不再适用（模块不自动删除）：如需 NetworkManager 接管，请删除该文件并 systemctl reload NetworkManager"
    ;;
  esac
  return 0
}

# NetworkManager 在某网卡上自己 DHCP 到的 IPv4 地址（需在 NM 放开网卡之前调用）
# 参数：$1 - 网卡名；输出：地址（无则空）
nm_guard_dhcp4_addr() {
  local out line
  out=$(timeout 3 nmcli -t -f DHCP4.OPTION device show "$1" 2>/dev/null) || return 0
  while IFS= read -r line; do
    if [[ "$line" =~ ip_address[[:space:]]*=[[:space:]]*([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+) ]]; then
      printf '%s' "${BASH_REMATCH[1]}"
      return 0
    fi
  done <<< "$out"
  return 0
}

# 移除 NetworkManager 留在网卡上的 DHCP 地址；拿不准就不删（该地址带租约有效期，到期后内核会自行移除）
# 参数：$1 - 网卡名；$2 - NM 放开网卡前记录的它自己的 DHCP 地址
nm_guard_drop_addr() {
  local iface="$1" addr="$2"
  local line prefix="" primary=1 others=0 ifindex="" lease_addr="" promote="" f
  while IFS= read -r line; do
    if [[ "$line" =~ [[:space:]]inet[[:space:]]${addr//./\\.}/([0-9]+)[[:space:]] ]]; then
      # 只认 NM 加的地址：dynamic + noprefixroute（networkd 的地址不带 noprefixroute）
      [[ "$line" == *" dynamic "* && "$line" == *" noprefixroute "* ]] || return 0
      prefix="${BASH_REMATCH[1]}"
      [[ "$line" == *" secondary "* ]] && primary=0
    elif [[ "$line" == *" inet "* ]]; then
      others=$((others + 1))
    fi
  done < <(ip -o -4 addr show dev "$iface" 2>/dev/null || true)
  [[ -n "$prefix" ]] || return 0

  # networkd 自己的租约恰好是同一个地址：不动
  [[ -r "/sys/class/net/${iface}/ifindex" ]] && ifindex=$(< "/sys/class/net/${iface}/ifindex")
  if [[ -n "$ifindex" && -r "/run/systemd/netif/leases/${ifindex}" ]]; then
    while IFS='=' read -r f line; do
      [[ "$f" == "ADDRESS" ]] && lease_addr="$line"
    done < "/run/systemd/netif/leases/${ifindex}"
  fi
  if [[ "$lease_addr" == "$addr" ]]; then
    return 0
  fi
  # 有连接正在使用该地址（SSH / 网页会话连的是这个地址）：不删，等租约到期
  local ssh_local="${SSH_CONNECTION:-}"
  ssh_local="${ssh_local% *}"
  ssh_local="${ssh_local##* }"
  if [[ "$ssh_local" == "$addr" ]] || [[ -n "$(ss -Htn state established src "$addr" 2>/dev/null || true)" ]]; then
    log_warning "网卡 ${iface} 上 NetworkManager 留下的地址 ${addr} 仍有连接在使用，未移除；租约到期后会自行消失，也可改用 systemd-networkd 的地址连接后执行：ip addr del ${addr}/${prefix} dev ${iface}"
    return 0
  fi
  # 它是主地址且网卡未开 promote_secondaries：删除会连带删掉同网段的其他地址，不删
  if [[ $primary -eq 1 && $others -gt 0 ]]; then
    for f in "/proc/sys/net/ipv4/conf/${iface}/promote_secondaries" /proc/sys/net/ipv4/conf/all/promote_secondaries; do
      [[ -r "$f" && "$(< "$f")" == "1" ]] && promote=1
    done
    if [[ "$promote" != "1" ]]; then
      log_warning "网卡 ${iface} 上 NetworkManager 留下的地址 ${addr} 是主地址，未移除（租约到期后会自行消失）"
      return 0
    fi
  fi
  if ip -4 addr del "${addr}/${prefix}" dev "$iface" 2>/dev/null; then
    log_success "已移除网卡 ${iface} 上 NetworkManager 多拿的地址 ${addr}/${prefix}"
  else
    log_warning "移除网卡 ${iface} 上的地址 ${addr}/${prefix} 失败（租约到期后会自行消失）"
  fi
  return 0
}

# 让运行中的 NetworkManager 放开已被它接管的网卡，并清理它留下的连接与地址
# 参数：$@ - 仍被 NM 接管的网卡名
# 说明：不用 reload——运行中的 NM 把活动网卡改为 unmanaged 时会撤销配置并把网卡置 down，SSH 会断；
#       重启时 NM 退出不动现场，启动后读到片段就不再接管，再由本函数只移除 NM 自己拿的那个地址
nm_guard_release_ifaces() {
  local IFS=$' \n\t'
  local iface uuid dev file addr entry
  local -a uuids=() addrs=() still=()
  # 日志用空格连接（全局 IFS 首字符是换行，直接 "$*" 会把多网卡拆成多行）
  local iface_list=""
  printf -v iface_list '%s ' "$@"
  iface_list="${iface_list% }"
  # 重启前记录：NM 为这些网卡自动生成的连接（只认 /run 下的内存连接，用户自建的落盘连接不动）与它 DHCP 到的地址
  while IFS=: read -r uuid dev file; do
    [[ -n "$uuid" && "$file" == /run/NetworkManager/system-connections/* ]] || continue
    for iface in "$@"; do
      [[ "$dev" == "$iface" ]] && uuids+=("$uuid")
    done
  done < <(timeout 5 nmcli -t -f UUID,DEVICE,FILENAME connection show --active 2>/dev/null || true)
  for iface in "$@"; do
    addr=$(nm_guard_dhcp4_addr "$iface")
    [[ -n "$addr" ]] && addrs+=("${iface}/${addr}")
  done
  # /etc/resolv.conf 为普通文件（未用 systemd-resolved）时留底：NM 放开网卡后若把它写空则恢复
  local resolv="/etc/resolv.conf" resolv_before=""
  [[ -f "$resolv" && ! -L "$resolv" ]] && resolv_before=$(< "$resolv")

  log_info "重启 NetworkManager，使其放开 systemd-networkd 管理的网卡：${iface_list}"
  if ! service_ensure "NetworkManager" "restarted"; then
    log_warning "NetworkManager 重启失败，网卡 ${iface_list} 仍可能被两边同时管理；请手动执行 systemctl restart NetworkManager"
    return 0
  fi
  # 等 NM 启动完成（启动过程中设备状态尚未定型）
  if command -v nm-online &>/dev/null; then
    nm-online -s -q -t 20 &>/dev/null || true
  else
    sleep 3
  fi
  mapfile -t still < <(nm_guard_managed_ifaces "$@")
  if [[ ${#still[@]} -gt 0 ]]; then
    log_warning "NetworkManager 重启后仍接管网卡 ${still[*]}，未做清理；请检查 ${NM_GUARD_CONF} 是否被其他配置覆盖"
    return 0
  fi

  local all_uuids
  all_uuids=$(timeout 5 nmcli -t -f UUID connection show 2>/dev/null) || all_uuids=""
  for uuid in "${uuids[@]}"; do
    [[ $'\n'"${all_uuids}"$'\n' == *$'\n'"${uuid}"$'\n'* ]] || continue
    timeout 10 nmcli connection delete uuid "$uuid" &>/dev/null \
      || log_warning "删除 NetworkManager 自动生成的连接 ${uuid} 失败（不影响网络）"
  done
  for entry in "${addrs[@]}"; do
    nm_guard_drop_addr "${entry%%/*}" "${entry#*/}"
  done
  if [[ -n "$resolv_before" && "$resolv_before" == *nameserver* && -f "$resolv" && ! -L "$resolv" ]] \
    && ! grep -q '^[[:space:]]*nameserver' "$resolv" 2>/dev/null; then
    local restore_rc=0
    write_file_if_changed "$resolv" "$resolv_before" "" 1 || restore_rc=$?
    [[ $restore_rc -eq 2 ]] && log_warning "恢复 ${resolv} 失败，请手动检查"
    log_warning "NetworkManager 放开网卡后清空了 ${resolv} 的 DNS，已恢复为之前的内容"
  fi
  log_success "网卡 ${iface_list} 现仅由 systemd-networkd 管理"
  return 0
}

# 入口：网卡已由 systemd-networkd 管理时，写片段让 NetworkManager 不接管，并清理已发生的双重管理
# 可在安装 NetworkManager 之前调用（先写好片段，NM 首次启动即不接管）；幂等；任何失败只告警
nm_guard_configure() {
  local IFS=$' \n\t'
  local -a ifaces=() managed=()
  local content rc=0
  mapfile -t ifaces < <(nm_guard_networkd_ifaces)
  if [[ ${#ifaces[@]} -eq 0 ]]; then
    if [[ -e "$NM_GUARD_CONF" ]]; then
      log_warning "已没有 systemd-networkd 管理的网卡，${NM_GUARD_CONF} 不再适用：如需 NetworkManager 接管网卡，请删除该文件并执行 systemctl reload NetworkManager"
    fi
    return 0
  fi
  content=$(nm_guard_render "${ifaces[@]}")
  write_file_if_changed "$NM_GUARD_CONF" "$content" "" 1 || rc=$?
  if [[ $rc -eq 2 ]]; then
    log_warning "写入 ${NM_GUARD_CONF} 失败，NetworkManager 可能与 systemd-networkd 同时管理网卡 ${ifaces[*]}"
    return 0
  fi
  if [[ $rc -eq 0 ]]; then
    log_info "网卡 ${ifaces[*]} 由 systemd-networkd 管理，已写入 ${NM_GUARD_CONF} 让 NetworkManager 不接管（改由 NetworkManager 管理网络前请先删除该文件）"
  fi
  mapfile -t managed < <(nm_guard_managed_ifaces "${ifaces[@]}")
  if [[ ${#managed[@]} -gt 0 ]]; then
    nm_guard_release_ifaces "${managed[@]}"
  fi
  return 0
}
