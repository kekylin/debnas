#!/bin/bash
# threat-ips: 威胁列表下载与解析模块

set -euo pipefail
IFS=$'\n\t'

download_threat_list() {
  local threat_level="${1:-${THREAT_LEVEL:-${DEFAULT_THREAT_LEVEL}}}"
  local temp_gz="$2" temp_txt="$3"

  if ! [[ "${threat_level}" =~ ^(0|[1-9][0-9]?|100)$ ]] \
    || [[ "${threat_level}" -lt 0 || "${threat_level}" -gt 100 ]]; then
    log_warning \
      "无效威胁等级：${threat_level}，使用默认：${DEFAULT_THREAT_LEVEL}"
    threat_level=${DEFAULT_THREAT_LEVEL}
  fi

  local download_url
  download_url=$(get_threat_list_url "${threat_level}")
  log_info "正在下载威胁等级 ${threat_level} 的 IP 列表（等级越低，封禁范围越大）…"

  # 限制单次下载总时长与解压后大小，避免慢速源长期占用或压缩炸弹写满磁盘
  local download_timeout="${THREAT_DOWNLOAD_TIMEOUT:-300}"
  local max_uncompressed="${THREAT_MAX_UNCOMPRESSED_BYTES:-67108864}"
  local max_compressed="${THREAT_MAX_COMPRESSED_BYTES:-33554432}"
  [[ "$download_timeout" =~ ^[1-9][0-9]*$ ]] || download_timeout=300
  [[ "$max_uncompressed" =~ ^[1-9][0-9]*$ ]] || max_uncompressed=67108864
  [[ "$max_compressed" =~ ^[1-9][0-9]*$ ]] || max_compressed=33554432

  # 终端下显示进度并保留错误原因（DNS/404/TLS）。
  # 输出被重定向或写日志时保持安静，并用 -o /dev/null 抑制 wget 自身的日志文件。
  # -o /dev/null 会连同进度条与错误原因一起吞掉，因此只用于非终端分支。
  # 终端分支用 timeout --foreground 让 wget 保持在前台进程组（终端信号与进度输出语义）。
  local -a wget_opts timeout_opts
  if [[ -t 2 ]]; then
    timeout_opts=(--foreground)
    wget_opts=(--progress=bar:force:noscroll --timeout=60 --tries=3)
  else
    timeout_opts=()
    wget_opts=(-q --timeout=60 --tries=3 -o /dev/null)
  fi
  # 压缩包下载同样受文件大小配额限制（ulimit -f 在子 shell 内只作用于本次 wget），
  # 避免无限流写满 /run 或 /tmp；timeout -k 在到期后 5 秒强杀不退出进程。
  local max_comp_blocks=$(( max_compressed / 512 + 1 ))
  if ! ( ulimit -f "$max_comp_blocks" && timeout --kill-after=5 "${timeout_opts[@]}" \
    "$download_timeout" wget "${wget_opts[@]}" "${download_url}" -O "${temp_gz}" ); then
    log_error \
      "下载威胁 IP 列表失败或超过压缩大小上限（威胁等级：${threat_level}，上限 ${max_compressed} 字节）"
    rm -f -- "${temp_gz}"
    return 1
  fi
  if [[ "$(stat -c '%s' -- "${temp_gz}" 2>/dev/null || echo 0)" -gt "$max_compressed" ]]; then
    log_error "下载的威胁 IP 压缩包超过上限（${max_compressed} 字节）"
    rm -f -- "${temp_gz}"
    return 1
  fi
  # ulimit -f 以 512 字节块为单位；解压过程中超过上限会收到 SIGXFSZ 而失败
  local max_blocks=$(( max_uncompressed / 512 + 1 ))
  if ! ( ulimit -f "$max_blocks" && gzip -dc "${temp_gz}" > "${temp_txt}" ); then
    log_error "解压威胁 IP 列表失败或超过大小上限（${max_uncompressed} 字节）"
    rm -f -- "${temp_txt}"
    return 1
  fi
  if [[ "$(stat -c '%s' -- "${temp_txt}" 2>/dev/null || echo 0)" -gt "$max_uncompressed" ]]; then
    log_error "威胁 IP 列表解压后超过上限（${max_uncompressed} 字节）"
    rm -f -- "${temp_txt}"
    return 1
  fi
  if [[ ! -s "${temp_txt}" ]]; then
    log_error "威胁 IP 列表为空，放弃本次更新（保留现有封禁）"
    return 1
  fi
  rm -f -- "${temp_gz}"
  log_info "下载完成"
}



# IP 网段 awk 函数库（IPv4/IPv6 共用，纯 awk，不依赖 python）
#   netparse(s)  解析 "地址[/前缀]"（前缀须为纯数字，IPv4 0~32、IPv6 0~128）。成功返回 1 并设置：
#                NKEY 网络地址（主机位清零）的定长十六进制串（IPv4 8 位、IPv6 32 位，可直接按字符串排序/比较）、
#                NM 前缀长度、NFAM 4/6、NSLASH 原文是否带 "/"；格式非法返回 0。
#                IPv6 展开 :: 与内嵌 IPv4，大小写/前导 0/压缩写法不同的同一地址得到同一 NKEY
#   netcontains(pk, pm, xk, xm)  网段 pk/pm 是否包含 xk/xm（同族；CIDR 网段要么嵌套要么不相交，重叠即包含）
#   netend(k, m, bits)  返回网段 k/m 的区间结束键（同长度十六进制串）：保留高 m 位，其余位置 1。
#                        bits 为键空间位数（IPv4 键 8 位十六进制 -> 32，IPv6 键 32 位十六进制 -> 128）
#   netcanon()   按最近一次 netparse 结果输出规范写法（IPv4 点分十进制；IPv6 小写、去前导 0、最长连续 0 组压缩为 ::）
# shellcheck disable=SC2016  # awk 程序文本，$ 由 awk 解释
_THREAT_NET_AWK='
function hexv(h,   i, v) {
  v = 0
  for (i = 1; i <= length(h); i++) v = v * 16 + index("0123456789abcdef", substr(h, i, 1)) - 1
  return v
}
function v6group(t) { return t ~ /^[0-9a-f]+$/ && length(t) <= 4 }
function netparse(s,   p, m, o, g, n, i, lc, v4, dc, left, right, nl, nr, L, R, r, cut, val, key) {
  s = tolower(s); NSLASH = 0; m = -1
  p = index(s, "/")
  if (p) {
    m = substr(s, p + 1); s = substr(s, 1, p - 1); NSLASH = 1
    if (m !~ /^[0-9]+$/ || length(m) > 3) return 0
    m += 0
  }
  if (s ~ /^[0-9.]+$/) {
    if (split(s, o, ".") != 4) return 0
    for (i = 1; i <= 4; i++) if (o[i] !~ /^[0-9]+$/ || length(o[i]) > 3 || o[i] + 0 > 255) return 0
    if (m < 0) m = 32
    if (m > 32) return 0
    NFAM = 4; n = 2
    g[1] = o[1] * 256 + o[2]; g[2] = o[3] * 256 + o[4]
  } else {
    if (s !~ /^[0-9a-f:.]+$/ || !index(s, ":") || index(s, ":::")) return 0
    if (m < 0) m = 128
    if (m > 128) return 0
    # 内嵌 IPv4（如 ::ffff:1.2.3.4）：最后一段点分地址换成两组十六进制
    if (index(s, ".")) {
      for (lc = length(s); lc > 0 && substr(s, lc, 1) != ":"; lc--) ;
      v4 = substr(s, lc + 1)
      if (split(v4, o, ".") != 4) return 0
      for (i = 1; i <= 4; i++) if (o[i] !~ /^[0-9]+$/ || length(o[i]) > 3 || o[i] + 0 > 255) return 0
      s = substr(s, 1, lc) sprintf("%x:%x", o[1] * 256 + o[2], o[3] * 256 + o[4])
    }
    dc = index(s, "::")
    if (dc) {
      left = substr(s, 1, dc - 1); right = substr(s, dc + 2)
      if (index(right, "::")) return 0
    } else {
      left = s; right = ""
    }
    nl = left == "" ? 0 : split(left, L, ":")
    nr = right == "" ? 0 : split(right, R, ":")
    for (i = 1; i <= nl; i++) if (!v6group(L[i])) return 0
    for (i = 1; i <= nr; i++) if (!v6group(R[i])) return 0
    if (dc ? nl + nr > 7 : nl != 8) return 0
    NFAM = 6; n = 8
    for (i = 1; i <= 8; i++) g[i] = 0
    for (i = 1; i <= nl; i++) g[i] = hexv(L[i])
    for (i = 1; i <= nr; i++) g[8 - nr + i] = hexv(R[i])
  }
  NM = m; key = ""
  for (i = 1; i <= n; i++) {
    r = NM - 16 * (i - 1); val = g[i]
    if (r <= 0) val = 0
    else if (r < 16) { cut = 2 ^ (16 - r); val = int(val / cut) * cut }
    key = key sprintf("%04x", val)
  }
  NKEY = key
  return 1
}
function netcontains(pk, pm, xk, xm,   q, r) {
  if (length(pk) != length(xk) || pm + 0 > xm + 0) return 0
  q = int(pm / 4); r = pm % 4
  if (substr(pk, 1, q) != substr(xk, 1, q)) return 0
  if (r == 0) return 1
  return int(hexv(substr(pk, q + 1, 1)) / 2 ^ (4 - r)) == int(hexv(substr(xk, q + 1, 1)) / 2 ^ (4 - r))
}
function netend(k, m, bits,   nh, out, i, rem, v, low) {
  nh = bits / 4
  out = ""
  for (i = 1; i <= nh; i++) {
    rem = m - 4 * (i - 1)
    if (rem <= 0) { out = out "f"; continue }
    if (rem >= 4) { out = out substr(k, i, 1); continue }
    # 0 < rem < 4：保留该半字节高 rem 位，其余低位全部置 1
    low = 2 ^ (4 - rem)
    v = hexv(substr(k, i, 1))
    out = out sprintf("%x", v - v % low + low - 1)
  }
  return out
}
function netcanon(   i, h, a, b, out, bs, bl, cs, cl) {
  if (NFAM == 4) {
    a = hexv(substr(NKEY, 1, 4)); b = hexv(substr(NKEY, 5, 4))
    out = int(a / 256) "." (a % 256) "." int(b / 256) "." (b % 256)
  } else {
    bs = 0; bl = 0; cl = 0
    for (i = 1; i <= 8; i++) {
      h[i] = hexv(substr(NKEY, 4 * i - 3, 4))
      if (h[i] == 0) { if (!cl) cs = i; cl++; if (cl > bl) { bl = cl; bs = cs } } else cl = 0
    }
    if (bl < 2) bs = 0
    out = ""
    for (i = 1; i <= 8; i++) {
      if (bs && i == bs) { out = out "::"; i += bl - 1; continue }
      out = out ((out == "" || substr(out, length(out), 1) == ":") ? "" : ":") sprintf("%x", h[i])
    }
  }
  return NSLASH ? out "/" NM : out
}
'

# 流水线阶段一：清洗、校验、分类、规范化（单趟 awk）
# 复用 norm/clean/v4ok/v4mask/v6ok/sipclass 规则，输出改为网段键：
#   每行 "NKEY<TAB>PREFIX<TAB>规范写法<TAB>威胁等级"；范围展开为每个地址一条（不补 /32）
# 威胁等级取自原始行 "IP # LEVEL TIMESTAMP CC" 中 "#" 后的第一个 token（0~100），
# 缺失、非数字或越界按 0；必须在 norm() 去注释之前从原始行提取。范围展开的每个地址共享该行等级。
# 归一化后为空的行（空行、整行注释、纯空白、空引号）直接跳过，不计数也不告警
# 旧 sipcalc 对 IPv6 前缀 >128 的宽松接受行为有意不迁移：NKEY 无法表达，直接判无效并只告警一次
# 参数：$1 - 原始列表；$2/$3 - IPv4/IPv6 中间文件；$4 - 告警文件；$5 - 统计文件
# 统计文件为一行 "TOTAL VALID INVALID WARNINGS"（TOTAL/VALID 按展开后的条目计数）
# 返回：0 成功（无有效条目也返回 0，由调用方按 VALID 判断），1 参数或 awk 执行失败
pipeline_build_entries() {
  local input_file="${1:-}" out_v4="${2:-}" out_v6="${3:-}" warn_file="${4:-}" stats_file="${5:-}"

  if [[ -z "${input_file}" || -z "${out_v4}" || -z "${out_v6}" \
    || -z "${warn_file}" || -z "${stats_file}" ]]; then
    return 1
  fi
  [[ -f "${input_file}" ]] || return 1

  : > "${out_v4}"
  : > "${out_v6}"
  : > "${warn_file}"
  : > "${stats_file}"

  LC_ALL=C awk -v out4="${out_v4}" -v out6="${out_v6}" \
    -v warnf="${warn_file}" -v statsf="${stats_file}" \
    -v maxr="${MAX_RANGE_SIZE}" -v maxw="${MAX_PARSE_WARNINGS}" \
    "${_THREAT_NET_AWK}"'
    # 告警只写前 maxw 条（其余只计数）；列表原文去掉控制字符并截断到 80 字符，防止日志/终端注入与刷屏
    function warn(m) { if (++nw <= maxw) print m >> warnf }
    function clean(s) {
      gsub("[\001-\037\177]", "", s)
      if (length(s) > 80) s = substr(s, 1, 80) "（已截断）"
      return s
    }
    # 形如 d{1,3}.d{1,3}.d{1,3}.d{1,3}（mawk 旧版不支持 {m,n}，逐段判断）
    function quad(s,   o, i) {
      if (split(s, o, ".") != 4) return 0
      for (i = 1; i <= 4; i++) if (o[i] !~ /^[0-9]+$/ || length(o[i]) > 3) return 0
      return 1
    }
    # sipcalc validate_v4addr：四段、每段 1~3 位且 ≤ 255
    function v4ok(s,   o) {
      if (!quad(s)) return 0
      split(s, o, ".")
      return o[1] + 0 <= 255 && o[2] + 0 <= 255 && o[3] + 0 <= 255 && o[4] + 0 <= 255
    }
    function ip2n(s,   o) { split(s, o, "."); return ((o[1] * 256 + o[2]) * 256 + o[3]) * 256 + o[4] }
    # sipcalc validate_netmask == 2：a.b.c.d/m（"/" 前最多取 15 个字符），m 为 1~2 位且 ≤ 32
    function v4mask(s,   p, m) {
      p = index(s, "/")
      if (!p || length(s) > 18) return 0
      if (!v4ok(substr(s, 1, p - 1 < 15 ? p - 1 : 15))) return 0
      m = substr(s, p + 1)
      return m ~ /^[0-9][0-9]?$/ && m + 0 <= 32
    }
    # sipcalc validate_s_v6addr；v4in6=1 时 a 为内嵌 IPv4 之前的部分（如 "::ffff:"）
    function v6s(a, v4in6,   n, u, t, nc, cp, g, i) {
      n = length(a)
      if (n < 2 || n > 39 || a ~ /[^0-9A-Fa-f:]/ || index(a, ":::")) return 0
      if (substr(a, 1, 1) == ":" && substr(a, 2, 1) != ":") return 0
      if (!v4in6 && substr(a, n, 1) == ":" && substr(a, n - 1, 1) != ":") return 0
      u = a; nc = gsub(/:/, "", u)
      u = a; cp = gsub(/::/, "", u)
      if (cp > 1 || (!cp && nc != 7 - v4in6) || (cp && nc > 7 - v4in6)) return 0
      g = split(a, t, ":")
      for (i = 1; i <= g; i++) if (length(t[i]) > 4) return 0
      return 1
    }
    # sipcalc validate_v6addr（含 split_ipv6addr 的拆分方式：前缀长度 1~3 个任意字符、内嵌 IPv4）
    function v6ok(s,   n, p, t, nm, v4, pd, pc, x, y, k, e, len) {
      n = length(s); nm = ""; v4 = ""
      p = index(s, "/")
      t = s
      if (p && gsub(/\//, "/", t) == 1 && n - p + 1 > 1 && n - p + 1 < 5) nm = substr(s, p + 1)
      pd = index(s, "."); pc = index(s, ":")
      x = pd ? n - pd + 1 : 0; y = pc ? n - pc + 1 : 0
      t = s
      if (gsub(/\./, ".", t) == 3 && x < y) {
        for (k = pd - 1; substr(s, k, 1) != ":"; k--) ;
        e = p ? p - 1 : n
        if (e - k >= 7 && e - k <= 15) v4 = substr(s, k + 1, e - k)
      }
      len = n - length(v4) - length(nm) - (nm != "")
      if (len <= 1 || len >= 40) return 0
      if (!v6s(substr(s, 1, len), v4 != "")) return 0
      return v4 == "" || v4ok(v4)
    }
    # 旧实现 validate_ip（sipcalc 输出 -[ipv4 / -[ipv6）：4 / 6 / 0
    # "-" 开头的参数会被 sipcalc 当作选项（"-" 本身还会读走 stdin），一律视为无效
    function sipclass(s) {
      if (substr(s, 1, 1) == "-") return 0
      if (v6ok(s)) return 6
      if (v4mask(s) || v4ok(s)) return 4
      return 0
    }
    # cut -d"#" -f1 | xargs（GNU xargs + /bin/echo）
    function norm(s,   p, n, i, c, q, cur, hq, tk, nt, st, r) {
      p = index(s, "#"); if (p) s = substr(s, 1, p - 1)
      n = length(s); q = ""; cur = ""; hq = 0; nt = 0
      for (i = 1; i <= n; i++) {
        c = substr(s, i, 1)
        if (q != "") { if (c == q) q = ""; else cur = cur c; continue }
        # 参数开始前跳过所有空白字符（含 \r \v \f）；参数内部只有空格/Tab 才分隔
        if (cur == "" && !hq && index(" \t\r\v\f", c)) continue
        # 引号括起的空串（""）也算一个参数，echo 输出时会多出空格
        if (c == " " || c == "\t") { if (cur != "" || hq) tk[++nt] = cur; cur = ""; hq = 0; continue }
        if (c == "\\") { cur = cur (i < n ? substr(s, ++i, 1) : "\n"); continue }
        if (c == "\"" || c == "\047") { q = c; hq = 1; continue }
        cur = cur c
      }
      # 引号未闭合：xargs 只执行已完整的参数
      if (q == "" && (cur != "" || hq)) tk[++nt] = cur
      for (st = 1; st <= nt && tk[st] ~ /^-[neE]+$/; st++) ;
      r = ""
      for (i = st; i <= nt; i++) r = r (i > st ? " " : "") tk[i]
      sub(/\n+$/, "", r)
      return r
    }
    # 威胁等级：原始行 "#" 后的第一个 token，0~100；缺失、非数字或越界按 0
    function level_of(s,   p, rest, v) {
      p = index(s, "#")
      if (!p) return 0
      rest = substr(s, p + 1)
      sub(/^[ \t\r\v\f]+/, "", rest)
      if (!match(rest, /^[^ \t\r\v\f]+/)) return 0
      v = substr(rest, 1, RLENGTH)
      if (v !~ /^[0-9]+$/ || length(v) > 3) return 0
      v += 0
      if (v > 100) return 0
      return v
    }
    # 输出一条已解析条目（netparse 生成网段键与规范写法），成功返回 1
    function emit(c, family, lvl,   parsed) {
      parsed = netparse(c)
      if (!parsed || NFAM != family) return 0
      if (family == 4) print NKEY "\t" NM "\t" netcanon() "\t" lvl >> out4
      else print NKEY "\t" NM "\t" netcanon() "\t" lvl >> out6
      return 1
    }
    # IPv4 快速路径：直接用 32 位数值算出网络地址、网段键与规范写法，避免 netparse/netcanon 重复解析
    # n 为地址数值，m 为前缀长度，slash 表示原文是否带 "/"；返回值与 emit 一致
    function emit4fast(n, m, slash, lvl,   net, key, out) {
      if (m < 32) net = int(n / 2 ^ (32 - m)) * 2 ^ (32 - m)
      else net = n
      key = sprintf("%04x%04x", int(net / 65536), net % 65536)
      out = int(net / 16777216) "." int(net / 65536) % 256 "." int(net / 256) % 256 "." net % 256
      if (slash) out = out "/" m
      print key "\t" m "\t" out "\t" lvl >> out4
      return 1
    }
    # 返回本次解析写出的条目数（范围展开可多于 1）；0 无输出；-1 已发针对性告警的无效
    function parse(c, lvl,   t, p, m, sn, en, cnt, i, n, k) {
      if (c ~ /^[0-9.]+\/[0-9]+$/ && split(c, t, "/") == 2 && quad(t[1]) && length(t[2]) <= 2 \
        && t[2] + 0 <= 32 && v4ok(t[1])) return emit4fast(ip2n(t[1]), t[2] + 0, 1, lvl)
      if (c ~ /^[0-9a-fA-F:]+\/[0-9]+$/) {
        p = index(c, "/"); m = substr(c, p + 1)
        if (length(m) <= 3) {
          # 旧 sipcalc 的宽松接受行为有意不迁移：NKEY 无法表达 >128，判无效且只告警一次
          if (m + 0 > 128) { warn("无效 IPv6 CIDR 掩码：" clean(c)); return -1 }
          else if (!v6ok(c)) warn("无效 IPv6 CIDR 格式：" clean(c))
          else return emit(c, 6, lvl)
        }
      }
      if (c ~ /^[0-9.]+-[0-9.]+$/ && split(c, t, "-") == 2 && quad(t[1]) && quad(t[2])) {
        if (!v4ok(t[1]) || !v4ok(t[2])) warn("无效 IPv4 范围地址：" clean(c))
        else {
          sn = ip2n(t[1]); en = ip2n(t[2]); cnt = en - sn + 1
          if (sn > en) warn("无效 IPv4 范围：" clean(c) "（起始地址大于结束地址）")
          else if (cnt > maxr) warn("IPv4 范围过大：" clean(c) "（" sprintf("%.0f", cnt) " 条，建议使用 CIDR 格式）")
          else {
            n = 0
            for (i = sn; i <= en; i++) {
              if (!emit4fast(i, 32, 0, lvl)) return 0
              n++
            }
            return n
          }
        }
      }
      if (c ~ /^[0-9a-fA-F:]+-[0-9a-fA-F:]+$/) {
        split(c, t, "-")
        if (!v6ok(t[1]) || !v6ok(t[2])) warn("无效 IPv6 范围：" clean(c))
        else {
          if (!emit(t[1], 6, lvl) || !emit(t[2], 6, lvl)) return 0
          return 2
        }
      }
      k = sipclass(c)
      if (k == 4) return emit4fast(ip2n(c), 32, 0, lvl)
      if (k == 6) return emit(c, 6, lvl)
      return 0
    }
    $0 == "" { next }
    {
      # 等级必须在 norm() 去注释之前从原始行提取
      lvl = level_of($0)
      c = norm($0)
      # 空行、整行注释、纯空白与空引号归一化后为空：跳过，不计数也不告警
      if (c == "") { next }
      made = parse(c, lvl)
      if (made > 0) ok += made
      else {
        # parse 返回 -1 表示已发出针对性告警（如 IPv6 前缀 >128），不再追加通用告警
        if (made != -1) warn("无效输入：" clean($0))
        bad++
      }
    }
    END { printf "%d %d %d %d\n", ok + bad, ok, bad, nw > statsf }
  ' "${input_file}" || { log_error "解析 IP 列表失败"; return 1; }
}

# 流水线阶段一输出排序：按 (NKEY, 前缀, 威胁等级降序) 排列后按 (NKEY, 前缀) 去重，保留最高等级
# 参数：$1 - 条目文件；返回：0 成功，1 参数无效或排序/去重失败
pipeline_sort_entries() {
  local entries_file="${1:-}" tmp_file=""
  if [[ -z "${entries_file}" || ! -f "${entries_file}" ]]; then
    return 1
  fi
  tmp_file="${entries_file}.sort.tmp"
  # 同一 (网段键, 前缀) 的高等级排在前面，供下一步去重时保留第一条
  if ! LC_ALL=C sort -t$'\t' -k1,1 -k2,2n -k4,4nr "${entries_file}" -o "${tmp_file}"; then
    rm -f -- "${tmp_file}"
    return 1
  fi
  if ! LC_ALL=C awk -F'\t' '!seen[$1 FS $2]++' "${tmp_file}" > "${entries_file}"; then
    rm -f -- "${tmp_file}"
    return 1
  fi
  rm -f -- "${tmp_file}"
  return 0
}


# 收集受保护地址（不得被封禁）：保留/私有网段、本机地址、当前登录会话来源
collect_protected_addresses() {
  printf '%s\n' 0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 127.0.0.0/8 169.254.0.0/16 \
    172.16.0.0/12 192.168.0.0/16 224.0.0.0/4 240.0.0.0/4
  if command -v ip &>/dev/null; then
    ip -o addr show 2>/dev/null | awk '{print $4}' | cut -d/ -f1 || true
  fi
  if [[ -n "${SSH_CLIENT:-}" ]]; then
    printf '%s\n' "${SSH_CLIENT%% *}"
  fi
  if command -v who &>/dev/null; then
    who 2>/dev/null | grep -oE '\([0-9a-fA-F:.]+\)' | tr -d '()' || true
  fi
}

# 流水线阶段二：把受保护地址转换为按起始键排序、已合并重叠/相邻段的区间列表
# 每行输出 "START<TAB>END"（同长度十六进制键）；IPv6 追加内置保护段（回环/链路本地/唯一本地/组播）
# 参数：$1 - IPv4|IPv6；$2 - 输出文件；$3 - 可选，已采集的受保护地址文件（缺省时自行采集）
# 返回：0 成功，1 参数无效或 awk/sort 失败
pipeline_collect_protected() {
  local family="${1:-}" out_intervals="${2:-}" raw_file="${3:-}"
  local famnum bits rc=0 own_raw=0

  [[ -n "${family}" && -n "${out_intervals}" ]] || return 1
  case "${family}" in
    IPv4) famnum=4; bits=32 ;;
    IPv6) famnum=6; bits=128 ;;
    *) return 1 ;;
  esac

  if [[ -z "${raw_file}" ]]; then
    raw_file=$(create_temp_file "protected_raw" ".txt") || return 1
    collect_protected_addresses > "${raw_file}"
    own_raw=1
  fi

  {
    cat -- "${raw_file}"
    # IPv6 内置保护段：未指定地址、回环、链路本地、唯一本地与组播，与旧 IPv6 过滤行为一致
    if [[ "${family}" == "IPv6" ]]; then
      printf '%s\n' '::/128' '::1/128' 'fe80::/10' 'fc00::/7' 'ff00::/8' \
        '::ffff:0:0/96' '64:ff9b::/96' '2002::/16'
    fi
  } | LC_ALL=C awk -v fam="${famnum}" -v bits="${bits}" "${_THREAT_NET_AWK}"'
    netparse($1) && NFAM == fam { print NKEY "\t" netend(NKEY, NM, bits) }
  ' \
    | LC_ALL=C sort -k1,1 \
    | LC_ALL=C awk "${_THREAT_NET_AWK}"'
      # 定长十六进制串 +1（用于判断相邻区间）；全 f 溢出时回绕为全 0
      function hinc(s,   i, d, out) {
        out = s
        for (i = length(s); i >= 1; i--) {
          d = index("0123456789abcdef", substr(out, i, 1))
          if (d < 16) {
            out = substr(out, 1, i - 1) substr("0123456789abcdef", d + 1, 1) substr(out, i + 1)
            return out
          }
          out = substr(out, 1, i - 1) "0" substr(out, i + 1)
        }
        return out
      }
      {
        s = "" $1; e = "" $2
        if (!have) { cs = s; ce = e; have = 1; next }
        if (s <= ce || s == hinc(ce)) { if (e > ce) ce = e; next }
        print cs "\t" ce
        cs = s; ce = e
      }
      END { if (have) print cs "\t" ce }
    ' > "${out_intervals}" || rc=1

  if [[ "${own_raw}" -eq 1 ]]; then
    rm -f -- "${raw_file}"
  fi
  return "${rc}"
}

# 流水线阶段二：双指针扫描有序条目，剔除命中保护区间者、合并被上一保留项包含者
# 参数：$1 - 有序条目（NKEY<TAB>PREFIX<TAB>CANON<TAB>SCORE）；$2 - 区间（START<TAB>END）；
#       $3 - 输出文件（NKEY<TAB>PREFIX<TAB>CANON<TAB>SCORE）；$4 - 统计文件（一行 "KEPT PROTECTED MERGED WIDE"）
# 被上一保留项包含的条目整条丢弃，其威胁等级并入保留项（取最大值）；保护区命中仍整条丢弃
# 过宽条目（前缀小于 MIN_IPV4_PREFIX / MIN_IPV6_PREFIX）直接丢弃，保持原有下限语义
# 返回：0 成功，1 参数无效或 awk 失败
pipeline_protect_merge() {
  local entries_file="${1:-}" intervals_file="${2:-}" out_file="${3:-}" stats_file="${4:-}"

  [[ -n "${entries_file}" && -n "${intervals_file}" \
    && -n "${out_file}" && -n "${stats_file}" ]] || return 1
  [[ -f "${entries_file}" && -f "${intervals_file}" ]] || return 1

  : > "${out_file}"
  LC_ALL=C awk -v statsf="${stats_file}" \
    -v min4="${MIN_IPV4_PREFIX:-16}" -v min6="${MIN_IPV6_PREFIX:-32}" \
    "${_THREAT_NET_AWK}"'
    FILENAME == ARGV[1] { is[++ni] = "" $1; ie[ni] = "" $2; next }
    {
      key = "" $1; pfx = $2 + 0; score = $4 + 0
      if (length(key) == 8) { kbits = 32; minp = min4 } else { kbits = 128; minp = min6 }
      if (pfx < minp) { wide++; next }
      ee = netend(key, pfx, kbits)
      # 推进区间指针：跳过结束键早于条目起始的区间
      while (ip < ni && ie[ip + 1] < key) ip++
      # 当前区间结束 >= 条目起始 且 区间起始 <= 条目结束：两段有交集（任一方向包含都算命中）
      if (ip < ni && is[ip + 1] <= ee) { prot++; next }
      # 被上一条保留项包含：丢弃本条，等级并入保留项
      if (have && netcontains(lk, lm, key, pfx)) {
        merged++
        if (score > ls) ls = score
        next
      }
      # 输出上一条保留项（此时其后所有被包含条目已并入）
      if (have) { print pk "\t" pm "\t" pc "\t" ls; kept++ }
      lk = key; lm = pfx; pk = key; pm = pfx; pc = $3; ls = score; have = 1
    }
    END {
      if (have) { print pk "\t" pm "\t" pc "\t" ls; kept++ }
      printf "%d %d %d %d\n", kept + 0, prot + 0, merged + 0, wide + 0 > statsf
    }
  ' "${intervals_file}" "${entries_file}" > "${out_file}" || return 1
  return 0
}

# 流水线阶段二：按 MAX_IP_LIMIT 截断最终列表（合并后截断，结果确定），输出最终条数
# 未超限：输出仅含规范写法（去掉网段键/前缀/等级列）；
# 超限：按威胁等级降序、网段键升序保留前 limit 条，再按网段键排序输出规范写法
# 参数：$1 - 列表文件（NKEY<TAB>PREFIX<TAB>CANON<TAB>SCORE）；$2 - 类型（IPv4/IPv6，用于日志）；
#       返回：0 成功，1 参数无效或截断失败；stdout 输出最终条数
pipeline_cap() {
  local out_file="${1:-}" family="${2:-}" limit="${MAX_IP_LIMIT:-65536}"
  local count tmp_file sel_file

  [[ -n "${out_file}" && -f "${out_file}" ]] || return 1
  [[ "${limit}" =~ ^[0-9]+$ ]] || limit=65536
  count=$(wc -l < "${out_file}") || count=0

  tmp_file="${out_file}.cap.tmp"
  if [[ "${count}" -le "${limit}" ]]; then
    if ! LC_ALL=C cut -f3 < "${out_file}" > "${tmp_file}"; then
      rm -f -- "${tmp_file}"
      return 1
    fi
    mv -- "${tmp_file}" "${out_file}" || return 1
    printf "%s" "${count}"
    return 0
  fi

  sel_file="${out_file}.cap.sel"
  if ! LC_ALL=C sort -t$'\t' -k4,4nr -k1,1 "${out_file}" > "${sel_file}"; then
    rm -f -- "${sel_file}" "${tmp_file}"
    return 1
  fi
  if ! LC_ALL=C head -n "${limit}" "${sel_file}" \
    | LC_ALL=C sort -t$'\t' -k1,1 \
    | LC_ALL=C cut -f3 > "${tmp_file}"; then
    rm -f -- "${sel_file}" "${tmp_file}"
    return 1
  fi
  rm -f -- "${sel_file}"
  mv -- "${tmp_file}" "${out_file}" || return 1
  log_info "${family} 超过上限：按威胁等级优先保留 ${limit} 条，另有 $(( count - limit )) 条本次不封禁"
  printf "%s" "${limit}"
}

# 处理 IP 列表：清洗解析 → 排序 → 保护区间过滤与重叠合并 → 截断（只生成文件，不改防火墙）
# 参数：$1 - 输入列表；$2/$3 - IPv4/IPv6 输出文件
# 返回：0 至少一侧有结果；1 无有效条目/全部被过滤/解析失败（调用方应保留现有封禁）
process_ip_list() {
  local input_file="${1:-}" output_v4="${2:-}" output_v6="${3:-}"
  local raw4 raw6 warn_file stats_file iv4 iv6 out4 out6 st4 st6 prot_raw
  local valid=0 invalid=0 nwarn=0 count4=0 count6=0
  local prot4=0 wide4=0 prot6=0 wide6=0
  local msg rc=0

  [[ -n "${input_file}" && -n "${output_v4}" && -n "${output_v6}" ]] || return 1
  [[ -f "${input_file}" ]] || return 1

  raw4=$(create_temp_file "pipe_v4" ".txt") || return 1
  raw6=$(create_temp_file "pipe_v6" ".txt") || return 1
  warn_file=$(create_temp_file "pipe_warn" ".txt") || return 1
  stats_file=$(create_temp_file "pipe_stats" ".txt") || return 1
  iv4=$(create_temp_file "pipe_iv4" ".txt") || return 1
  iv6=$(create_temp_file "pipe_iv6" ".txt") || return 1
  out4=$(create_temp_file "pipe_out4" ".txt") || return 1
  out6=$(create_temp_file "pipe_out6" ".txt") || return 1
  st4=$(create_temp_file "pipe_st4" ".txt") || return 1
  st6=$(create_temp_file "pipe_st6" ".txt") || return 1
  prot_raw=$(create_temp_file "pipe_prot" ".txt") || return 1

  # 阶段一：清洗、校验、分类、规范化（单趟 awk）
  if ! pipeline_build_entries "${input_file}" "${raw4}" "${raw6}" "${warn_file}" "${stats_file}"; then
    # 失败原因已由 pipeline_build_entries 记录，这里只标记失败，避免重复告警
    rc=1
  fi

  if [[ "${rc}" -eq 0 ]]; then
    while IFS= read -r msg; do
      log_warning "${msg}"
    done < "${warn_file}"
    IFS=' ' read -r _ valid invalid nwarn < "${stats_file}" || true
    [[ "${valid:-}" =~ ^[0-9]+$ ]] || valid=0
    [[ "${invalid:-}" =~ ^[0-9]+$ ]] || invalid=0
    [[ "${nwarn:-}" =~ ^[0-9]+$ ]] || nwarn=0
    if [[ "${nwarn}" -gt "${MAX_PARSE_WARNINGS:-20}" ]]; then
      log_warning "其余 $(( nwarn - ${MAX_PARSE_WARNINGS:-20} )) 条解析告警已省略（共 ${nwarn} 条）"
    fi
    if [[ "${valid}" -le 0 ]]; then
      if [[ "${invalid}" -gt 0 ]]; then
        log_warning "所有输入 IP（${invalid} 条）无效，已跳过"
      else
        log_warning "IP 列表为空或仅包含注释，无需处理"
      fi
      rc=1
    fi
  fi

  # 阶段一后：按 (NKEY, 前缀) 排序
  if [[ "${rc}" -eq 0 ]]; then
    pipeline_sort_entries "${raw4}" || rc=1
    pipeline_sort_entries "${raw6}" || rc=1
  fi

  # 阶段二：受保护地址只采集一次，两协议族共用
  if [[ "${rc}" -eq 0 ]]; then
    collect_protected_addresses > "${prot_raw}"
    pipeline_collect_protected IPv4 "${iv4}" "${prot_raw}" || rc=1
    pipeline_collect_protected IPv6 "${iv6}" "${prot_raw}" || rc=1
  fi

  # 阶段二：过滤命中的条目、合并被包含的条目、输出规范写法
  if [[ "${rc}" -eq 0 ]]; then
    pipeline_protect_merge "${raw4}" "${iv4}" "${out4}" "${st4}" || rc=1
    pipeline_protect_merge "${raw6}" "${iv6}" "${out6}" "${st6}" || rc=1
    IFS=' ' read -r _ prot4 _ wide4 < "${st4}" || true
    IFS=' ' read -r _ prot6 _ wide6 < "${st6}" || true
    [[ "${prot4:-}" =~ ^[0-9]+$ ]] || prot4=0
    [[ "${wide4:-}" =~ ^[0-9]+$ ]] || wide4=0
    [[ "${prot6:-}" =~ ^[0-9]+$ ]] || prot6=0
    [[ "${wide6:-}" =~ ^[0-9]+$ ]] || wide6=0
    # 只保留用户可理解的剔除统计；保留/合并属内部过程
    if [[ $((prot4 + wide4 + prot6 + wide6)) -gt 0 ]]; then
      log_detail "剔除统计：受保护 $(( prot4 + prot6 )) 条，过宽 $(( wide4 + wide6 )) 条"
    fi
  fi

  # 阶段二：按 MAX_IP_LIMIT 截断
  if [[ "${rc}" -eq 0 ]]; then
    count4=$(pipeline_cap "${out4}" "IPv4") || rc=1
    count6=$(pipeline_cap "${out6}" "IPv6") || rc=1
    [[ "${count4:-}" =~ ^[0-9]+$ ]] || count4=0
    [[ "${count6:-}" =~ ^[0-9]+$ ]] || count6=0
    if [[ "${rc}" -eq 0 && "${count4}" -eq 0 && "${count6}" -eq 0 ]]; then
      log_error "过滤后无可封禁的 IP"
      rc=1
    fi
  fi

  if [[ "${rc}" -eq 0 ]]; then
    cp -- "${out4}" "${output_v4}" || rc=1
    cp -- "${out6}" "${output_v6}" || rc=1
  fi
  if [[ "${rc}" -ne 0 ]]; then
    # 失败时不留下半成品；调用方保留现有封禁
    : > "${output_v4}" 2>/dev/null || true
    : > "${output_v6}" 2>/dev/null || true
  fi

  rm -f -- "${raw4}" "${raw6}" "${warn_file}" "${stats_file}" "${prot_raw}" \
    "${iv4}" "${iv6}" "${out4}" "${out6}" "${st4}" "${st6}"
  return "${rc}"
}
