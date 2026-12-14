# KimiUsage 开发与维护

> **当前工程事实源**。构建、测试、发布或权限行为变化时，应在同一个提交中更新本文。
> 最后核对：2026-12-14。

## 文档入口与效力

| 文档 | 用途 |
|---|---|
| `README.md` | 面向用户的功能、安装、更新与隐私说明 |
| `docs/DEVELOPMENT.md` | 当前构建、测试、发布和验证边界 |
| `docs/project/02-architecture.md` | 当前模块、数据流和信任边界 |
| `docs/project/07-standards.md` | 当前维护与测试约定 |
| `docs/project/10-release.md` | 当前发布资产、门禁和回滚边界 |

判断当前行为时，优先级为：**源码与测试 → 当前工程文档 → README**。不得用空模板或历史发布记录证明现状。

## 构建

需要 macOS 13 或更新版本、Apple Silicon 和 Xcode Command Line Tools；未安装 CLT 时先执行 `xcode-select --install`。编译部署目标保持 macOS 13，但构建要求 **macOS 26+ SDK**（液态玻璃背景依赖新 SDK 的原生 NSPopover chrome 语义）；`build.sh` 在编译前校验 `xcrun --show-sdk-version`，旧 SDK 以明确报错退出。

```bash
./build.sh
```

`build.sh` 会重建项目内的 `KimiUsage.app`，并执行 ad-hoc 签名验证。版本号来自 Git 标签；多文件编译的唯一 top-level 入口是根目录 `main.swift`，新增生产模块必须显式加入构建脚本。

## 原理与数据边界

- **凭据**：读取 Kimi 桌面端本地配置文件 `~/Library/Application Support/kimi-desktop/daimon-share/daimon/config.json`，不在本仓库保存任何凭据。刷新开始和回调落地前都核对账号。Code key 或非本进程续期的 Web 登录凭据变化时清空额度、成功时间、账号和套餐，丢弃旧轮回调，立即启动完整刷新。有效空凭据表示退出。文件暂不可读或内容损坏时保留已显示数据并提示，下次可读立即补查慢轮。设备统计独立于登录态
- **月度接口 401**：读取最新 refresh token；同一 access token 的月度与账号请求共享一次续期，读取凭据与登记等待者共用同一把锁，迟到的 401 只复用本进程确认的续期结果，写回前重新读取最新 JSON，仅合并 Kimi Web 认证字段，跨进程写入经 `flock` 互斥，以唯一临时文件和同目录原子替换保存，并限制为仅所有者可读写。若检测到 Kimi 客户端已轮换 access/refresh token，则保留客户端版本。由于官方客户端不使用共享文件锁，检查与替换之间仍无法完全消除并发写入窗口
- **配额**：通过 Kimi 远程接口查询 5 小时、7 天和月度额度。菜单栏与面板共用 `Fmt.pct`，剩余比例在 0 与 1% 之间时显示 `<1%`。面板的三个窗口各标明「剩余」，缺值显示「暂无数据」，已过期的值保留本行警示和最后成功时间。5 小时、7 天的成功时间在额度返回时记录，慢轮结束不再覆盖。Kimi Code 接口优先解析 `usages` 新格式（`limit_5h` / `limit_7d` / 可选 `limit_month_total`，`used_ratio` 接受 0…1 数字或数字字符串，`reset_time` 可缺省），无 `usages` 时回落旧格式；月度正源失败而本轮新格式响应带有效月度值（`monthUsedFallback`）时使用该备援并同步推进 `lastMonthSuccessAt`，不同时展示刷新错误，套餐名保留既有成功值；时间解析（`ISO.parse`）加锁互斥，避免并发调用非线程安全的 `ISO8601DateFormatter`
- **三窗口匀速参考**：`Sources/QuotaPace.swift` 以显式传入的同一个 `now` 计算 `T=(reset-now)/窗口总时长`，填充仍表示剩余比例 `R`；5 小时 / 7 天 / 月度分别固定为 18000 / 604800 / 2592000 秒（月度按 30 天），结果按 0.001 量化后进入 `UsagePanelModel.Quota.pace` 参与等值跳过。月度正源与有效备援统一使用合并后的 `monthReset`。缺剩余或 reset、非法比例、`reset<=now`、超出窗口、窗口 error 或 stale 均返回 nil，不硬夹成 0/1。每个窗口采用上下两行：24pt 上行为「标题—剩余百分比—弹性间隔—reset」，下行为独立占满卡片内容宽度的进度条；reset 使用 12pt secondary、等宽数字并以 tooltip 保留完整时间，卡头不再设置「重置时间」列头。8pt 轨道居中在 14pt 绘制区，4pt 竖线使用 `labelColor` 实芯和 1pt `windowBackgroundColor` 边框，0%/100% 端点保留完整线宽；任一窗口有线时卡头显示带说明 tooltip 的「│ 匀速参考」，全部无线则隐藏。每窗一个 VoiceOver 摘要，明确剩余、用尽、缺值或旧数据，并读出重置时间；有参考线时摘要和鼠标提示也给出相对参考的百分点差。`<1%` 仅影响文本，差值仍用原始 R；装饰视图不接收鼠标命中或单独播报。
- **头部账号行**：`GET https://www.kimi.com/api/user`（Kimi Web 认证）取昵称与手机号；手机号由服务端打码返回，客户端原样展示。Kimi 账号可能为手机号/微信注册，无 email 字段，账号行显示「昵称（打码手机号）」，两者皆缺时隐藏。随月度接口同在慢轮刷新，401 走相同的 refresh→重试链，同一账号内失败保留旧值
- **面板卡片布局**：固定头部与底部操作区，中间滚动区按剩余额度、用量情况、用量简析、额度周期回顾、工具明细、缓存命中分为六张卡片，默认顺序即此；用户可在 ⚙ 设置菜单 → 卡片显示与排序中独立显隐与上下排序，顺序/显隐以单 key `panelCardLayout.v1`（JSON，含旧配置迁移：未知 ID 丢弃、缺失卡按默认相对位置插入）持久化。隐藏 ≠ 收起：隐藏卡数据照常获取与统计，折叠状态与每日选中不受影响；允许全部隐藏，空态给出说明与恢复入口；「恢复默认」只重置布局，不动背景样式与折叠状态。设置页为面板内原位编辑器，底部「恢复默认卡片布局 / 返回 / 完成」（完成绑回车键，样式对齐 GLMUsage），打开时焦点交给编辑器（防止 Space 重入关闭面板），10s 刷新重建后按控件 identifier 恢复焦点。面板宽 330pt（窄预览 300pt），卡片圆角 14pt、内容边距 10pt，底色和描边使用随外观变化的文字色，不加阴影。工具占比条按行宽的 18% 缩放，为完整工具名称保留空间，并按 `ToolID` 固定分色，不随周期或用量排序变化；展开、收起和异步刷新仍实时调整 Popover 高度，超过屏幕可用高度 85% 后内部滚动。
- **额度周期回顾**：仅将本次有效 7 天额度响应写入本地历史，不新增网络请求，不使用 merged 旧值或本地 Token 反推。每轮一根居中 12pt 灰色上限槽（圆角 2pt），Kimi 动态蓝填充从槽底按该轮自身上限归一化生长（0% 不画填充、100% 填满，不用最小高度伪造面积；填充透明度 0.72、选中/悬停 1.0，灰槽 0.25）——对齐 GLMUsage v1.5.3，仅色系不同；每屏 6 轮，首批 12 轮并可逐批扩展。图上方一行放「已用 / 上限 100%」文字图例与「更早记录」+ 翻页（单页隐藏，行高固定不漂移），96pt 图布/66pt 柱区，图下一行选中轮次窗口/状态；柔和列底三级（悬停 0.11 / 固定选中 0.08 / 当前轮 0.05）；完整双行详情只在画布原生延迟 tooltip 呈现（真实命中区域有效），不再有图内即时浮层。选中列仅以日期/百分比品牌蓝表达，无整列底板、额外基线或整幅焦点外框（点击固定后画布仍是第一响应者，可方向键逐组）。每轮日期正下方显示该轮已用百分比，短历史按固定六列槽宽靠右且不伪造记录。卡片图标为 `clock.arrow.circlepath`，与用量简析 `chart.bar.fill` 区分。状态机区分正常到期、窗口变化原因未知和观测缺口，候选需独立请求确认，缺口不补零。完整口径见 `docs/project/17-quota-cycle-history.md`。
- **周期历史存储**：`~/Library/Application Support/KimiUsage/quota-history/` 按 Kimi Code API Key 的加盐 SHA256 作用域分区，原始 key/salt 不进入历史 JSON；目录 0700、文件 0600，复用 `AtomicJSONFile`。key 轮换后重新记录，等值样本只在五分钟心跳落盘；损坏/未来版本不得自动覆盖。协调器串行读写，快照经 generation 防止旧账号回调覆盖 UI。
- **面板设置入口与背景样式**：头部最右缘 24×24 `gearshape`「面板设置」按钮（`PanelActionButton`，icon-only 11pt medium、cornerRadius 12 圆形 hover 底，`performAction` 对 menuItem 为 nil 的按钮回退走按钮自身 target/action）弹出统一原生 `NSMenu`（分组结构，顺序固定 9 项）：`外观与布局`（禁用组头，11pt secondaryLabelColor 无 action）→ `卡片显示与排序…` → `背景样式（当前生效样式）` 子菜单（子菜单顺序固定 纯色 / 液态玻璃 / 经典毛玻璃，当前项打勾；父标题带降级后实值，liquidGlass 在非 macOS 26 标题显示为经典毛玻璃）→ 分隔线 → `通用设置`（禁用组头）→ `悬停自动展开` 开关（原「悬停显示状态面板」更名，勾选态反映当前偏好）→ `开机自启` 开关（勾选态与 plist 真值同源）→ 分隔线 → `退出 KimiUsage`（⌘Q，经 `quitItemHandler` 在宿主执行 terminate / preview 计数）。`PanelBackgroundStyle`（solid/liquidGlass/classicMaterial）以单个 UserDefaults key `panelBackgroundStyle` 持久化，缺省与非法值回退 solid。打开、切换、系统无障碍通知（经 `NSWorkspace.shared.notificationCenter` 注册，default center 收不到）统一走 `applyBackgroundStyle()`，只切背景层 hidden/opacity、不重建内容：solid 档 `PanelSolidBackgroundView` 全不透明（历史 0.9 混合已取消）、隐藏 effect；classicMaterial 档仅显示 `NSVisualEffectView(.popover)`；liquidGlass 档（macOS 26+）两层自绘背景全部隐藏，露出新 SDK 原生 NSPopover chrome，不引入 NSGlassEffectView 或 NSPanel。卡片底色与描边分别使用 `labelColor@0.035` 和 `labelColor@0.09`，深浅外观一致解析，不按背景样式分叉。旧系统该菜单项禁用，标题直接标注「液态玻璃（需 macOS 26+）」，存储的 liquidGlass 渲染降级 classicMaterial。「降低透明度」临时强制 solid，不改写偏好；NSMenu 弹出期间挂起面板 local/global monitor，结束后恢复，主 Popover 保持 transient。
- **底栏单行化**：底部为单行 `[版本胶囊][更新圆点] ←spacer→ [更新时间][数据刷新]`（`updateMessage` 出现时在单行下方追加提示行）。版本胶囊 `PanelActionButton` `.pillNeutral`（labelColor 6%/hover 12%，height 24、width=ceil(title)+24 保证左右 padding 对称、cornerRadius 12），短版本号 monospaced digits 11pt，直连 `requestUpdateCheck` 不经 performAction；胶囊右上角 6px 更新圆点（`PanelAccentDotView`，accent 色随明暗外观即时刷新，越界 2pt，纯展示不截获点击），有可用更新才显示。更新时间：7 天额度失败 → 红字「刷新失败」，tooltip 保留完整错误行（含「最后成功」，时间口径不跳变）；成功 → 「HH:mm 更新」；无数据 → 「—」。数据刷新胶囊 `.accentSubtle`（accent 18%/hover 28%，height 28、cornerRadius 6、⌘R），icon+文字经 NSTextAttachment 合成单一 attributedTitle（template 附件随富文本前景色着色；富文本不吃 button.alignment，显式居中段落样式保证内容垂直居中与左右 padding 对称——GLM 实测三缺陷：icon-文字间距 ≤6pt、垂直居中、padding 对称，离线墨迹测量 3.0pt/0.33pt/0.33pt）。胶囊不走 `makeActionButton`（其 `cell.wraps=true` 破坏单行居中）。
- **手动刷新在飞位**：`manualRefreshInFlight` 仅手动刷新置位（闸门 `refreshGate.begin` 失败=排队等待，或 begin 成功起跑），自动 10s 轮询永不置位；闸门 `finish()` 返回 false（无排队手动刷新接手）才清位，返回 true 保持置位；20s `DispatchWorkItem` 兜底强制清位，网络悬挂不永久卡死按钮。在飞时刷新胶囊显示「刷新中…」并禁点，字段经 `refreshInFlight` 进模型等值比较，状态翻转即重建底栏。面板窗口内 ⌘Q 由面板根容器 `PanelRootView.performKeyEquivalent` 兜底（底栏退出按钮移除后无常驻 responder）：命令键+q 即先 `close()` 收起面板再调宿主 `onQuit`，其余按键放行子视图（刷新胶囊 ⌘R 不受影响）；⚙ 菜单退出项与该兜底共用宿主注入的退出闭包。
- **悬停显示状态面板**（`Sources/PanelHover.swift`，自 GlmUsage 定稿版移植）：图标与面板内容视图各挂 `NSTrackingArea`（`NSResponder` 转发，`activeAlways + inVisibleRect`），边界进出驱动驻留 0.2s 开 / 离组 0.30s 收；图标-面板间 8pt 桥区计入保持区（只放宽 keep-open，不放宽打开）。边界判定用 inclusive 含右/上边缘（`NSRect.contains` 为半开）。点击语义：面板关闭点击=打开；hover 打开中首次点击=pin（转常开，面板内点击同样 pin）；pin 后再点=关闭。hover 打开与点击打开共用 `openPanel(byHover:)` 全路径（打开即最新、门控去重的刷新与更新检查）。偏好 key `panel.hoverOpen.enabled` 缺省（无存储值）= 开启；翻转以控制器运行时状态为准，生产落盘，所有 `--visual-preview*` 进程不写真实 UserDefaults。预览/GUI 回归进程仅在 `--visual-preview-hover-test` 启用 hover（其余 GUI 回归不受真实鼠标驻留干扰），该旗标下 Popover 行为改 `applicationDefined` 防真实点击误关。v1 不支持多显示器镜像图标悬停（镜像无真实 view）。
- **开机自启（LaunchAgent）默认开启**：真值始终是 LaunchAgent plist 存在与否（与 `update.sh` AGENT_PREF 语义同源，脚本不改）。首次生产启动执行纯决策 `LoginItemDecision.autoInstallNeeded(plistExists:optedOut:)`：plist 存在 → 不动；缺失且 UserDefaults `login.item.optedOut` 无标记 → 自动安装；有标记 → 尊重用户不重装。安装/移除抽为 `installLoginItem()` / `removeLoginItem()`，显式开关唯一入口在 ⚙ 面板设置菜单（旧的状态菜单勾选与面板底部 checkbox 已移除，避免同一开关多处口径漂移），经闭包注入宿主共用 `onToggleLogin`；显式 OFF 先置 optedOut 标记再删 plist（两步间被杀的最坏态收敛为「plist 在 + 标记在」，真值胜出不回滚）、ON 清除。安装前自动确保 `~/Library/LaunchAgents` 目录存在，随后 XML plist 原子写 + 加载态校正 bootstrap；`launchctl`（bootstrap/bootout）统一在后台串行队列执行，避免阻塞主线程。bootstrap 前以纯函数 `LoginItemDecision.isLaunchdManaged`（XPC_SERVICE_NAME == job label；2026-11-22 真机实测：open/Finder 的 LaunchServices 拉起签名为 `application.<bundleid>` 前缀、ppid 与 agent 拉起同为 1 不可区分，终端直启无该键）判定当前进程是否本 job 托管实例，非托管实例跳过 bootstrap 防 RunAtLoad 立即 spawn 第二实例双开，plist 留待下次登录生效。失败两种模式分开：plist 写失败 → 下次启动重跑决策自然重试；bootstrap 失败或非托管跳过 → plist 已写入、下次登录 launchd 加载生效。生产启动的自动安装失败仅 NSLog（含解析出的 exec 路径；启动时面板未开，面板提示不可见）；显式开关失败用面板提示。`--self-test` 与所有 `--visual-preview*` 绝不触碰 LaunchAgent（自动安装只在真实生产启动路径执行）；launchctl 行为不进任何自动化测试。
- **Token**：扫描本地会话 wire.jsonl / 客户端 JSONL 日志，并只读查询 ZCode、Hermes、Godwit 的 sqlite 用量表聚合。ZCode 以 `model_usage` 逐请求表为唯一来源，在同一只读事务中读取 Token 和缓存。任一路失败时，缓存卡排除该来源的分子与分母；输入包含缓存读取/创建，不重复加 cache 字段。近 7 天和近 30 天均包含今天。混接客户端缺失模型名时不归属 Kimi；可信 Kimi Code 旧格式可兼容并归入「未知模型」。ZCode 暂时不可读时保留最近成功快照并提示，其他来源继续更新。Work 优先按请求 ID，或同一 agent 的 `llm.request` 与 `turnStep` 关联模型和双写用量；同一请求内用量一致且两侧各一条的 `usage.record` / `step.end` 只计一次，不受工具执行耗时限制。没有请求上下文的旧日志仍只匹配时间和位置邻近的事件。保留独有历史调用和压缩用量，跳过子任务完成汇总；只有缺少可靠模型依据的用量才进入「未知模型」。
- **Godwit 与 Power Tools** 由 `Sources/ClientUsage.swift` 只读采集。Godwit 查询 `~/Library/Application Support/Godwit/godwit.db` 的 `runs`，每次运行按 `created_at` 秒归日。Power Tools 读取 `~/.gemini/antigravity/plugin_data/agy-powertools/external-workers/sessions/*.json`，仅计 `backend=api` 的每轮 `usage` 与独立 `compactionUsage`，按 `startedAt` 毫秒归日。跨日长任务按开始日计。两端输入都包含缓存读取量。插件的翻译、预测、提示词增强没有可核对的计数，工具卡提示未计入。两端读取失败时沿用上次的按日模型统计，缓存卡跳过失败来源。用 `--tokens-once` 核对各工具及合计。
- **模型明细**：`scan-state-v6.json` 按「日 × 模型」保存文件贡献，ZCode 与 Hermes 同步保留模型维度；周期汇总和展开行从同一数据源计算，模型输入、输出之和等于汇总。Work 扫描修订 v5 会重建旧文件贡献，保留 sqlite 增量快照；文件追加后重扫 Work 请求上下文，未变化文件按「offset + scanRevision + mtime + inode」四重身份指纹复用缓存（macOS 13.3+ 同 inode 变大走追加增量快路、inode 变化或等长原地改写重扫；13.0-13.2 回退 mtime 整体复位，替换必重扫），整文件替换不再漏算，root 本身为符号链接时可正常枚举。`TokenAggregator` 对文件与来源结果执行原地单趟聚合，并裁剪窗口外过期日期（含未变化缓存文件与卸载后 Hermes 的 `rowCacheDays`），避免扫描状态无限增长。完整语义见 `docs/project/02-architecture.md`。载入缓存时逐项检查数值对的长度，隔离受损文件和 Hermes 行，ZCode 模型明细损坏可回退到有效总量。目录遍历中途失败时保留未遍历到的旧贡献。用量情况板块的周期整行控制展开与收起，模型明细行与表头四列对齐，数字列与汇总行共用等宽布局。
- **用量情况（v1.5 合并板块）**：「用量情况」合并展示本机全部已适配来源（Kimi Work 与 API 客户端）的今日/近 7 天/近 30 天用量。合并口径：本机 Kimi 模型统计，可能包含 API、不同账号或订阅归属未确认的记录，不代表订阅账单；面板不设统计范围入口，口径以本文为准。Kimi Work 和 API 客户端的失败、过期与最后成功时间分别显示。既有去重（Work 镜像、Proma 并行日志、ZCode 唯一 model_usage 来源）在聚合前生效。
- **逐工具维度**：工具明细展示 Kimi Work、Kimi CLI、Proma、Claude Code、ZCode、Hermes、Godwit 和 Power Tools 的周期用量与占比（分母为同周期同一快照的合并总量）。状态语义：可读取 / 可读取无记录 / 标准路径未发现（不等于未安装）/ 部分记录·缓存（本轮读取失败，保留上次快照，不清零）/ 可读取·近似归日（Hermes 累计行差分按 last_seen 归日，非逐请求日期）。sqlite 来源卸载（库文件消失但窗口内仍有历史快照）时保留历史计入合并与比较、不算读取失败，行标「标准路径未发现」，快照随 31 天窗口自然过期；「暂时不可读」（库存在但读取失败）仍按部分记录·缓存提示。逐工具窗口之和等于合并总量（原始精度）。
- **缓存命中**：卡头提供今日 / 7 天 / 30 天窗口与独立板块折叠箭头，默认展开；折叠只保留卡头，来源行展开状态在面板重建后保留，均不跨进程持久化。展开后依次显示整体命中率与输入量、可独立展开的来源行及其模型明细；「整体」旁的双 chevron 只批量展开或收起来源行，不代替板块折叠。
- **用量简析与比较**：近 30 天每日柱状图复用同一份按日聚合（不新增扫描或网络调用）；首轮本地扫描完成前，缺键日与比较统一显示「数据不足」，不得显示全零或持平。扫描完成后，某日仅当覆盖可证实才可为 0，来源读取失败或个别会话文件读取失败（覆盖不完全）时缺键日显示缺失占位。个别文件失败时主卡片按来源提示未读取文件数，保留已读统计并正常推进成功时间（来源或目录读取失败时保留原成功时间），诊断计数见 `status.json` 的 `failedFiles`。比较数值以同色系 soft chip 呈现（涨跌胶囊：增=深蓝、减=绿、持平与数据不足=灰，沿用 Kimi 语义色；窄面板说明+胶囊放不下时每半边转两行、条高 30→44，数字不截断）。每日普通柱仅顶边 1.5pt 微圆角（零值日保持 2pt 直线短柱、缺失日缺口）；选中行数值在交互切换（悬停/点击/方向键）时 320ms ease-out 过渡，快速扫过从当前值续走、首显/重建/缺数即时、系统「减少动态效果」时直接到位，VoiceOver 始终读目标准确值。日图和额度周期图在面板重建后恢复键盘焦点。比较条「日环比 / 7日环比」以 D=今天，按本地日历日运算。首轮未完成、来源或文件读取失败时显示「数据不足」，悬停时说明原因；基期为 0 且本期为正显示「新增」，两期相等显示「持平」，不产生无穷百分比。日图与比较不是官方账号统计，不代表账号全部用量。
- **窗口口径**：今天及含今天的近 7 天（D−6…D）/ 近 30 天（D−29…D）均为本地日历日，未来日不参与统计。总量、模型、工具占比、日图和缓存命中使用同一渲染日期，跨日后从内存重新计算窗口。`windowCutoffs` 与按日分桶键均基于线程安全的公历 `Calendar`（避免共享 `DateFormatter` 并发问题，并正确覆盖 DST 与跨月）。
- **模型别名**：聚合时移除 `kimi-code/` 提供商前缀，合并同一模型在各客户端及旧缓存中的用量；当前显示为 `K3.1 Pro`、`K3-256k`、`K3`、`Kimi for Coding`。`k3` 与 `k3-256k` 保持独立，`kimi-for-coding` 保留入口名称，不依据当前客户端标签回填历史版本；其他模型 ID 继续独立显示。归并不改变各周期输入、输出或总量。
- **自诊断状态与面板刷新**：快轮刷新缓存面板模型，状态未变化时跳过重复重建 Popover；`status.json` 通过单趟指纹计算剔除每轮变化的 `lastAttemptAt`，内容变化时立即原子写入，稳定内容仅按 60 秒心跳写入。只有写盘成功才推进内容指纹与心跳时间，失败时下轮可补写；因此诊断文件中的最近尝试时间在稳定状态下最多滞后一个心跳周期。

本地会话和数据库仅用于本机统计；额度查询会向 Kimi 服务发送必要认证信息，更新检查会连接 GitHub。月度登录信息续期会修改 Kimi 桌面端本地配置中的认证字段。

## 调试与自检

```bash
# 离线自检：临时目录和假凭据，不访问真实凭据、网络或会话缓存
./KimiUsage.app/Contents/MacOS/KimiUsage --self-test

# 纯本地 Token 对账：不读取凭据、不联网、不写扫描状态
./KimiUsage.app/Contents/MacOS/KimiUsage --tokens-once

# 固定假数据交互预览：不读取真实状态、不联网
./KimiUsage.app/Contents/MacOS/KimiUsage --visual-preview
./KimiUsage.app/Contents/MacOS/KimiUsage --visual-preview-states --visual-preview-test

# 悬停显示状态面板：驻留打开/桥区保持/延迟收起/点击 pin/菜单开关时序回归。
# 合成事件驱动（测试内断开真实 tracking，不受真实光标扰动）；与其他 GUI 测试错开 ≥5s，
# 部署版常驻时务必用裸二进制（不要经 bundle 形态运行）
./KimiUsage.app/Contents/MacOS/KimiUsage --visual-preview --visual-preview-hover-test

# 脚本回归：PATH mock，不操作真实 app、LaunchAgent 或 GitHub
python3 -m unittest discover -s tests -p '*_test.py'

# Shell 语法检查
bash -n build.sh scripts/update.sh scripts/release.sh
```

`--self-test`、`--tokens-once`、`--once` 和预览模式互斥，混用时以退出码 2 拒绝启动。`--once` 与应用共用额度合并逻辑，保留独立的 7 天错误和月度备援。两种统计命令遇到来源失败或个别文件未读取时，会输出诊断并返回 1，单文件失败数按来源列为 `failedFiles`。`--once` 还要求 5 小时、7 天和月度额度都有效，月度备援成功计为有效。

视觉预览可附加 `--visual-preview-partial`（单个文件读取失败）、`--visual-preview-low`（不足 1% 与已用尽）、`--visual-preview-models`（展开模型明细）、`--visual-preview-tools`（展开工具明细）、`--visual-preview-dark`、`--visual-preview-narrow`、`--visual-preview-empty`、`--visual-preview-states` 或 `--visual-preview-long`。`--once` 会读取真实登录态并联网，不属于离线测试；等待超时（45s）以非零退出码报告。

额度周期回顾预览使用固定内存快照，不创建真实历史仓库：`--visual-preview-quota-history` 为 13 轮交互夹具，另有 `--visual-preview-quota-one`、`--visual-preview-quota-six`、`--visual-preview-quota-long`、`--visual-preview-quota-short`、`--visual-preview-quota-empty`、`--visual-preview-quota-pending`（换窗待确认）、`--visual-preview-quota-correction`（同窗口用量下调待确认）、`--visual-preview-quota-save-failed`、`--visual-preview-quota-load-failed`、`--visual-preview-quota-cross-year`。交互守门覆盖画布 tooltip 的完整文案与随悬停/固定联动、无图内浮层子视图、无整幅焦点外框、移出恢复固定选择；几何守门覆盖 12pt 槽宽、66pt 上限、96pt 图布、逐轮日期/百分比标签、底部栏移除及 1/4/6 轮右对齐。交互与几何回归：

```bash
./KimiUsage.app/Contents/MacOS/KimiUsage --visual-preview --visual-preview-quota-history --visual-preview-test
./KimiUsage.app/Contents/MacOS/KimiUsage --visual-preview --visual-preview-quota-geometry
./KimiUsage.app/Contents/MacOS/KimiUsage --visual-preview-narrow --visual-preview-quota-geometry
```

三窗口匀速参考预览均使用固定内存假数据：`--visual-preview-quota-pace` 展示 5 小时高于、7 天持平、月度低于参考，并实际经 `MonthFallbackPolicy` 合并月度备援；`--visual-preview-quota-pace-endpoints` 覆盖 0%/100% 参考端点和原始 `<1%`；`--visual-preview-quota-pace-degraded` 分别注入缺 reset、过期的 0% 和错误，三行均应无线且隐藏图例，过期值不播报为当前已用尽。叠加 `--visual-preview-quota-pace-geometry` 后自动检查真实 Popover 的两行结构、进度条与卡片内容区左右对齐、轨道/竖线几何、端点、全部标题/余量/长 reset/图例文本截断、reset 与图例 tooltip、VoiceOver 和鼠标命中；可叠加 `--visual-preview-narrow`（300pt）与 `--visual-preview-dark`。独立纯计算与原生回归：

```bash
python3 -m unittest tests.quota_pace_test -v
./KimiUsage.app/Contents/MacOS/KimiUsage --visual-preview --visual-preview-quota-pace --visual-preview-quota-pace-geometry
./KimiUsage.app/Contents/MacOS/KimiUsage --visual-preview --visual-preview-dark --visual-preview-narrow --visual-preview-quota-pace-endpoints --visual-preview-quota-pace-geometry
./KimiUsage.app/Contents/MacOS/KimiUsage --visual-preview --visual-preview-quota-pace-degraded --visual-preview-quota-pace-geometry
./KimiUsage.app/Contents/MacOS/KimiUsage --visual-preview-empty --visual-preview-narrow --visual-preview-quota-pace-geometry
```

背景样式预览与回归（所有 `--visual-preview*` 路径统一禁止写真实 UserDefaults；未传 `--visual-preview-reduce-transparency` 时显式按未开启渲染，绝不读真实无障碍状态；矩阵/单拍不弹真实 NSMenu）：

```bash
# 指定背景样式与明暗外观单拍（--visual-preview-output 有背板时输出屏幕合成截图）
./KimiUsage.app/Contents/MacOS/KimiUsage --visual-preview --visual-preview-background=classicMaterial --visual-preview-dark --visual-preview-backdrop --visual-preview-output=/tmp/bg.png

# 矩阵回归：3 样式 × 明暗 + 降低透明度强制 solid 共 9 张子进程截图（需 GUI 会话，单张 90s 超时）
./KimiUsage.app/Contents/MacOS/KimiUsage --visual-preview --visual-preview-background-test=/tmp/bg-shots

# 真实 NSMenu 事件烟测：经头部按钮真实弹出菜单并程序化选择（需 GUI 会话）
./KimiUsage.app/Contents/MacOS/KimiUsage --visual-preview --visual-preview-background-menu-test
```

`--visual-preview-background=solid|liquidGlass|classicMaterial` 强制渲染样式；`--visual-preview-backdrop` 在面板后垫高饱和斜条纹测试背板（生产路径不创建），配合 `--visual-preview-output=` 输出背板+面板的屏幕合成截图——截图带有效性守门（面板窗口位图墨水占比达标才算成功，偶发“窗口在屏但像素未合成”会强制激活并重试，重试耗尽即非零退出，不产出空背板假 PASS）；`--visual-preview-reduce-transparency` 强制按「降低透明度」渲染。

另有内部测试旗标（发布与用户路径不依赖）：`--visual-preview-full`、`--visual-preview-popover-test=<目录>`、`--visual-preview-update-test`、`--visual-preview-update-notes`、`--visual-preview-confirm-test`、`--visual-preview-key-test`、`--visual-preview-updating`、`--visual-preview-updating-install`、`--visual-preview-output=<路径>`、`--visual-preview-scroll-end`、`--visual-preview-hover-test`（悬停开合 13 步合成事件时序回归，含驻留未满取消与面板内合成 mouseDown 走真实 local monitor 的点击 pin 接线；入口经 .common 模式 Timer 调度——didFinishLaunching 的主队列 drain 链会 latch 主队列、dispatch 链会饿死 asyncAfter 的 show/hide 定时）、`--visual-preview-background-menu-test`（经头部真实 ⚙ 按钮弹出统一面板设置菜单，断言 9 项分组结构——组头禁用、退出项、背景样式在 index 2——并经子菜单程序化选择液态/经典，断言选择生效、主 Popover 保持打开、monitor 恢复、真实 UserDefaults 未写）、`--visual-preview-card-settings`（渲染原位卡片设置页）、`--visual-preview-cards-hidden`（渲染全部卡片隐藏空态）、`--visual-preview-card-settings-test`（真实窗口内走显隐复选框/排序/完成/重开保留/全隐藏空态/恢复默认全链路，断言焦点落编辑器、布局应用到内容卡、真实 UserDefaults 未写）。所有 `--visual-preview*` 路径统一禁止写真实 UserDefaults；深色预览外观在 `popover.show` 之后赋给 `popover.appearance`（show 前设置会得到空内容窗口）。入口支持 `--help`；未识别的 `--` 旗标会打印错误并以退出码 2 拒绝启动，不会静默拉起常驻应用。

## 文件说明

| 文件 | 说明 |
|---|---|
| `KimiUsage.swift` | 凭据、网络、Token 聚合、更新、面板控制器与离线自检 |
| `main.swift` | 唯一 Swift top-level 可执行入口 |
| `Sources/QuotaCycleHistory.swift` | 7 天额度周期模型、状态机、快照与浏览模型 |
| `Sources/QuotaCycleStore.swift` | 凭据作用域、权限、版本化持久化与保存节奏 |
| `Sources/QuotaCycleCoordinator.swift` | 串行读写、代际隔离与快照交付 |
| `Sources/QuotaCycleHistoryView.swift` | 原生单槽额度周期卡片、tooltip 联动和交互 |
| `Sources/QuotaPace.swift` | 三窗口匀速参考纯计算、0.001 量化、异常降级与比较说明 |
| `Sources/PanelCustomization.swift` | 卡片布局模型/持久化（`panelCardLayout.v1`）与原位卡片设置页编辑器 |
| `Sources/KimiPanelVisuals.swift` | 面板视觉原语：单槽几何、柱顶圆角路径、涨跌胶囊、320ms 数值过渡 |
| `Sources/PanelHover.swift` | 悬停显示状态面板：纯逻辑几何/时序簿记/点击决策与 NSTrackingArea 控制器 |
| `tests/quota_cycle_history_test.py` / `tests/fixtures/quota-cycle-history/` | 独立 Swift 模型与持久化回归 |
| `tests/quota_pace_test.py` / `tests/fixtures/quota-pace/` | 独立匀速参考纯计算回归（三窗口、量化、异常、端点与 `<1%`） |
| `build.sh` | 编译、打包和 ad-hoc 签名 |
| `Info.plist` | Bundle 身份、最低系统版本和菜单栏常驻配置 |
| `AppIcon.icns` | 应用图标（`AppIcon.iconset/` 为本机生成中间产物，不入库） |
| `scripts/icon_gen.swift` | 图标生成脚本 |
| `scripts/update.sh` | Release 下载、校验、暂存、换包和失败回滚（含中断自愈） |
| `scripts/release.sh` | 标签、构建、自检、资产校验和 GitHub Release 发布 |
| `tests/script_test.py` | 更新、发布、签名与构建 SDK 门禁的离线回归测试 |

## 发布前必须执行

```bash
git status --short
./build.sh
./KimiUsage.app/Contents/MacOS/KimiUsage --self-test
python3 -m unittest discover -s tests -p '*_test.py'
bash -n build.sh scripts/update.sh scripts/release.sh
```

发布前由 Agent 对比上一个正式版与目标版本，核对实际改动并整理面向用户的 `release-notes/vX.Y.Z.md`，随代码提交。确认工作区干净且 HEAD 已推送后，再运行 `scripts/release.sh v1.2.3`。脚本拒绝缺失或空白说明，已有 Release 的正文不一致时停止；一致时可补传附件。

`release.sh` 会执行构建、二进制自检、签名和资产校验，但**不会自动运行 Python 脚本回归，也不代表真实面板更新、回滚或最低系统版本验收已完成**。完整要求见 `docs/project/10-release.md`。

## 验证证据边界

- 离线自检与 PATH mock 不能替代真实 Kimi 登录态、网络接口、LaunchAgent 或安装目录权限验证。
- macOS 13 部署目标不等同于已在 macOS 13、14、15 或干净用户环境完成实机验收。
- 真实更新验收必须明确记录旧版版本、目标版本、安装路径、是否从面板点击，以及重启和回滚结果。

## License

MIT，详见 [LICENSE](../LICENSE)。

更新检查仅选择符合更新脚本数字版本格式的远端 tag，从同一可安装 Release 读取 tag 与说明。304 和网络失败保留上次结果，200 响应不带 ETag 时清除旧值；面板点击更新后展开说明，确认才启动原有更新器。关闭面板或取消不会下载；说明仅展示目标版本。`scripts/update.sh` 在联网下载前即完成当前版本可比较性与升级方向校验、多副本冲突检测及 LaunchAgent 已加载路径校验，失败直接快速退出且不触发下载；换包停旧进程改为短间隔轮询等待退出（最多 25 × 0.2s），替代固定 1 秒等待。更新器对 LaunchAgent 采用「偏好（plist 存在且指向本副本）与加载态（launchd job program 是本副本）」解耦语义：停旧按加载态 bootout、启动/回滚按偏好 bootstrap；plist 缺失或指向别处视为偏好 OFF 继续推进（此前「plist 缺失 / 指向别处即中止更新」已放宽），已加载 job 指向另一副本仍中止。App 内开关在确保 `~/Library/LaunchAgents` 存在并原子写 plist 后，经后台串行队列调用 `launchctl` bootstrap/bootout 使改动即时生效。
