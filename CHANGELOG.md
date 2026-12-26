# Changelog

## [v1.0.5] - 2026-12-26

### Fixed
- `wallpaper`（1.0.2）：调整启用、禁用流程，先将功能状态、定时任务和动作标记完整写入，再直接重启 Cockpit，修复在 Cockpit 网页终端内操作时因会话断开导致定时任务注册失败或状态未写入的问题；启用前提前检查 Cockpit 是否运行，重启失败时保留已保存配置并提示手动重启；同步更新模块计划说明、单元测试与用户文档

## [v1.0.4] - 2026-12-26

### Changed
- 最新稳定版改由发布平台元数据解析：GitHub 使用 `releases/latest`，Gitee 使用 Release 列表筛选非预发布正式版，失败时自动回退另一平台与备用接口；预发布版本不会成为最新版，平台返回非正式版或格式异常时拒绝安装与自动更新；平台不可用时回退 main 分支 `install.sh` 的 `DEBNAS_RELEASE_TAG`
- 仓库内 `install.sh` 始终保持 `latest` 通道；发布页附件中的 `install.sh` 为构建时生成的固定版本安装器，只安装对应发布版本；`debnas update` 无参数仍只升不降，显式 `--tag` 行为不变
- 发布工具调整：`tools/release.sh` 的 `--bump` 正式版同步更新 `args.sh` 的 `DEBNAS_VERSION` 与 `install.sh` 的 `DEBNAS_RELEASE_TAG`，预发布只更新 `args.sh`；构建时生成 pinned `install.sh` 并纳入 `SHA256SUMS` 与自检；移除 `--channel`、`--is-newer`
- 发布工作流移除 `finalize-main` 与 `RELEASE_BOT_TOKEN` 依赖，正式版双平台核验通过后由无提交的 `sync-gitee-main` 快进同步 Gitee main，不再产生 main 通道切换的额外提交
- 同步更新测试、内部维护文档与用户文档

## [v1.0.3] - 2026-12-26

### Changed
- 五个定时模块默认调度错峰：`threat-ips` 每天 00:15、`hosts-sync` 每天 00:30、`wallpaper` 每天 00:45、`sys-patches` 每天 01:00、`auto-updates` 每天 01:15，避免同一时间并发触发并避开凌晨镜像站同步窗口；已注册的旧条目不会自动改写，需重新设置定时；同步五个模块 `@version`（threat-ips 2.0.1、hosts-sync 2.0.1、wallpaper 1.0.1、sys-patches 1.1.1、auto-updates 1.3.2）
- 移除 `LATEST` 版本指针文件：最新稳定版本号改由 main 分支 `install.sh` 的 `DEBNAS_RELEASE_TAG` 提供，`debnas update`、`debnas check-update` 与安装脚本直接解析该常量
- 发布工作流收尾合并到 `finalize-main`：双平台附件核验通过后在同一个收尾提交中把 main 切换为 latest 通道，并推送 GitHub 与 Gitee main
- 发布脚本与维护文档同步收尾自动化说明（`tools/release.sh` 不再生成 `LATEST`，`release.yml` 采用 `finalize-main`）

### Fixed
- 发布测试：`resolve_install_tag` 的回退版本断言改为从 `install.sh` 动态读取 `DEBNAS_RELEASE_TAG`，修复硬编码旧版本号在升级后导致的用例失败

## [v1.0.2] - 2026-12-23

### Changed
- 固定版本与分支安装支持手动检测发布更新：`debnas check-update` 与菜单「关于项目 → 更新脚本」发现新版本后由用户确认是否升级；固定版本保持固定版本，分支保持原分支，不自动升级
- GitHub Actions 工作流升级到 Node.js 24 版本（`actions/checkout` v7.0.1、`actions/upload-artifact` v7.0.2、`actions/download-artifact` v8.0.2）

### Fixed
- 修复菜单「关于项目 → 更新脚本」更新 stable/latest 安装后被误写成固定版本、之后不再检查发布更新的问题
- 修复 Gitee 发行版说明更新失败及发布说明不同步的问题：仓库根 `CHANGELOG.md` 纳入正式发行版记录，`tools/publish-gitee.sh` 更新发行版时补充 `tag_name`，Gitee 发布任务使用 main 分支工具脚本

## [v1.0.1] - 2026-12-23

### Changed
- `wallpaper`、`hosts-sync`、`sys-patches` 菜单交互与 `auto-updates` 对齐：只保留启用/禁用，移除独立的「定时设置」三级菜单；点击启用时在交互终端询问定时表达式（已有自定义调度优先，否则取 `@cron_schedule`，缺省每天 00:00；非交互/一键部署沿用已有或默认值），启用成功即注册定时任务，注册失败则回滚功能状态并返回失败；新增公共函数 `cron_resolve_schedule` / `cron_prompt_schedule` / `cron_select_schedule`（`lib/ui/cron-menu.sh`）

### Fixed
- `apt_update_safe`：为 `apt update` 增加跨进程 flock 互斥锁（`apt-update`，等待上限 `APT_LOCK_TIMEOUT`），修复「检查系统更新」与「自动安全更新」两个定时任务在同一时间触发时，`fuser` 探测竞态导致其中一个 `apt update` 因 APT 锁冲突失败的问题；并发调用现在串行等待并依次成功，超时才报错
- `install.sh` / `release_fetch`：新增安静下载模式（第 6 参数 `quiet=1`），`resolve_install_tag` 探测 `LATEST` 时使用该模式；修复通过 `bash <(wget -qO- …/install.sh)` 安装时，终端被内部 wget 下载 `LATEST` 的连接、302 跳转与进度信息刷屏的问题（发布包下载仍保留终端进度条）
- 依赖模块就绪检查（`check_module_deps_ready`）：状态记录未成功时，按依赖模块声明的 `@ready_service`（服务运行中）或 `@ready_check`（公共库只读检查函数返回 0）兜底判定；`firewall`（`firewalld`）、`docker-ce`（`docker`）、`cockpit`（`cockpit.socket`）与 `sources`（`apt_source_ready`：校验 DEB822 源包含系统代号与 backports）已声明，修复系统已安装运行服务或已原生配置好软件源但未通过本工具执行对应模块时，`threat-ips` / `fail2ban` / `docker-apps` / `docker-mirror` / `cockpit-ext` / `wallpaper` 等模块仍提示“依赖模块尚未完成”的问题

## [v1.0.0] - 2026-12-19

DebNAS 首个正式版本，面向 Debian 12 / 13（amd64）。通过交互式菜单与一键部署方案，将 Debian 快速配置为可用于文件共享、备份、影音与容器管理的 NAS 系统。

### 安装与更新
- 支持国内 `cn` / 国际 `global` 来源，以及 Gitee / GitHub 双下载通道与自动备用源回退。
- 支持稳定版、固定版本和开发分支安装；已安装用户重复运行安装命令时直接覆盖更新，保留配置和状态。
- 发布产物使用 SHA-256 校验（`SHA256SUMS`），提供 `debnas check-update`、`debnas update`、`debnas region`、`debnas doctor` 等命令。
- 新增 `debnas paths`、`debnas files` 与 `debnas export-support`，方便查看文件布局和生成排障支持包。
- 菜单「关于项目」新增更新检查与版本提示，固定版本和分支安装不会自动升级。

### 功能模块
- **基础系统**：配置软件源（官方源、高校源、商业源与自定义镜像分组选择，同步 Docker 源并支持自动回退）、安装基础工具。
- **管理面板**：Cockpit 面板、45Drives 官方插件、Cockpit 外网访问、虚拟机组件、Cockpit 接管网络、登录页壁纸。
- **安全防护**：安全加固（faillock 账户锁定、会话历史审计、空闲登出、su 限制）、自动安全更新、firewalld 防火墙、Fail2ban、威胁 IP 封禁。
- **容器管理**：Docker CE、Docker 镜像加速、容器应用部署。
- **系统工具**：Hosts 同步、Tailscale、ACL 权限管理、BBR 加速、系统更新检查、服务状态查询、定时任务概览、统一邮件通知。
- **卸载**：只移除 DebNAS 自身文件，生成卸载报告，保留系统配置、软件包与数据。

### 体验与可靠性
- 统一的交互菜单风格与日志级别（`[INFO]` / `[DONE]` / `[WARN]` / `[ERROR]`），精简安装提示，窄终端与窗口变化下布局更稳定。
- 统一通知邮件格式与状态文案，移除了用户界面中的 emoji 和内部术语。
- 改进部署目录整树替换、失败回滚、更新锁、临时文件清理及下载解压超时/限额保护。
- 威胁 IP 封禁模块重构为两趟扫描与增量防火墙写入，支持封禁上限配置；修复大量模块异常处理、写入回滚和状态判断问题。

### 完整性校验
- Release 页面提供 `debnas-v1.0.0.tar.gz`、`install.sh` 与 `SHA256SUMS` 三个附件，GitHub 与 Gitee 两端附件一致。
