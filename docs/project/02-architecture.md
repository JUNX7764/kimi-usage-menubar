# KimiUsage 当前架构概览

> 状态：当前架构摘要。额度与周期口径核对于 2026-12-24。
> 本文解释模块与边界，函数级行为以源码和测试为准。

## 1. 应用形态

KimiUsage 是 macOS 13+、Apple Silicon 的原生 AppKit 菜单栏应用，无 Swift Package 依赖。凭据、网络、Token 聚合和面板控制仍在 `KimiUsage.swift`；额度周期历史已拆入 `Sources/QuotaCycle*.swift`，匀速参考与额度概览纯计算分别拆入 `Sources/QuotaPace.swift`、`Sources/QuotaOverview.swift`，Godwit/Power Tools 采集位于 `Sources/ClientUsage.swift`，Nowledge 内置账本见 `Sources/NowledgeUsage.swift`，悬停开合逻辑拆入 `Sources/PanelHover.swift`，唯一顶层入口为根目录 `main.swift`。面板使用原生 `NSPopover`，不是 SwiftUI 面板。

应用身份保持为：

- 仓库：`JUNX7764/kimi-usage-menubar`
- Bundle / LaunchAgent：`com.local.kimi-usage`
- 应用：`KimiUsage.app`

## 2. 模块边界

| 模块 | 当前职责 |
|---|---|
| `CredStore` | 读取 Kimi 桌面端配置；月度认证续期时合并并原子写回 |
| `Fetcher` | 查询 5 小时与月度额度、可选周窗及账号信息。Transport 可注入，401 续期重试支持离线测试 |
| `QuotaPace` | 匀速参考纯计算，显式 `now`、已确认的订阅周期或估算时长、0.001 量化、异常无线与原始比例比较说明 |
| `QuotaOverview` | 5 小时、月度及可选周窗的结构等分、完整窗口 allowance、Double 差值和 reset 展示；不读取时钟或外部状态 |
| `MenuBarPaceTier` / `StackImage` | 菜单栏 `5H`/`1M` 数值的六档速度差配色（剩余 − 匀速参考的整数百分点差）；`Line.quota` 以 `lastOK` 为参考时刻、保留 `quietRetry` 去抖，参考不可用回退 `RemainingColorTier` |
| `TokenAggregator` | 汇总 Work、CLI、Proma、Claude Code、ZCode、Hermes、Godwit、Power Tools、Nowledge Mem |
| `UsageDatabase` | 提供客户端 SQLite 只读连接，校验关闭后的 WAL 主库，读取结果通过校验后才能替换快照 |
| `NowledgeUsageReader` | 内置任务白名单、缺报计数、按日模型快照与失败回退 |
| `PanelPresentation` / `PanelMaterial` | 阅读锚点、每日比较、刷新反馈与逐卡材质 |
| `AnonymousStats` | 正常启动按 UTC 日期每天最多尝试一次，确认更新时另记一次。只发送随机安装 ID、应用名、事件和版本号。设置 `anonStatsEnabled` 为 false 可关闭，命令行测试和预览均跳过。 |
| `UpdateChecker` | 检查 GitHub Release 和更新资产 |
| `UpdateProgressController` | 后台更新、进度恢复和错误展示 |
| `UsagePanelController` | 原生 Popover、额度与模型明细交互、周期浏览状态、卡片布局（`KimiPanelLayout` 显隐/排序/折叠）、⚙ 面板设置菜单与面板背景样式（纯色/液态玻璃/经典毛玻璃）；`PanelRootView` 承接面板窗口内 ⌘Q 兜底 |
| `MoonPanel` / `MoonPhaseView` / `MoonQuotaMeter` | 样式偏好、双周期读数与可选周窗、按 5 小时余额绘制月球、连续额度条和匀速比较。原生预览回归见 `MoonPanelPreview`。 |
| `MoonDetailSection` | 月相明细中五个可折叠分区共用面板背景，各自保留滚动定位和键盘焦点。`MoonSectionPreview` 传递趋势、周期、工具和缓存数据，`MoonSummaryGraphic` 绘制缩略图。 |
| `PanelHeading` | 五张可折叠卡片通过 `KimiSectionHeading` 提供整行点击和独立周期控件，收起时放摘要。卡头只有一个键盘焦点。切换时复用其他卡片，按控件标识恢复焦点。主动开合联动箭头、同组子行和后续分区。系统减少动态效果时禁用。 |
| `PanelMotion` | 经典与月相在点击打开、悬停打开和重开时首帧即显示最终内容。面板内的交互共用 0.75 倍视觉速度，原时长除以 0.75。指针反馈 160ms、内容过渡 240ms、几何变化 320ms、数值约 427ms、月光和图表 640ms。切换内容时分组错开最多约 139ms。关闭面板或减少动态效果时直接收尾。悬停开关延时、忙碌门槛和刷新时间独立。 |
| `PanelHover` | 悬停显示状态面板：`PanelHoverGeometry`（inclusive 边缘与 8pt 桥区）、`PanelHoverIntent`（延迟转换 token 簿记）、`panelHoverClickOutcome`（点击决策矩阵）、`PanelHoverPreference`（`panel.hoverOpen.enabled`，缺省开）与 `PanelHoverController`（NSTrackingArea 边界事件驱动，闭包注入可测） |
| `QuotaCycleHistory` | 订阅月额度观测模型、候选/确认状态机、UI 快照与稳定分页 |
| `QuotaCycleStore` | 加盐凭据作用域、0700/0600 权限、版本化 JSON 与保存节奏 |
| `QuotaCycleCoordinator` | 串行 load → reduce → persist、作用域代际和失败回退 |
| `QuotaCycleHistoryView` | 原生单槽（GLM v1.5.3 同构：灰槽+底部填充）、图例行/状态行、翻页、选择、键盘与 VoiceOver |
| `AppDelegate` | 生命周期、刷新调度、自启、历史样本 gate 和状态聚合 |
| `KimiOfflineRegression` | 使用临时目录与假数据的离线自检 |

多文件编译保持根目录 `main.swift` 为唯一 top-level 入口，`build.sh` 显式列出生产源文件。后续拆分仍优先分离凭据、网络、Token 聚合、更新和 UI，不把周期算法重新堆回主文件。

## 3. 主要数据流

### 额度与认证

菜单栏始终显示 5 小时（`5H`）和本订阅月（`1M`）的剩余额度。面板与命令行共用相同的取数优先级。

| 来源 | 刷新 | 用途 |
| --- | --- | --- |
| Code `GET /coding/v1/usages` | 约 10 秒 | `limit_5h` 与 `limit_month_total` 两项主读数。仅在明确收到有效 `limit_7d` 时额外在面板显示周窗。 |
| Web `GetSubscription` | 约 5 分钟及手动刷新 | 获取套餐。Code 缺少有效月度总额时，`FEATURE_OMNI` 提供月度备援。 |

`UsageData` 按来源一起更新月度比例、重置时间和观测时间。按接收时间剔除已过期结果，再让 Code 月度总额优先于 Web，`limit_month_code` 不替代总额。App 在沿用有效期内的 Code 读数时，仅接受重置时间与之相差不超过 2 秒的 Web 备援。周窗缺失不算刷新失败，旧 `usage.limit/remaining` 没有明确周期，不据此推算周额度。收到有效的双周期响应后清除之前的周读数和成功时间，整次请求失败则保留已有读数并标明异常。

`AccountScope` 在主线程核对 Code key 和 Web 登录凭据。确认换号或退出时递增代际，清除上一账号的展示值、成功时间与浏览状态，重新按 Code key 激活历史。旧回调不能更新界面或释放新轮的刷新锁。文件暂时不可读时保留原作用域，接收本机扫描结果，下一次读取恢复时重新查询月度和账号。账号响应成功后，昵称和打码手机号整组替换，缺失字段清空。请求失败时保留上次资料。意外返回完整号码时，解析阶段只保留打码尾号。

Web 订阅和账号查询共用请求处理。只有实际的 HTTP 401 响应才能触发续期，单条请求链最多重试一次。写回必须保留客户端并发轮换结果、原子替换和仅所有者权限；认证字段不得写入日志、缓存、测试或提交。5 小时和周窗按 Code 返回时间排除已到期样本，成功时间按窗口独立更新，月度使用有效备援时也更新 `lastMonthSuccessAt`。ISO 时间解析（`ISO.parse`）加锁互斥，按日分桶键基于线程安全的公历 `Calendar`。快轮刷新缓存面板模型以跳过无变化重建，`status.json` 的比较副本忽略 `lastAttemptAt`，各项成功时间只比较有无。内容变化时立即写入，时间滚动时按 60 秒心跳保存完整快照。

匀速参考不新增数据流或调度：`rebuildMenu` 的统一 `now` + 各窗口最终的 `used/reset/error/stale` → `QuotaPace.make` / `QuotaOverview` → typed `UsagePanelModel.Quota` → 经典或月相额度视图。参考 `T=(reset-now)/duration`，5 小时按 18000 秒，兼容周窗按 604800 秒。月度优先使用历史确认的本期起点和本次可信重置时间之差。起点未知、周期不符或记录不完整时回退到 30 天（2592000 秒）估算。参考线和余额折合时长共用分母，四等分结构不变。量化到 0.001 后才进入面板等值比较。经典版和月相共用百分点差计算，消除 `1 - 0.8` 与 `0.2` 之间的浮点尾差，保留真实的小差值方向。缺值、非法值、到期、超窗、错误或过期一律无 pace。经典版每窗 24pt 上行放标题、剩余百分比和 reset，下行是独立占满卡片内容宽度的进度条，卡头无「重置时间」列头。视图以原始剩余 R 填充，8pt 轨道居中于 18pt 画布，4×14pt 参考线以 `labelColor` 实芯加 1pt `windowBackgroundColor` 边框在端点完整显示。5 小时、月度分别绘制 4、3 个结构圆点（可选周窗 6 个），与 pace 有效性解耦；每点以轨道侧底层 + 填充侧裁切 overlay 保持跨界、明暗和灰态对比，与参考线碰撞时隐藏圆点。额度标题与余额按 38pt、42pt 对齐。低于 20% 且比参考少、距重置超过一小时时，保留重置时间并在下方常显匀速折算和百分点差。其他有效窗口悬停或 Tab 聚焦时在原 reset 位置临时显示估算值；同时在轨道下方用与差值文字同色的 2pt 下划线连接实际填充末端与参考线中心，持平不绘制，移开且失焦恢复；无效数据不伪造比较。reset 支持今天/明天、最后一小时倒计时和到期状态，经典版保留完整时间提示，两版均提供 VoiceOver 说明。菜单栏标签与数值分开绘制（21pt 两行，标签固定 16pt 槽从 `textX` 左对齐，两行数值右对齐到共同右边缘 `textX + 16 + max(当前数值宽)`，`%` 与个/十位成列；画布宽 `ceil(rightEdge+1)` 随当前数值收紧：两位百分比 42pt，含 `100%` 时 49pt；`⚠` 沿用 GlmUsage `geometry` 作左侧 badge 列仅在警示时占宽），符合暂缓条件的首次短暂失败等待下轮，其余失败立即标记，两项异常共用原 5H 位置的图标，5H/1M 到期后显示「⚠」和「--」，不沿用旧百分比。

菜单栏数值颜色由独立的 `MenuBarPaceTier` 分档，`RemainingColorTier` 一行未改，面板与月光视图仍只按剩余比例取色。`StackImage.Line.quota` 收到 `paceDuration` 时以 `remainingInt − referenceInt` 取档（两者都按 `Fmt.barPct` 口径四舍五入为整数，不用 `quotaTierPercent` 的 20% 修正）：`d ≥ 16` 青、`6～15` 绿、`0～5` 常规（`labelColor`）、`−5～−1` 黄、`−15～−6` 橙、`d ≤ −16` 红，剩余为 0 一律红优先。参考线以 `lastOK ?? now` 调 `QuotaPace.make(error: nil, stale: false)`：余额是采样时刻的值，若用当前时钟，参考会在 10 秒轮询间隙持续前进、档位随之漂移；报错或过期时保留的旧值同样按采样时刻比较，`BarRenderKey` 因而只在档位真正变化时重绘。5 小时传 `QuotaPace.fiveHourDuration` 与 `lastFiveHourSuccessAt`，月度传 `QuotaPace.monthDuration`、`historySnapshot` 与 `lastMonthSuccessAt`（已确认换月时 `QuotaPace.make` 自动改用真实订阅时长，否则 30 天估算），与 `rebuildMenu` 中两窗 `quota(...)` 的 `duration` 同口径。`⚠` 前缀与 `quietRetry` 去抖沿用原规则，不受配色影响；`pace == nil`、`remaining == nil` 或未请求时 `paceTier` 为 nil，`valueAttributed` 回到 `RemainingColorTier(remaining:)`，`--` 始终走原色。

### 月度额度回顾

历史只接收本轮 Code `limit_month_total` 的有效已用比例与重置时间，复用现有额度请求。采样后按密钥加盐分区与账号代际校验，串行处理周期切换和持久化，再向面板交付快照。按官方重置时间分期，不套用自然月或 30 天估算。仅新鲜、同周期且与有效 Code 读数一致的历史会标为当前。Web 备援、保留的旧值和本机 Token 均不入账。

月度历史写入 `monthly-history-v2.json`，旧周历史 `history-v1.json` 只读加载，独立显示在「旧周额度记录」。详见[月度额度回顾](17-quota-cycle-history.md)。

### 本地 Token

`Sources/NowledgeUsage.swift` 只读 `~/Library/Application Support/co.nowledge.mem.desktop/builtin_agents/state/token_usage.jsonl`。仅 identity_extraction、knowledge_agent、decision、ai_now、ai_now_history_checkpoint 五类内置任务贡献 Token；排除导入会话，去掉 `subscription:` 后走 `clientModel` / `isKimiModel`，不分摊或估算。缺模型或缺用量只累计缺报次数，账本自身的 `missing_usage` 汇总可无 src。按本地 D−29…D 分桶，合入 API、模型、工具占比和日图；无缓存字段，分子分母均排除。`scan-state-v6.json` 新增可选快照，指纹、时区和采样日匹配才复用；只接收换行提交的记录，轮换后整份替换，坏行、读取失败或扫描中途文件变更保留兼容旧快照并报错；整个状态目录消失则按来源不在处理，窗口内历史仍保留。`--tokens-once` 展示各窗口缺报次数。

本地 JSONL / JSON / SQLite → 只读扫描与来源去重 → `scan-state-v6.json` → 今日、近 7 日、近 30 日及模型明细。

Work v7 与 CLI v5 直接按 LF 字节拆分 UTF-8，兼容 CRLF，保留 JSON 字符串中的 Unicode 分隔符。只解析完整行，文件读取前后核对身份和元数据，失败保留上轮快照。逐文件释放解码对象。异常 Token 计数整条跳过，输入、输出和缓存同时排除，记录最近受影响的日期以维持不完整提示。多个 API 根重合时，同一实际路径只读一次。按最长目录前缀、根目录自身是否为链接以及固定工具顺序选择唯一归属，用量与缓存同归属。

文件缓存记录时区、扫描修订、已读偏移、mtime 和 inode。时区或修订变化时重建该文件，SQLite 快照不随之清空。未变化文件复用缓存。升级时跳过已超出保留期、未变化且没有贡献的旧文件，此类文件有新追加时从头读取。Work 变化时重读以恢复请求上下文。macOS 13.3+ 下的 CLI 在文件变短、身份变化或等长但修改时间变化时全读。同一文件变长时核对已读部分的 SHA256 摘要，缺失或不一致则从头扫描。已读部分不超过 8 KiB 时覆盖全部，更大时采样首尾各 4 KiB，单独改写中段再追加可能漏检。13.0–13.2 无 inode 时修改时间变化即全读。两条路径均有离线回归。汇总时原地合并并裁剪过期日期，包括未变化文件以及已卸载 Hermes 的 `rowCacheDays`。

`Sources/ClientUsage.swift` 每轮替换 Godwit 和 Power Tools 的用量快照，这两个来源仅持久化按日模型总量。Godwit 单条只读 SQL 同时取用量和缓存，不叠加会话累计。Power Tools 先按直连 API 后端、会话文件名和 Kimi 模型筛选，再解码各轮用量并按轮次 ID 去重。无关会话缺少用量不影响统计；命中的会话缺少必要计数时仍按读取失败处理，保留上次用量。没有外部代理目录属于正常情况，面板注明未覆盖的功能。两个来源的缓存分子、分母只在当轮读取成功时一起加入。

原始会话与数据库只读。ZCode、Hermes、Godwit 优先使用标准 SQLite 连接。macOS 上 WAL 库关闭后，首次读页可能因缺少辅助文件返回 `SQLITE_CANTOPEN`。此时按真实路径检查主库文件头、单一硬链接及三种辅助文件，满足条件才以 `mode=ro&immutable=1` 重试。发现任何日志、共享内存文件、路径重定向或主库指纹变化时拒绝回退结果。其他错误按来源读取失败处理。面板从本轮工具状态提取失败的 API 客户端名称，其他来源独立刷新。

ZCode 在同一只读事务中读取用量和缓存，任一路读取失败则缓存卡跳过该来源。ZCode 和 Hermes 的异常计数使本轮相应用量或缓存读取失败，避免负数冲减或非数值触发重新累计。未填写的 NULL 继续按零计。扫描缓存进入聚合前校验数字对长度、有限性和非负性。目录遍历中途失败时，不清除该目录未枚举到的历史贡献。单个文件读取失败时，面板与命令行均提示来源和失败数量。

面板保留按日和模型合并的用量，快轮只更新 Code 额度字段。命令行按扫描时刻分别计算 Work 和 API 客户端的今日、近 7 天、近 30 天用量。面板按快照版本、本地日键、覆盖情况和两组来源过期状态缓存四张统计卡，跨日时按统一日期重算所有窗口，不计未来日。缺少模型名、来源不可读、重复日志和 SQLite 中途失败必须按既定边界降级，不能将部分结果当成完整成功。

### 自动更新

GitHub Release → 按 `update.sh` 接受的目标格式筛选版本，读取对应说明 → 面板独立内容区查看说明并确认 → 下载前快速校验（当前版本可比较性与升级方向、多副本冲突、LaunchAgent 已加载路径）→ ZIP / SHA256 下载 → 身份、版本、签名与离线自检 → 暂存 → 停止目标进程（短间隔轮询等待退出，最多 25 × 0.2s）→ 换包 → 健康检查 → 成功清理或失败回滚。

更新器要求当前目录名为 `KimiUsage.app`，校验 `com.local.kimi-usage` 和可执行文件，不按名称终止其他进程。校验清单须与对固定 ZIP 重新计算的单行输出完全相同。暂存后复核应用身份、签名、目标版本、已安装版本、其他副本及服务指向，再停旧。恢复标记只接受安装目录下对应的暂存路径，恢复失败时保留备份及标记。

### 面板样式与卡片布局

⚙ → 面板样式在同一个 `UsagePanelController` 内切换「经典」与「月相 · 探索版」。`panel.design.v1` 独立保存 `classic` 或 `moon`，没有记录时默认月相，未知字符串回退经典。两者共用额度、用量、背景与卡片布局，切换不触发额外取数。

月相概览固定展示剩余额度和展开的每日趋势，忽略旧布局的显隐、排序和折叠状态，不回写偏好。「查看明细」按 `KimiPanelLayout.visibleOrder(moon:)` 展示完整布局，排序编辑器同样按当前样式展示。各窗口共用 `MoonQuotaSection` 内的深蓝背景，绘制限制在额度区内。在明细里隐藏全部卡片后仍能返回概览。顶部月亮的亮面跟随有效的 5 小时剩余比例，异常或到期时不画月球。月度读数在下方通栏展示。有明确周窗时才拆为左侧 7 天、右侧月度。`MoonQuotaMeter` 按原始剩余比例填充连续圆角横条，圆点位置由 `Quota.divisions` 决定。香槟金竖线和差值线复用同一份有效比较数据。悬停或 Tab 临时查看，点击固定。差值显示在独立说明行，重置时间保持可见。月相额度读数与说明行将完整折算说明交给辅助功能，不注册鼠标悬浮提示。月相模式下重复的文字说明由控件在构造时省略，截断文字使用 AppKit 的 allowsExpansionToolTips。工具精确读数和环比口径只挂在对应的名称上。切换回经典版重新构造控件，不改系统提示偏好。

`MoonPullBackground` 与文档栈同属 `NSClipView`，位于栈后方。底色从文档上沿向上延伸一个视口，向下重叠 1pt 遮住像素取整误差，不改变滚动范围、弹性或事件命中。每次重建结束后，只有 `lunarFirst` 成立且实际首行是 `MoonQuotaSection` 时才显示。

`UsagePanelController.makeCard` 在月相明细里用 `MoonDetailSection` 包裹本机用量、每日趋势、月度额度回顾、工具明细和缓存命中。分隔线和正文对齐上方的 5 小时额度条，距面板边缘 21pt。分区共用原有数据模型和展开操作，缩略图让位于标题和数值，不参与点击或键盘导航。经典版沿用独立卡片。月相概览与紧随额度的每日趋势共用读数和日图位置，进入明细时在原位增加折叠入口与环比。

`PanelSymbolButton` 为明细、日图区间和刷新按钮共用的原生按钮。文字按字形边界计算，符号单独居中，原生标题、快捷键、键盘焦点与全宽点击范围保持在按钮上。日图首行按真实行宽和文字宽度为日期、读数、单位和范围分配空间。图表只改变绘制高度和色带，日期命中区和读数用最终数据。经典版的正常余量使用蓝色渐变，预警沿用额度分级。

两种面板共用 `show(anchoredTo:)`，当前弹窗保持 `popover.animates = false`。挂窗、恢复阅读位置和外观重排时，卡片、额度读数、柱图、月盘与伴星均直接就位。控件以底色透明度区分悬停和按下状态，明暗外观改变时只更新颜色，不触发悬停动画。

`animateContentChange()` 仅供面板内切换样式、恢复布局、完成卡片设置和取消更新确认使用。这些操作下，月缘受光，月晕和星空按不同距离移入，两颗伴星沿各自轨道单向前进后停住。悬停额度行和手动刷新可以重新点亮月缘，星点保持原位。

经典卡片只缩放独立的 `KimiCardSurface` 衬底。两种样式的焦点光按标题或日图选中列定位，开合时沿相反方向移动。回弹只改变临时边框或周期选择底色。重建前读取展示层的位置、透明度，未提交首帧时沿用起点。动画结束移除装饰层，增强对比度时省略衬底缩放、光带和边框。月相概览和明细切换时，如首位夜空的账号和额度读数一致就保持挂窗，日序列一致就接续柱图生长进度，切换不缓存界面截图。

月相明细按钮重建前读取箭头可见转角，新图层尚无展示帧时使用上次记录的角度。切换上下箭头后只转完剩余角度。固定悬停预览或切换天数时，箭头方向不变，沿用原动画时间线。每日趋势的缺失日留空，真实零值始终显示 2pt 短线。主动展开或切换范围时，正值从至少 3pt 开始依次生长。经典版月度回顾的悬停和固定选择共用一块滑动底色，当前轮底色只画在游标范围外。日期、百分比、提示和辅助功能读数在选择时立即更新。

月相使用同一份本机日序列，切换 7 天和 30 天只截取尾部日期。范围按钮优先显示完整天数，部分记录或统计不完整另起一行。排序、折叠和切换范围后，可交互控件始终停在新布局位置，使用局部脉冲与淡入提示变化。月度回顾使用 Kimi Code 观测记录的稳定 ID 标记比较基准，独立保留翻页时选中的周期。没有新增按账号归属的 Token 统计。自动刷新保持展示安静。手动刷新只在窗口种类、账号代际和完整重置时间一致时过渡，缺失值与过期值没有动画起点。关闭后通过展示批次丢弃延迟的布局和悬停转固定操作。

`panelBackgroundStyle` 经 `applyBackgroundStyle()` 就地应用。`panelCardLayout.v1` 保存 order、hidden、collapsed 和可选的 explicitMoonOrder、useMoonHistoryDefault。经典版默认先本机用量后每日趋势，月相版默认先每日趋势后本机用量。两种样式共享用户自定义顺序。在月相版手动排成经典默认序时，explicitMoonOrder 为 true，避免下次打开时丢失该选择。恢复默认会清除此标记。只有新布局且用户尚未手动开合过周期回顾时，才保存该标记。调整其他分区或排序后，月相的周期回顾仍默认收起。已有旧布局、或用户明确开合过周期时，两种样式都使用原有折叠偏好。切换样式本身不写布局。旧 JSON 缺 collapsed 时仅工具和缓存收起，显式 `[]` 表示全部展开。额度不可折叠。未知 ID 丢弃、重复项去重、缺卡按默认相对位置插入。拖动把手、标题或空白达到 4pt 显示插入线，拖出松手或 Esc 不提交；上下箭头保留。恢复默认只改顺序和显隐，本次编辑中可撤销。

- 背景偏好缺省或非法时回退 solid。打开面板、切换背景、系统无障碍通知（经 `NSWorkspace.shared.notificationCenter` 注册）共用同一应用入口，切换不重建面板内容。
- 独立卡片使用 12pt 连续圆角；纯色使用冷灰底板和实色卡片，玻璃样式通过渐变边缘和头尾遮罩保持对比，经典毛玻璃为 `NSVisualEffectView(.popover)` 加中性遮罩，液态玻璃为原生 Popover 加逐卡 `NSGlassEffectView`、高光边缘和阴影（`#available(macOS 26.0, *)`）。旧系统降级为经典毛玻璃；降低透明度临时改用纯色，增强对比度提高底色和边框不透明度，不改写偏好。
- 旧系统禁用液态菜单项并渲染降级 classicMaterial；「降低透明度」临时强制 solid 且不改写持久化偏好。
- 两行样式值使用原生菜单富文本，按最长选项计算共享制表位。悬停隐私使用一级原生缩进，与悬停开关读取同一个运行状态。隐私开关禁用时不改写原值。
- NSMenu 弹出期间挂起面板 local/global 事件 monitor（避免面板被自己的 monitor 关闭），结束后恢复；主 Popover 保持 transient。
- 预览回归经 `--visual-preview-background=` / `--visual-preview-backdrop` / `--visual-preview-background-test=` / `--visual-preview-background-menu-test` 走覆盖模式，所有预览路径不写真实 UserDefaults；矩阵/单拍不弹真实 NSMenu，背板只存在于预览进程，合成截图带面板墨水有效性守门。
- `Fetcher` 只为 Code 的暂时性网络失败、HTTP 408、429 或 5xx 标记可重试。`AppDelegate` 根据前一轮错误和手动状态决定是否把菜单栏标记延后一轮。`StackImage.Line` 再核实余额、重置时间与时效。月度只在沿用 Code 且本轮未另查 Web 时延后。原始错误、成功时间和已有轮询计划不受影响。菜单栏速度差配色共用同一去抖：等待期间不加 `⚠`，档位按 `lastOK` 采样时刻计算，与连续失败或过期时的档位一致。
- `UsagePanelModel.readingDetails` 按来源合并本机读取失败、多项同时失败和可暂缓的额度请求。详情默认收起。两版使用同一底栏入口。相同原因与时间只列一次，点击可滚动查看，收起或恢复时回到先前阅读位置。仅本机读取失败时简化工具和缓存折叠摘要，Power Tools 的统计口径仍在工具卡内。
- 两种面板共用「⚙ → GitHub 仓库」。选择后通过 `NSWorkspace` 打开 `UpdateCheck.repositoryURL`，不触发更新检查。
- 底栏时间对应 5 小时额度，菜单栏悬停提示分列 5 小时与月度成功时间。版本按钮绑定同一检查更新动作，经典版保留原底栏按钮，月相版常驻页眉并保留 ⚙ 菜单入口。两者都支持 ⌘R 刷新，⌘Q 由面板根视图接管。
- 手动点击或 ⌘R 立即防重入，`refreshInFlight` 控制禁用，`refreshBusyVisible` 延迟约 0.2 秒显示「刷新中…」。若有自动轮在途，手动请求仅排队一次；无手动接续时清位，20 秒超时兜底。回执最多保留 1.9 秒。新额度、重置时间、账号代际或失败状态变化时立即撤销。仅倒计时或历史快照变化时保留。只对同账号、同窗口且重置时间相同的有效读数显示差值，变化窗口高亮 0.8 秒，减少动态效果时跳过高亮。某窗缺重置时间时仍可反馈其他已确认窗口的变化，无法确认整体是否变化时只提示「刷新成功」。读取失败时取消成功回执和高亮。明确退出与配置不可读分开处理。首次本机扫描只共用一条提示。
- 每日比较按日期恢复基准和当前日，仅比较覆盖有效且非今日的有限非负读数，允许真实零；日环比与 7 日环比保持原口径，数字用中性正文色。只有主动点击或方向键切换日读数才做过渡，减少动态效果时立即到位。

### 悬停显示状态面板

悬停定位剩余额度，不覆盖点击打开的卡片锚点和相对偏移。`panel.hoverOpen.hideAccount` 缺省开启，悬停仅将展示副本的账号行替换为「当前账号」，点击固定恢复。后台轮询复用未变卡片，设置编辑器和长更新说明保留原视图及滚动位置。Esc 先取消拖动，再退出眼前的设置或更新说明。主面板上的每日比较基准保留到用户回到主面板后取消。

菜单栏图标与面板内容视图各挂 `NSTrackingArea`（`PanelHoverTracking` 经 NSResponder 转发边界事件，零轮询）→ `PanelHoverController` 驻留 0.2s 开 / 离组 0.30s 收（`PanelHoverIntent` token 簿记丢弃陈旧触发）→ `openPanel(byHover:)` 共用点击打开全路径。图标-面板间 8pt 桥区计入保持区；边界判定 inclusive。点击语义由 `panelHoverClickOutcome` 决策矩阵定义：未开=打开、hover 打开中首次点击=pin（面板内点击同样 pin）、pin 后再点=关闭。偏好 `panel.hoverOpen.enabled` 缺省开；翻转以控制器为准、生产落盘、预览不落盘。预览/GUI 回归仅在 `--visual-preview-hover-test` 启用（该旗标下 Popover 改 `applicationDefined`，时序回归 `testHoverPresentation` 全程注入固定矩形与指针位置）。

### 开机自启（LaunchAgent）

真值 = `~/Library/LaunchAgents/com.local.kimi-usage.plist` 存在与否，与 `update.sh` 的 AGENT_PREF 语义同源（换包时 plist 存在且指向本副本则 bootstrap 保活，缺失视为 OFF），脚本不改。默认开（v1.7.13 起）：首次生产启动经纯决策 `LoginItemDecision.autoInstallNeeded(plistExists:optedOut:)`——plist 存在 → 不动；缺失且 UserDefaults `login.item.optedOut` 无标记 → 自动安装；有标记 → 尊重用户。安装/移除抽为 `installLoginItem()` / `removeLoginItem()`，显式开关唯一入口在 ⚙ 面板设置菜单（旧的状态菜单勾选与面板底部 checkbox 已移除），经闭包注入宿主共用 `onToggleLogin`：OFF 先置 optedOut 再删 plist（两步间被杀最坏态收敛为「plist 在 + 标记在」，真值胜出）、ON 清除。安装 = 确保 `~/Library/LaunchAgents` 目录存在 + XML plist 原子写（KeepAlive 仅非正常退出重启）+ 后台串行队列调用 `launchctl` 执行加载态校正 bootstrap（bootout 同样走后台串行队列，不阻塞主线程）；bootstrap 前以纯函数 `LoginItemDecision.isLaunchdManaged`（XPC_SERVICE_NAME == job label；真机实测 open/Finder 的 LaunchServices 拉起签名为 `application.<bundleid>` 前缀且 ppid 与 agent 拉起同为 1 不可区分，终端直启无该键）判定当前进程是否本 job 托管实例，非托管跳过 bootstrap 防 RunAtLoad 立即 spawn 第二实例双开、plist 留待下次登录生效。失败两种模式分开：plist 写失败 → 下次启动重跑决策自然重试；bootstrap 失败或非托管跳过 → plist 已写入、下次登录 launchd 加载生效。生产启动的自动安装失败仅 NSLog（含 exec 路径；面板未开提示不可见），显式开关失败用面板提示。`--self-test` 与所有 `--visual-preview*` 绝不触碰 LaunchAgent，自动安装只在真实生产启动路径执行；launchctl 行为不进任何自动化测试。

## 4. 信任边界

- Kimi 接口与本地客户端格式可能变化，解析失败必须显式降级。
- 本地配置写回与官方客户端之间没有共同文件锁，已知并发窗口不能宣称完全消除。
- GitHub Release 与 SHA256 来自同一信任源；ad-hoc 签名不提供独立发布者身份验证。
- 离线 mock、真实接口验证和真实安装验收是不同证据。
- 当前没有 CI 强制发布门禁，也没有完整系统版本兼容性矩阵。
