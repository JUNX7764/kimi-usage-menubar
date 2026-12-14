# KimiUsage 当前架构概览

> 状态：当前架构摘要。最后核对：2026-12-14。
> 本文解释模块与边界，函数级行为以源码和测试为准。

## 1. 应用形态

KimiUsage 是 macOS 13+、Apple Silicon 的原生 AppKit 菜单栏应用，无 Swift Package 依赖。凭据、网络、Token 聚合和面板控制仍在 `KimiUsage.swift`；额度周期历史已拆入 `Sources/QuotaCycle*.swift`，匀速参考纯计算拆入 `Sources/QuotaPace.swift`，Godwit/Power Tools 采集位于 `Sources/ClientUsage.swift`，悬停开合逻辑拆入 `Sources/PanelHover.swift`，唯一顶层入口为根目录 `main.swift`。面板使用原生 `NSPopover`，不是 SwiftUI 面板。

应用身份保持为：

- 仓库：`JUNX7764/kimi-usage-menubar`
- Bundle / LaunchAgent：`com.local.kimi-usage`
- 应用：`KimiUsage.app`

## 2. 模块边界

| 模块 | 当前职责 |
|---|---|
| `CredStore` | 读取 Kimi 桌面端配置；月度认证续期时合并并原子写回 |
| `Fetcher` | 查询 5 小时、7 天、月度额度与账号信息；Transport 可注入，401 续期重试支持离线测试 |
| `QuotaPace` | 三窗口匀速参考纯计算：显式 `now`、固定窗口秒数、0.001 量化、异常无线与原始比例比较说明 |
| `TokenAggregator` | 汇总 Kimi Work、Kimi Code、ZCode、Proma、Claude Code、Hermes、Godwit、Power Tools 的本地用量 |
| `UpdateChecker` | 检查 GitHub Release 和更新资产 |
| `UpdateProgressController` | 后台更新、进度恢复和错误展示 |
| `UsagePanelController` | 原生 Popover、额度与模型明细交互、周期浏览状态、卡片布局（`KimiPanelLayout` 显隐/排序）、⚙ 面板设置菜单与面板背景样式（纯色/液态玻璃/经典毛玻璃）；`PanelRootView` 承接面板窗口内 ⌘Q 兜底 |
| `PanelHover` | 悬停显示状态面板：`PanelHoverGeometry`（inclusive 边缘与 8pt 桥区）、`PanelHoverIntent`（延迟转换 token 簿记）、`panelHoverClickOutcome`（点击决策矩阵）、`PanelHoverPreference`（`panel.hoverOpen.enabled`，缺省开）与 `PanelHoverController`（NSTrackingArea 边界事件驱动，闭包注入可测） |
| `QuotaCycleHistory` | 7 天额度观测模型、候选/确认状态机、UI 快照与稳定分页 |
| `QuotaCycleStore` | 加盐凭据作用域、0700/0600 权限、版本化 JSON 与保存节奏 |
| `QuotaCycleCoordinator` | 串行 load → reduce → persist、作用域代际和失败回退 |
| `QuotaCycleHistoryView` | 原生单槽（GLM v1.5.3 同构：灰槽+底部填充）、图例行/状态行、翻页、选择、键盘与 VoiceOver |
| `AppDelegate` | 生命周期、刷新调度、自启、历史样本 gate 和状态聚合 |
| `KimiOfflineRegression` | 使用临时目录与假数据的离线自检 |

多文件编译保持根目录 `main.swift` 为唯一 top-level 入口，`build.sh` 显式列出生产源文件。后续拆分仍优先分离凭据、网络、Token 聚合、更新和 UI，不把周期算法重新堆回主文件。

## 3. 主要数据流

### 额度与认证

Kimi 桌面端配置 → 内存认证状态 → Kimi 远程接口 → 新鲜度与错误合并 → Popover 和诊断状态。

`AccountScope` 在主线程核对 Code key 和 Web 登录凭据。确认换号或退出时递增代际，清除上一账号的展示值、成功时间与浏览状态，重新按 Code key 激活历史。旧回调不能更新界面或释放新轮的刷新锁。文件暂时不可读时保留原作用域，接收本机扫描结果，下一次读取恢复时重新查询月度和账号。

401 续期是当前配置写回路径。写回必须保留客户端并发轮换结果、原子替换和仅所有者权限；认证字段不得写入日志、缓存、测试或提交。应用与 `--once` 共用分窗口响应合并，月度备援在汇合后统一处理。月度正源失败而 Kimi Code 新格式响应带有效备援值（`monthUsedFallback`）时，同步推进 `lastMonthSuccessAt`。ISO 时间解析（`ISO.parse`）加锁互斥，按日分桶键基于线程安全的公历 `Calendar`。快轮刷新缓存面板模型以跳过无变化重建，`status.json` 通过单趟指纹剔除 `lastAttemptAt` 控制写盘节奏。

匀速参考不新增数据流或调度：`rebuildMenu` 的统一 `now` + 已合并的三窗口 `used/reset/error/stale` → `QuotaPace.make` → 可选 `UsagePanelModel.Quota.pace` → 原生两行额度卡。参考 `T=(reset-now)/duration`，5h/7d/月度固定 18000/604800/2592000 秒，量化到 0.001 后才进入面板等值比较；月度备援只经合并后的 `monthReset` 进入。缺值、非法值、到期、超窗、错误或过期一律 nil。每窗 24pt 上行放标题、剩余百分比和 reset，下行是独立占满卡片内容宽度的进度条，卡头无「重置时间」列头。视图以原始剩余 R 填充，8pt 轨道居中于 14pt 画布，4pt 参考线以 `labelColor` 实芯加 1pt `windowBackgroundColor` 边框在端点完整显示；tooltip/VoiceOver 的差值使用原始 R，`<1%` 不当作零。

### 额度周期历史

本次有效 7 天额度响应 → 样本 gate → 凭据加盐作用域与代际 → 串行状态机/持久化 → typed 快照 → 原生单槽卡片。只复用现有 10 秒额度请求，不读取慢轮账号信息、不使用 merged 旧值、不从本地 Token 反推。完整口径见 `17-quota-cycle-history.md`。

### 本地 Token

本地 JSONL / JSON / SQLite → 只读扫描与来源去重 → `scan-state-v6.json` → 今日、近 7 日、近 30 日及模型明细。

JSONL 增量扫描按「offset + scanRevision + mtime + inode」四重身份指纹判定跳过与重扫：macOS 13.3+（`fileIdentifier` 可得）同 inode 变大走追加增量快路，inode 变化或等长原地改写清零重扫；13.0-13.2 回退为 mtime 整体复位（替换必重扫，接受追加全量重扫），正确性两分支一致。自检经 gate override 在同一二进制内双分支执行锁定。`TokenAggregator` 对各文件与来源执行原地单趟聚合，并在汇总时裁剪窗口外过期日期（含未变化缓存文件与卸载后 Hermes 的 `rowCacheDays`）。

`Sources/ClientUsage.swift` 每轮替换 Godwit 和 Power Tools 的用量快照，扫描状态只持久化这两个来源的按日模型总量。Godwit 单条只读 SQL 同时取用量和缓存，不叠加会话累计。Power Tools 只解码直连 API 外部代理的统计字段，按会话文件名与轮次 ID 去重，跳过 Claude 等桥接后端和宿主用量镜像。没有外部代理目录属于正常情况，面板注明未覆盖的功能。两个来源的缓存分子、分母只在当轮读取成功时一起加入。

原始会话与数据库只读。ZCode 在同一只读事务中读取用量和缓存，任一路读取失败则缓存卡跳过该来源。扫描缓存进入聚合前校验数字对长度。目录遍历中途失败时，不清除该目录未枚举到的历史贡献。单个文件读取失败时，面板与命令行均提示来源和失败数量。

面板保留按日和模型合并的用量，快轮只更新 Code 额度字段。命令行按扫描时刻分别计算 Work 和 API 客户端的今日、近 7 天、近 30 天用量。面板按快照版本、本地日键、覆盖情况和两组来源过期状态缓存四张统计卡，跨日时按统一日期重算所有窗口，不计未来日。缺少模型名、来源不可读、重复日志和 SQLite 中途失败必须按既定边界降级，不能将部分结果当成完整成功。

### 自动更新

GitHub Release → 按 `update.sh` 接受的目标格式筛选版本，读取对应说明 → 面板内查看说明并确认 → 下载前快速校验（当前版本可比较性与升级方向、多副本冲突、LaunchAgent 已加载路径）→ ZIP / SHA256 下载 → 身份、版本、签名与离线自检 → 暂存 → 停止目标进程（短间隔轮询等待退出，最多 25 × 0.2s）→ 换包 → 健康检查 → 成功清理或失败回滚。

更新器只处理当前应用路径和 `com.local.kimi-usage`，不得按名称模糊终止其他进程。

### 面板设置入口与背景样式

头部最右缘 `gearshape` ⚙ 按钮（`PanelActionButton`，24×24 圆形 hover 底）→ 统一原生 NSMenu 分组结构（顺序固定 9 项：`外观与布局` 组头（禁用）→ `卡片显示与排序…` → 原位设置页，`KimiPanelLayout` 显隐/排序经单 key `panelCardLayout.v1` 持久化；`背景样式（当前生效样式）` 子菜单：纯色 / 液态玻璃 / 经典毛玻璃，旧系统液态项标题「液态玻璃（需 macOS 26+）」且父标题用降级后实值 → 分隔线 → `通用设置` 组头（禁用）→ `悬停自动展开` 开关 → `开机自启` 开关 → 分隔线 → `退出 KimiUsage` ⌘Q，经 `quitItemHandler` 在宿主执行）→ `PanelBackgroundStyle` → UserDefaults 单 key `panelBackgroundStyle` → `applyBackgroundStyle()` → 背景层 hidden/opacity。

- 缺省与非法值回退 solid；打开、切换、系统无障碍通知（经 `NSWorkspace.shared.notificationCenter` 注册）共用同一应用入口，切换不重建面板内容。
- solid：`PanelSolidBackgroundView` opacity=1（无历史 0.9 混合）；classicMaterial：仅 `NSVisualEffectView(.popover)`；liquidGlass：两层自绘背景全部隐藏，露出 macOS 26+ 新 SDK 原生 NSPopover chrome，不引入 NSGlassEffectView / NSPanel。卡片底色为 `labelColor@0.035`，描边为 `labelColor@0.09`，无阴影。
- 旧系统禁用液态菜单项并渲染降级 classicMaterial；「降低透明度」临时强制 solid 且不改写持久化偏好。
- NSMenu 弹出期间挂起面板 local/global 事件 monitor（避免面板被自己的 monitor 关闭），结束后恢复；主 Popover 保持 transient。
- 预览回归经 `--visual-preview-background=` / `--visual-preview-backdrop` / `--visual-preview-background-test=` / `--visual-preview-background-menu-test` 走覆盖模式，所有预览路径不写真实 UserDefaults；矩阵/单拍不弹真实 NSMenu，背板只存在于预览进程，合成截图带面板墨水有效性守门。
- 底栏单行：`[版本胶囊][更新圆点] ←spacer→ [更新时间][数据刷新]`。版本胶囊 `.pillNeutral`、刷新胶囊 `.accentSubtle`（均 `PanelActionButton`，attributedTitle 显式居中段落——富文本不吃 button.alignment；icon+文字 NSTextAttachment 合成单行，icon-文字间距 ≤6pt、内容垂直居中、左右 padding 对称）；更新时间 7 天失败显示红字「刷新失败」并以 tooltip 保留完整错误行（含最后成功时间）；退出按钮已从底栏移除，⌘Q 由面板根容器 `PanelRootView.performKeyEquivalent` 兜底（先收面板再退出，其余按键放行子视图）。
- 手动刷新在飞位：`manualRefreshInFlight` 仅手动刷新置位（自动 10s 轮询不置位），闸门无排队手动接手才清位，20s DispatchWorkItem 兜底强制清位；在飞时刷新胶囊「刷新中…」并禁点，经 `refreshInFlight` 进面板模型等值比较。

### 悬停显示状态面板

菜单栏图标与面板内容视图各挂 `NSTrackingArea`（`PanelHoverTracking` 经 NSResponder 转发边界事件，零轮询）→ `PanelHoverController` 驻留 0.2s 开 / 离组 0.30s 收（`PanelHoverIntent` token 簿记丢弃陈旧触发）→ `openPanel(byHover:)` 共用点击打开全路径。图标-面板间 8pt 桥区计入保持区；边界判定 inclusive。点击语义由 `panelHoverClickOutcome` 决策矩阵定义：未开=打开、hover 打开中首次点击=pin（面板内点击同样 pin）、pin 后再点=关闭。偏好 `panel.hoverOpen.enabled` 缺省开；翻转以控制器为准、生产落盘、预览不落盘。预览/GUI 回归仅在 `--visual-preview-hover-test` 启用（该旗标下 Popover 改 `applicationDefined`，时序回归 `testHoverPresentation` 全程注入固定矩形与指针位置）。

### 开机自启（LaunchAgent）

真值 = `~/Library/LaunchAgents/com.local.kimi-usage.plist` 存在与否，与 `update.sh` 的 AGENT_PREF 语义同源（换包时 plist 存在且指向本副本则 bootstrap 保活，缺失视为 OFF），脚本不改。默认开（v1.7.13 起）：首次生产启动经纯决策 `LoginItemDecision.autoInstallNeeded(plistExists:optedOut:)`——plist 存在 → 不动；缺失且 UserDefaults `login.item.optedOut` 无标记 → 自动安装；有标记 → 尊重用户。安装/移除抽为 `installLoginItem()` / `removeLoginItem()`，显式开关唯一入口在 ⚙ 面板设置菜单（旧的状态菜单勾选与面板底部 checkbox 已移除），经闭包注入宿主共用 `onToggleLogin`：OFF 先置 optedOut 再删 plist（两步间被杀最坏态收敛为「plist 在 + 标记在」，真值胜出）、ON 清除。安装 = 确保 `~/Library/LaunchAgents` 目录存在 + XML plist 原子写（KeepAlive 仅非正常退出重启）+ 后台串行队列调用 `launchctl` 执行加载态校正 bootstrap（bootout 同样走后台串行队列，不阻塞主线程）；bootstrap 前以纯函数 `LoginItemDecision.isLaunchdManaged`（XPC_SERVICE_NAME == job label；真机实测 open/Finder 的 LaunchServices 拉起签名为 `application.<bundleid>` 前缀且 ppid 与 agent 拉起同为 1 不可区分，终端直启无该键）判定当前进程是否本 job 托管实例，非托管跳过 bootstrap 防 RunAtLoad 立即 spawn 第二实例双开、plist 留待下次登录生效。失败两种模式分开：plist 写失败 → 下次启动重跑决策自然重试；bootstrap 失败或非托管跳过 → plist 已写入、下次登录 launchd 加载生效。生产启动的自动安装失败仅 NSLog（含 exec 路径；面板未开提示不可见），显式开关失败用面板提示。`--self-test` 与所有 `--visual-preview*` 绝不触碰 LaunchAgent，自动安装只在真实生产启动路径执行；launchctl 行为不进任何自动化测试。

## 4. 信任边界

- Kimi 接口与本地客户端格式可能变化，解析失败必须显式降级。
- 本地配置写回与官方客户端之间没有共同文件锁，已知并发窗口不能宣称完全消除。
- GitHub Release 与 SHA256 来自同一信任源；ad-hoc 签名不提供独立发布者身份验证。
- 离线 mock、真实接口验证和真实安装验收是不同证据。
- 当前没有 CI 强制发布门禁，也没有完整系统版本兼容性矩阵。
