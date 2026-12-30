# KimiUsage 开发与维护

> **当前工程事实源**。构建、测试、发布或权限行为变化时，应在同一个提交中更新本文。
> 额度与周期口径核对于 2026-12-24。

## 文档入口与效力

| 文档 | 用途 |
|---|---|
| `README.md` | 面向用户的功能、安装、更新与隐私说明 |
| `docs/DEVELOPMENT.md` | 当前构建、测试、发布和验证边界 |
| `docs/project/02-architecture.md` | 当前模块、数据流和信任边界 |
| `docs/project/07-standards.md` | 当前维护与测试约定 |
| `docs/project/10-release.md` | 当前发布资产、门禁和回滚边界 |
| [月度额度回顾](project/17-quota-cycle-history.md) | 订阅周期观测、异常确认、历史存储和验证 |

判断当前行为时，优先级为：**源码与测试 → 当前工程文档 → README**。不得用空模板或历史发布记录证明现状。

## 构建

需要 macOS 13 或更新版本、Apple Silicon 和 Xcode Command Line Tools；未安装 CLT 时先执行 `xcode-select --install`。编译部署目标保持 macOS 13，但构建要求 **macOS 26+ SDK**（逐卡玻璃需要 NSGlassEffectView）；`build.sh` 在编译前校验 `xcrun --show-sdk-version`，旧 SDK 以明确报错退出。

```bash
./build.sh
```

`build.sh` 会重建项目内的 `KimiUsage.app`，并执行 ad-hoc 签名验证。版本号来自 Git 标签；多文件编译的唯一 top-level 入口是根目录 `main.swift`，新增生产模块必须显式加入构建脚本。

## 原理与数据边界

- **凭据**：读取 Kimi 桌面端本地配置文件 `~/Library/Application Support/kimi-desktop/daimon-share/daimon/config.json`，不在本仓库保存任何凭据。刷新开始和回调落地前都核对账号。Code key 或非本进程续期的 Web 登录凭据变化时清空额度、成功时间、账号和套餐，丢弃旧轮回调，立即启动完整刷新。有效空凭据表示退出。文件暂不可读或内容损坏时保留已显示数据并提示，下次可读立即补查慢轮。设备统计独立于登录态
- **Web 续期**　只有订阅或账号接口实际返回 HTTP 401 才尝试续期。传输错误中的数字不触发续期。读取最新 refresh token；同一 access token 的月度与账号请求共享一次续期，读取凭据与登记等待者共用同一把锁，迟到的 401 只复用本进程确认的续期结果，写回前重新读取最新 JSON，仅合并 Kimi Web 认证字段，跨进程写入经 `flock` 互斥，以唯一临时文件和同目录原子替换保存，并限制为仅所有者可读写。若检测到 Kimi 客户端已轮换 access/refresh token，则保留客户端版本。由于官方客户端不使用共享文件锁，检查与替换之间仍无法完全消除并发写入窗口
- **额度与刷新**　菜单栏固定显示 `5H` 和 `1M` 的剩余比例。约每 10 秒读取 `GET /coding/v1/usages`，分别取 `usages.limit_5h` 和 `usages.limit_month_total`。每个窗口独立校验 `used_ratio`（0…1 的数值或数字字符串）和可选的 `reset_time`。5 小时和周窗各自按接收时间排除已到期的结果。到期窗口提示错误并保留原成功时间，其他有效窗口仍可更新。保留旧格式中带明确时长的 5 小时读数。仅当接口明确返回有效的 `limit_7d` 时，在面板额外显示 7 天额度。个人套餐缺少周窗是正常响应，旧字段 `usage.limit/remaining` 无法证明周期，禁止据此补周额度。面板使用 `Fmt.quotaPct`（剩余在 0 与 1% 之间显示 `<1%`）；菜单栏 `StackImage` 单独用 `Fmt.barPct` 显示四舍五入整数百分比（不出现 `<`/`>` 符号：`>99%` 区间直接显示 `100%`、不足 0.5% 显示 `0%`，无效值仍 `--`）。数值颜色优先按 `MenuBarPaceTier` 取色：`Line.quota` 用剩余与匀速参考的整数百分点差 `d` 分六档（`d ≥ 16` 青、`6～15` 绿、`0～5` 常规、`−5～−1` 黄、`−15～−6` 橙、`d ≤ −16` 红，剩余 0 一律红优先），参考以 `lastOK` 采样时刻调 `QuotaPace.make`，5 小时用 18000 秒、月度用 `monthDuration` + `historySnapshot`（已确认换月时自动改为真实订阅时长）；缺 reset、超窗、未请求或显示 `--` 时回退 `Fmt.quotaTierPercent` 的 `RemainingColorTier` 剩余比例档位。
- **月度来源**　约每 5 分钟或手动刷新时，再查 Web `GetSubscription` 取得套餐与 `FEATURE_OMNI`。按响应到达时刻先剔除到期读数，再优先采用 Code 有效总额，缺少时才使用 Web 备援。Code 仅缺截止时间时可展示比例，但不入历史。套餐查询结果单独处理，成功无套餐即清空名称，失败保留旧名称。上一次 Code 的重置时间仍在未来时，若 Web 缺少重置时间或与之相差超过 2 秒，保留旧值并提示时间不一致。快轮沿用 Web 备援不会推进成功时间。`limit_month_code` 不参与总额度计算。仅有效的月度结果推进 `lastMonthSuccessAt`，5 小时成功不更新月度时间。两路结果不因回调先后互相覆盖。时间解析 `ISO.parse` 加锁互斥。
- **口径核对**　2026-12-24 用同一份桌面端配置同步查询，两路已用比例一致，重置时间相差不足一秒（Code 精确到秒，Web 含小数秒）。这次对照无法证明所有套餐均一致，两个响应也没有可比对的共同账号 ID。按 Code 密钥隔离的月度历史只接收 Code 观测。
- **匀速参考与结构刻度**　`Sources/QuotaPace.swift` 以显式传入的同一个 `now` 计算 `T=(reset-now)/窗口总时长`，填充仍表示剩余比例 `R`；5 小时按 18000 秒，兼容周窗按 604800 秒。月度优先使用历史确认的本期起点和本次可信重置时间之差。起点未知、周期不符或记录不完整时回退到 30 天（2592000 秒）估算。参考线和余额折合时长共用分母，四等分结构不变。结果按 0.001 量化后进入 `UsagePanelModel.Quota.pace` 参与等值跳过。月度用最终采用的 `monthReset`，估算时长不决定订阅月的实际边界。缺剩余或 reset、非法比例、`reset<=now`、超出窗口、窗口 error 或 stale 均返回 nil，不硬夹成 0/1。经典版标题列 38pt、余额列 42pt 且数值右对齐。实际不足 20% 但取整会显示 20% 时，面板显示 `<20%` 并保持低额颜色；菜单栏显示整数 `20%`，颜色优先按 `MenuBarPaceTier` 速度差档位，仅在参考不可用回退时保持低额颜色。经典版正常窗口采用上下两行：24pt 上行为「标题—剩余百分比—弹性间隔—reset」，下行为独立占满卡片内容宽度的进度条，卡头不再设置「重置时间」列头。8pt 轨道居中在 18pt 绘制区，4×14pt 竖线使用 `labelColor` 实芯和 1pt `windowBackgroundColor` 边框，0%/100% 端点保留完整线宽；任一窗口有线时卡头显示带说明 tooltip 的「│ 匀速参考」，全部无线则隐藏。结构圆点由窗口时长而非 pace 决定：5 小时 / 7 天 / 月度分别在 5 / 7 / 4 等分点绘制 4 / 6 / 3 个 3.2pt 半透明圆点，无有效参考线时也保留。每点由轨道侧底层和按原始填充宽度裁切的填充侧 overlay 组成，跨越填充边缘、明暗外观和 stale/error 灰态均分别保持对比；圆点与参考线的 1pt 外扩范围相交时隐藏圆点，参考线优先。tooltip 与 VoiceOver 播报剩余、参考和百分点差，`<1%` 仅影响文本，填充和差值仍用原始 R；图形不截获鼠标命中。
- **额度行 reset、原位匀速估算与菜单栏失效**：`Sources/QuotaOverview.swift` 只做确定性展示计算。reset 在今天/明天显示「今天/明天 HH:mm 重置」，最后一小时按向上取整分钟倒计时（整一小时显示「1 小时后重置」），`reset<=now` 显示「等待重置确认」并隐藏旧比例；经典版保留完整时间提示，两版均提供 VoiceOver 说明，stale/error 时不制造分钟倒计时。有效且没有异常的额度行在悬停或 Tab 聚焦时显示匀速折合时长与百分点差。在经典版中，差值通常临时替换重置时间。若真实余额低于 20%、低于参考且重置还需超过一小时，则保留重置时间并在进度条下常显提醒。经典版悬停或聚焦时显示差值线，在轨道下方留出 3pt 间隔，画出 2pt 高的圆头下划线，连接实际填充末端与参考线中心。超前消耗用橙色，节余用绿色，文字同色；持平或无有效比较时不画，移开且失焦后恢复。可用时长按各自完整窗口时长 × 原始 Double 剩余比例匀速估算，节余/超前使用原始 R 与 T 的 Double 百分点差，微小非零差显示 `<0.1` 且保留方向，不先转 Int。估算口径和完整 reset 在 tooltip/VoiceOver 中明确；无有效 pace 或数据异常时不生成比较，保留 reset 与既有降级。菜单栏保留有效旧值，异常标记规则见下方「读取异常」。菜单栏 `StackImage` 标签与数值分开绘制：10pt semibold 等宽数字，标签从 `textX` 左对齐画在 `y=10.5`/`0.5` 并占固定标签槽（按 `1M` 字宽 ceil 为 16pt，消除 `H`/`M` 比例字宽差），两行数值右对齐到共同右边缘 `rightEdge = textX + 16 + max(两行数值当前宽)`（`%`、个位、十位按列对齐，`99%/99%`、`5%/99%`、`100%/99%` 均对齐）；21pt 画布宽 `ceil(rightEdge + 1)` 随当前数值宽收紧（无 badge 两位百分比 42pt，出现 `100%` 时 49pt，不为 `100%` 预留固定宽度）；`Line.label` 内嵌的 `⚠ ` 拆为左侧 badge 列（沿用 GlmUsage `geometry` 的 `margin=1`/`gap=2` 只在警示时占宽，单项保留原位，5H 为 `y=5.5`、1M 为 `y=0.5`，同时异常时只在 `y=5.5` 画一个标记，两行 `textX` 仍一致）。5H/1M 的 `reset<=now` 时统一显示文本符号「⚠」和「--」，不继续显示旧剩余百分比。数值颜色按 `MenuBarPaceTier` 六档速度差取色（见「额度与刷新」），参考不可用时回退剩余比例配色；`quietRetry` 去抖只决定 `⚠`，不改变档位。以上仅由现有 10 秒刷新和本地时间驱动，不新增网络请求。
- **头部账号行**：`GET https://www.kimi.com/api/user`（Kimi Web 认证）取昵称与手机号；保留服务端常规打码号码。若意外返回完整号码，在进入面板和状态文件之前仅保留打码尾四位，未打码的过短号码不展示。账号仅在固定面板或关闭悬停隐私后展示。Kimi 账号可能为手机号/微信注册，无 email 字段，账号行显示「昵称（打码手机号）」，两者皆缺时隐藏。随 Web 订阅接口同在慢轮刷新，401 走相同的 refresh→重试链，同一账号内查询失败保留旧值。成功时昵称和手机号整组替换，缺少的字段清空。
- **面板卡片布局**：固定头尾，默认 330pt、窄预览 300pt，高度不超过屏幕可用高度的 85%。`panelCardLayout.v1` 保存 order、hidden、collapsed 和可选的 explicitMoonOrder、useMoonHistoryDefault。经典版默认先本机用量后每日趋势，月相版默认先每日趋势后本机用量。两种样式共享用户自定义顺序。在月相版手动排成经典默认序时，explicitMoonOrder 为 true，避免下次打开时丢失该选择。恢复默认会清除此标记。只有新布局且用户尚未手动开合过周期回顾时，才保存该标记。调整其他分区或排序后，月相的周期回顾仍默认收起。已有旧布局、或用户明确开合过周期时，两种样式都使用原有折叠偏好。旧 JSON 缺 collapsed 时仅工具和缓存收起，显式 `[]` 表示全部展开；额度不可折叠。未知 ID 丢弃、重复项去重、缺卡按默认相对位置插入。拖动把手、标题或空白达到 4pt 显示插入线，拖出松手或 Esc 不提交；上下箭头保留。恢复默认只改顺序和显隐，本次编辑中可撤销。隐藏仍统计，全部隐藏时提供恢复入口。
- **卡片交互**　五张可折叠卡片通过 `KimiSectionHeading` 提供整行点击和独立周期控件，收起时放摘要。卡头只有一个键盘焦点。切换时复用其他卡片，按控件标识恢复焦点。主动开合时箭头旋转和内容渐显用时 240ms，分段控件的选中底色用 320ms 滑到目标。行和分区立即在最终位置响应，系统减少动态效果时直接显示结果。
- **阅读位置与隐私**：悬停定位剩余额度，不覆盖点击打开的卡片锚点和相对偏移。`panel.hoverOpen.hideAccount` 缺省开启，悬停仅将展示副本的账号行替换为「当前账号」，点击固定恢复。后台轮询复用未变卡片，设置编辑器和长更新说明保留原视图及滚动位置。Esc 先取消拖动，再退出眼前的设置或更新说明。主面板上的每日比较基准保留到用户回到主面板后取消。
- **月度额度回顾**　仅将本次 Kimi Code 响应中有有效比例和重置时间的 `limit_month_total` 记入历史，按服务端重置时间区分订阅月。不增加请求，不采用 Web 备援、缓存旧值或本机 Token 推算值。每页最多 6 轮，短历史靠右，首批 12 轮并可逐批扩展。96pt 画布中，经典版用 12×66pt 连续槽，月相明细用 17×54pt 分段槽。两者都按已用比例从底部填充，0% 留空，缺口不补零。悬停时同步更新日期、百分比和轮次状态。经典版另有原生 tooltip。移至图内空白、移出或离窗时恢复固定选择，左右键可以跨页。观测、结束和候选确认规则见[月度额度回顾](project/17-quota-cycle-history.md)。
- **周期历史存储**：`~/Library/Application Support/KimiUsage/quota-history/` 按 Kimi Code API Key 的加盐 SHA256 作用域分区。月度记录写入 `monthly-history-v2.json`，原有周记录 `history-v1.json` 单独归档，只读加载到「旧周额度记录」。未结束的旧周仅标记不完整，不计算结余。原始 key/salt 不进入历史 JSON。目录 0700、文件 0600，复用 `AtomicJSONFile`。key 轮换后重新记录，等值样本只在五分钟心跳落盘；损坏/未来版本不得自动覆盖。协调器串行读写，快照经 generation 防止旧账号回调覆盖 UI。
- **面板样式**　⚙ → 面板样式可即时切换「经典」与「月相 · 探索版」。`panel.design.v1` 保存 `classic` 或 `moon`，没有样式记录时默认月相，未知字符串回退到经典。两种样式共用 `UsagePanelModel`、背景和卡片偏好。月相概览固定展示剩余额度和展开的每日趋势，不改写原有布局。首次扫描保留 30 天日期轴和统计提示，缺失读数用「—」占位。「查看明细」沿用保存的顺序、显隐和折叠状态。额度以外没有可见卡片时，概览隐藏「查看明细」。明细内隐藏所有卡片后仍可返回概览。没有已保存的布局时，月相初始收起周期回顾、工具明细和缓存命中，经典版只收起后两项。切换样式不写入布局。
- **月相读数**　5 小时主读数与下方通栏月度读数共用夜空背景。5 小时余额决定亮面比例，读数缺失、数据过期、读取失败或等待重置确认时不画月球。仅在兼容周窗时，底部改为左侧 7 天、右侧月度。各窗口按原始剩余比例填充连续圆角横条。额度区左右各留 21pt。5 小时主条高 7pt，月度和周额度次条高 6pt。直径 3.2pt 的圆点按窗口等分，距参考线外缘不足或等于 1pt 时隐藏。参考线外框 4×16pt，含 1pt 深色描边，香槟金内芯 2×14pt，差值线高 2pt。悬停或 Tab 聚焦只更新面板内的说明和差值线，重置时间保持可见。各窗口读数和说明行均不弹出浮层，完整时间与折算说明保留在辅助功能中。点击、空格或回车可固定或取消选择。
- **月相下拉**　概览和明细仅在首行是月相额度区时，才用 `MoonPalette.sky` 补齐固定页眉下的回弹空隙。底色跟随文档上沿，不占行高、不接管点击。更新横幅或进度、展开的读取详情、额度占位、其他卡片在前及二级页都保留原底色。
- **月相动效**　额度快照携带进程内账号代际和完整重置时间。只有在手动刷新、代际和窗口相同、前后读数有效时才插值月相与填充。显示的百分数、键盘与辅助功能直接对应目标值。新周期切换不插值。自动轮询不播放变化强调。失效时月光淡出，保留原本的错误和上次成功时间。系统减少动态效果时取消过渡，增强对比度时移除光晕，降低透明度时强制纯色。退出悬停的淡出占用原有 300ms 等待期的末段。
- **趋势与回顾**　月相趋势从本机同一份日序列取最近 7 天或 30 天，切换范围清空比较并回到今天，不新增查询。日环比和 7 日环比的统计窗口保持不变。月度比较依据有效 Code 观测的已用比例，使用原始百分数相减。比较基准和当前阅读的轮次分别按稳定 ID 保存。更换登录作用域时一起清空。
- **月相悬停**　套餐、账号、模型名、缓存来源和分区摘要由 AppKit 按实际截断展开全文。每日读数、比较结果、刷新回执和更新时间不重复弹窗。工具名称可查看精确用量、输入输出和读取状态，环比标题可查看区间和公式。底栏的圆圈感叹号按需展开读取详情。图标操作说明和快捷键仍保留。
- **月相明细**　默认排序下，概览和明细共享首行每日用量和所选范围的柱图布局。打开明细时保持日图位置、固定日期和匀速比较。用户排过序时明细按有效顺序渲染。额度之外的五个分区使用 `MoonDetailSection`，共用面板底色，细分隔线与上方的 5 小时额度条对齐。收起后标题旁保留摘要，有数据和空间时附趋势、周期、工具或缓存缩略图。本机用量按周期展开模型。每日趋势标题默认标出范围，悬停或用左右键查看单日用量，移出回到范围或固定基准。比较两日时差值行临时替换日环比和 7 日环比。工具行并列显示份额条、总量和占比。缓存整体和来源按未舍入的命中率绘制进度条，无有效比例时省略，来源仍可逐个或批量展开查看模型。
- **面板设置入口与背景样式**　右上角原生菜单依次显示面板样式、背景样式和卡片显示与排序。两行样式值共用右对齐制表位。通用设置保留悬停、自启和月相版检查更新入口。两种面板都把「GitHub 仓库」放在退出分隔线上方。悬停隐私跟随自动展开的运行状态启用，勾选值单独保存。`panelBackgroundStyle` 缺省或非法时使用纯色。打开、选择、系统无障碍通知均通过 `applyBackgroundStyle()` 就地更新，不重建卡片。独立卡片使用 12pt 连续圆角；纯色使用冷灰底板和实色卡片，玻璃样式通过渐变边缘和头尾遮罩保持对比，经典毛玻璃为 `NSVisualEffectView(.popover)` 加中性遮罩，液态玻璃为原生 Popover 加逐卡 `NSGlassEffectView`、高光边缘和阴影（`#available(macOS 26.0, *)`）。旧系统降级为经典毛玻璃；降低透明度临时改用纯色，增强对比度提高底色和边框不透明度，不改写偏好。
- **底栏**　经典版版本按钮保留完整构建标识的提示和更新圆点。月相版将版本按钮和更新圆点放在固定页眉，版本按钮与 ⚙ 菜单均可检查更新。底栏可切换「查看明细」和「收起明细」。两种样式的时间都来自 5 小时额度的最后一次成功读取，菜单栏悬停提示另列月度成功时间。⌘R 与点击刷新走同一路径。
- **读取异常**　原始错误立即保留在状态文件、面板模型和悬停说明中。有明确未来重置时间和有效旧读数时，首次自动 Code 网络中断、超时、HTTP 408 / 429 / 5xx 允许等下一轮再标记菜单栏。连续失败、手动刷新、认证或解析错误、无可信读数、已过期、已到期不等待。月度仅在沿用 Code 且本轮未另查 Web 时延后标记，避免遮住独立的会员接口问题。不增加重试次数。
- **读取详情**　`UsagePanelModel.readingDetails` 仅收纳本机读取失败、多个来源同时异常，以及符合上一条暂缓标记条件的额度请求。相同原因和时间合并列出相关窗口。底栏显示一个 `exclamationmark.circle`，支持悬停、点击、Esc 和 VoiceOver。数据恢复时自动收起，恢复阅读位置。读取不完整时，工具和缓存的折叠摘要只显示周期，展开说明统计范围。单独的非暂时性额度错误、登录、首次扫描及仅过期状态保留原提示。额度历史保存失败时展开只显示正文，折叠保留摘要。历史读取失败不变。
- **手动刷新**：手动点击或 ⌘R 立即防重入，`refreshInFlight` 控制禁用，`refreshBusyVisible` 延迟约 0.2 秒显示「刷新中…」。若有自动轮在途，手动请求仅排队一次；无手动接续时清位，20 秒超时兜底。回执最多保留 1.9 秒。新额度、重置时间、账号代际或失败状态变化时立即撤销。仅倒计时或历史快照变化时保留。只对同账号、同窗口且重置时间相同的有效读数显示差值，变化窗口高亮 0.8 秒，减少动态效果时跳过高亮。某窗缺重置时间时仍可反馈其他已确认窗口的变化，无法确认整体是否变化时只提示「刷新成功」。读取失败时取消成功回执和高亮。明确退出与配置不可读分开处理。首次本机扫描只共用一条提示。
- **悬停显示状态面板**（`Sources/PanelHover.swift`，自 GlmUsage 定稿版移植）：图标与面板内容视图各挂 `NSTrackingArea`（`NSResponder` 转发，`activeAlways + inVisibleRect`），边界进出驱动驻留 0.2s 开 / 离组 0.30s 收；图标-面板间 8pt 桥区计入保持区（只放宽 keep-open，不放宽打开）。边界判定用 inclusive 含右/上边缘（`NSRect.contains` 为半开）。点击语义：面板关闭点击=打开；hover 打开中首次点击=pin（转常开，面板内点击同样 pin）；pin 后再点=关闭。hover 打开与点击打开共用 `openPanel(byHover:)` 全路径（打开即最新、门控去重的刷新与更新检查）。偏好 key `panel.hoverOpen.enabled` 缺省（无存储值）= 开启；翻转以控制器运行时状态为准，生产落盘，所有 `--visual-preview*` 进程不写真实 UserDefaults。预览/GUI 回归进程仅在 `--visual-preview-hover-test` 启用 hover（其余 GUI 回归不受真实鼠标驻留干扰），该旗标下 Popover 行为改 `applicationDefined` 防真实点击误关。v1 不支持多显示器镜像图标悬停（镜像无真实 view）。
- **开机自启（LaunchAgent）默认开启**：真值始终是 LaunchAgent plist 存在与否（与 `update.sh` AGENT_PREF 语义同源，脚本不改）。首次生产启动执行纯决策 `LoginItemDecision.autoInstallNeeded(plistExists:optedOut:)`：plist 存在 → 不动；缺失且 UserDefaults `login.item.optedOut` 无标记 → 自动安装；有标记 → 尊重用户不重装。安装/移除抽为 `installLoginItem()` / `removeLoginItem()`，显式开关唯一入口在 ⚙ 面板设置菜单（旧的状态菜单勾选与面板底部 checkbox 已移除，避免同一开关多处口径漂移），经闭包注入宿主共用 `onToggleLogin`；显式 OFF 先置 optedOut 标记再删 plist（两步间被杀的最坏态收敛为「plist 在 + 标记在」，真值胜出不回滚）、ON 清除。安装前自动确保 `~/Library/LaunchAgents` 目录存在，随后 XML plist 原子写 + 加载态校正 bootstrap；`launchctl`（bootstrap/bootout）统一在后台串行队列执行，避免阻塞主线程。bootstrap 前以纯函数 `LoginItemDecision.isLaunchdManaged`（XPC_SERVICE_NAME == job label；2026-11-22 真机实测：open/Finder 的 LaunchServices 拉起签名为 `application.<bundleid>` 前缀、ppid 与 agent 拉起同为 1 不可区分，终端直启无该键）判定当前进程是否本 job 托管实例，非托管实例跳过 bootstrap 防 RunAtLoad 立即 spawn 第二实例双开，plist 留待下次登录生效。失败两种模式分开：plist 写失败 → 下次启动重跑决策自然重试；bootstrap 失败或非托管跳过 → plist 已写入、下次登录 launchd 加载生效。生产启动的自动安装失败仅 NSLog（含解析出的 exec 路径；启动时面板未开，面板提示不可见）；显式开关失败用面板提示。`--self-test` 与所有 `--visual-preview*` 绝不触碰 LaunchAgent（自动安装只在真实生产启动路径执行）；launchctl 行为不进任何自动化测试。
- **客户端数据库**　ZCode、Hermes 和 Godwit 共用 `UsageDatabase`。常规只读连接首次访问数据库页返回 `SQLITE_CANTOPEN` 时，仅对缺少 `-wal`、`-shm` 和 `-journal` 的 WAL 格式主库尝试一次 `immutable=1` 只读查询。路径或文件指纹发生变化、发现辅助文件时放弃本次结果，保留旧快照。活动数据库使用常规 SQLite 读取，包含已提交但尚未写回主库的记录。ZCode 和 Hermes 的计数仅接受非负且有界的数字。未填写的 NULL 仍按零处理。异常用量拒绝本轮对应来源的快照，避免负数倒扣或文本被 SQLite 转为零后重复回填。ZCode 仅缓存列异常时，仍更新总量，缓存卡排除该来源。API 统计失败时提示具体工具，多来源失败时标出首个工具和失败数。`--tokens-once` 逐项列出失败工具。
- **Token**：扫描本地会话 wire.jsonl / 客户端 JSONL 日志，并只读查询 ZCode、Hermes、Godwit 的 sqlite 用量表聚合。ZCode 以 `model_usage` 逐请求表为唯一来源，在同一只读事务中读取 Token 和缓存。任一路失败时，缓存卡排除该来源的分子与分母；输入包含缓存读取/创建，不重复加 cache 字段。近 7 天和近 30 天均包含今天。混接客户端缺失模型名时不归属 Kimi；可信 Kimi Code 旧格式可兼容并归入「未知模型」。ZCode 暂时不可读时保留最近成功快照并提示，其他来源继续更新。Work 优先按请求 ID，或同一 agent 的 `llm.request` 与 `turnStep` 关联模型和双写用量；同一请求内用量一致且两侧各一条的 `usage.record` / `step.end` 只计一次，不受工具执行耗时限制。没有请求上下文的旧日志仍只匹配时间和位置邻近的事件。保留独有历史调用和压缩用量，跳过子任务完成汇总；只有缺少可靠模型依据的用量才进入「未知模型」。
- **Godwit 与 Power Tools** 由 `Sources/ClientUsage.swift` 只读采集。Godwit 查询 `~/Library/Application Support/Godwit/godwit.db` 的 `runs`，每次运行按 `created_at` 秒归日。Power Tools 读取 `~/.gemini/antigravity/plugin_data/agy-powertools/external-workers/sessions/*.json`，仅计 `backend=api` 的每轮 `usage` 与独立 `compactionUsage`，按 `startedAt` 毫秒归日。跨日长任务按开始日计。两端输入都包含缓存读取量。插件的翻译、预测、提示词增强没有可核对的计数，工具卡提示未计入。两端读取失败时沿用上次的按日模型统计，缓存卡跳过失败来源。用 `--tokens-once` 核对各工具及合计。
- **Nowledge Mem**：`Sources/NowledgeUsage.swift` 只读 `~/Library/Application Support/co.nowledge.mem.desktop/builtin_agents/state/token_usage.jsonl`。仅 identity_extraction、knowledge_agent、decision、ai_now、ai_now_history_checkpoint 五类内置任务贡献 Token；排除导入会话，去掉 `subscription:` 后走 `clientModel` / `isKimiModel`，不分摊或估算。缺模型或缺用量只累计缺报次数，账本自身的 `missing_usage` 汇总可无 src。按本地 D−29…D 分桶，合入 API、模型、工具占比和日图；无缓存字段，分子分母均排除。`scan-state-v6.json` 新增可选快照，指纹、时区和采样日匹配才复用；只接收换行提交的记录，轮换后整份替换，坏行、读取失败或扫描中途文件变更保留兼容旧快照并报错。状态目录消失视为来源不在，窗口内历史仍保留；只有账本临时缺失且有旧数据则报告失败。`--tokens-once` 展示各窗口缺报次数。
- **模型明细**　`scan-state-v6.json` 按日和模型保存贡献。Work v7 和 CLI v5 首次读取时重建旧版文件贡献，跳过已满 31 天、未变化且没有窗口内贡献的旧文件，保留 SQLite 增量快照。时区变化或缺少时区标识时重新归日。载入缓存时逐项校验数值对的长度及非负有限值，隔离损坏的文件或 Hermes 行。ZCode 模型明细损坏时可回退到有效总量。窗口外数据按轮裁剪，包含未变化文件和已卸载 Hermes 的缓存明细。周期汇总与模型展开行共用同一份数据及等宽列布局。
- **日志扫描**　直接在 UTF-8 字节中按 LF 切行，兼容 CRLF。只消费到最后一个完整换行。跳过 Token 计数为布尔值、非数值、负数或越界的记录，保留同文件的有效记录，在异常仍处于保留窗口时提示读取不完整。目录遍历中断或文件读取中被替换时保留已有贡献。多个 API 工具指向同一文件路径时只计一次，优先匹配最具体的目录，其次是非链接目录，再按固定工具顺序归属。
- **增量读取**　文件身份、大小、修改时间和扫描修订均未变化时复用结果。Work 文件变化后重建请求上下文。macOS 13.3+ 能获取文件身份时，CLI 文件变长会核对上次已读前缀的摘要，小于等于 8 KiB 时覆盖全部，超过时只取首尾各 4 KiB。摘要不符即全读。大文件若只改写旧前缀中段并追加，可能漏检。macOS 13.0–13.2 依靠修改时间变化触发全读。详见 [扫描流程](project/02-architecture.md)。
- **本机用量（v1.5 合并板块）**：「本机用量」合并展示本机全部已适配来源（Kimi Work 与 API 客户端）的今日/近 7 天/近 30 天用量。合并口径：本机 Kimi 模型统计，可能包含 API、不同账号或订阅归属未确认的记录，不代表订阅账单；面板不设统计范围入口，口径以本文为准。Kimi Work 和 API 客户端读取失败时按来源显示详情和可用的最后成功时间。仅有过期标记时沿用原提示。既有去重（Work 镜像、Proma 并行日志、ZCode 唯一 model_usage 来源）在聚合前生效。
- **逐工具维度**：工具明细展示 Kimi Work、Kimi CLI、Proma、Claude Code、ZCode、Hermes、Godwit、Power Tools 和 Nowledge Mem 的周期用量与占比（分母为同周期同一快照的合并总量）。状态语义：可读取 / 可读取无记录 / 标准路径未发现（不等于未安装）/ 部分记录·缓存（本轮读取失败，保留上次快照，不清零）/ 可读取·近似归日（Hermes 累计行差分按 last_seen 归日，非逐请求日期）。sqlite 来源卸载（库文件消失但窗口内仍有历史快照）时保留历史计入合并与比较、不算读取失败，行标「标准路径未发现」，快照随 31 天窗口自然过期；「暂时不可读」（库存在但读取失败）仍按部分记录·缓存提示。逐工具窗口之和等于合并总量（原始精度）。
- **缓存命中**：默认收起，收起时显示周期，数据完整时再显示整体命中率，展开后显示 24pt 周期选择器。板块折叠持久化，来源行展开状态只在进程内保留。「整体」旁的双箭头只批量切换来源行。
- **每日趋势 · 本机与比较**：近 30 天日图复用扫描快照，覆盖可证实的缺键日为真实零，否则留空。点击或空格固定基准，悬停或方向键读取第二日相对基准日的 Token 差，Esc 取消；两日均要求 covered、扫描覆盖完整且未过期、非今日、有限且非负；部分失败时保留已读柱但不比较。重建按日期保留基准与选择，VoiceOver 同步读数。日环比 / 7日环比用中性正文色等宽数字，窄时允许两行；因读取失败而覆盖不足时用「—」并提供详细说明，其他样本不足时仍显示「数据不足」，基期为 0 而本期为正时显示「新增」。仅点击和方向键选日触发 约 427ms 数值过渡，首显、刷新、悬停、缺数或开启「减少动态效果」时即时显示。
- **窗口口径**：今天及含今天的近 7 天（D−6…D）/ 近 30 天（D−29…D）均为本地日历日，未来日不参与统计。总量、模型、工具占比、日图和缓存命中使用同一渲染日期，跨日后从内存重新计算窗口。`windowCutoffs` 与按日分桶键均基于线程安全的公历 `Calendar`（避免共享 `DateFormatter` 并发问题，并正确覆盖 DST 与跨月）。
- **模型别名**：聚合时移除 `kimi-code/` 提供商前缀，合并同一模型在各客户端及旧缓存中的用量；当前显示为 `K3.1 Pro`、`K3-256k`、`K3`、`Kimi for Coding`。`k3` 与 `k3-256k` 保持独立，`kimi-for-coding` 保留入口名称，不依据当前客户端标签回填历史版本；其他模型 ID 继续独立显示。归并不改变各周期输入、输出或总量。
- **自诊断状态与面板刷新**：快轮刷新缓存面板模型，状态未变化时跳过重复重建 Popover；`status.json` 中 `month.source` 标明 `code` 或 `web`，`month.resetAt` 记录对应重置时间。无读数或已到重置时间时 `month.remaining` 为 `-1`。判定是否重写时忽略 `lastAttemptAt`，各项 `lastSuccessAt` 只比较有无。首次成功、成功时间被清空、错误、余额或来源变化时立即写入。仅时间推进时按 60 秒心跳写入。实际文件始终保存完整时间。原子写入成功才推进心跳，失败后下一轮可重试。系统时钟回拨后重新计时。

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

# 固定演示数据下的月相概览、连续分区、窄面板底部截图和原生交互回归
./KimiUsage.app/Contents/MacOS/KimiUsage --visual-preview --visual-preview-moon
./KimiUsage.app/Contents/MacOS/KimiUsage --visual-preview --visual-preview-moon --visual-preview-moon-sample --visual-preview-details
mkdir -p .tmp
./KimiUsage.app/Contents/MacOS/KimiUsage --visual-preview --visual-preview-moon --visual-preview-moon-sample --visual-preview-details \
  --visual-preview-narrow --visual-preview-tools --visual-preview-cache --visual-preview-scroll-end --visual-preview-output="$PWD/.tmp/moon-detail-bottom.png"
./KimiUsage.app/Contents/MacOS/KimiUsage --visual-preview --visual-preview-moon-test

# 悬停显示状态面板：驻留打开/桥区保持/延迟收起/点击 pin/菜单开关时序回归。
# 合成事件驱动（测试内断开真实 tracking，不受真实光标扰动）；与其他 GUI 测试错开 ≥5s，
# 部署版常驻时务必用裸二进制（不要经 bundle 形态运行）
./KimiUsage.app/Contents/MacOS/KimiUsage --visual-preview --visual-preview-hover-test

# 脚本回归：PATH mock，不操作真实 app、LaunchAgent 或 GitHub
python3 -m unittest discover -s tests -p '*_test.py'

# Shell 语法检查
git ls-files -z -- '*.sh' | xargs -0 -n 1 bash -n
```

`--self-test`、`--tokens-once`、`--once` 和预览模式互斥，混用时以退出码 2 拒绝启动。`--once` 与应用共用额度合并逻辑，显示 `5H` 和 `1M` 两项余额并列出月度数据来源。有明确周额度时另列一行。两种统计命令遇到来源失败或个别文件读取不完整时，会输出诊断并返回 1，单文件失败数按来源列为 `failedFiles`。`--once` 还要求 5 小时和月度额度均有效，月度备援成功计为有效，缺少周窗不影响退出码。

以下预览只使用演示数据，既可直接查看也可以加 `--visual-preview-output=<路径>` 保存原生窗口截图。

- 预览默认使用经典版。组合 `--visual-preview-moon --visual-preview-moon-sample` 查看 5 小时剩余 64%、月度剩余 58% 的月相概览，附加 `--visual-preview-details` 查看明细。加 `--visual-preview-models` 查看模型展开状态，或加 `--visual-preview-quota-history` 查看展开的周期回顾。`--visual-preview-scroll-end` 只在配合 `--visual-preview-output` 截图时生效。
- `--visual-preview-moon-test` 检查通栏月度和周月双列的尺寸、端点与差值线、近 7 天和近 30 天切换、主动与自动刷新、读数过渡的中断和辅助功能，可叠加 `--visual-preview-narrow` 或 `--visual-preview-reduce-motion`。截图时用 `--visual-preview-moon`，另加 `--visual-preview-moon-weekly` 显示周月双列，或分别加 `--visual-preview-low`、`--visual-preview-full`、`--visual-preview-quota-gap` 查看低至 0.3% 和零余额、满额、悬停比较。
- `--visual-preview-moon-test` 还会用临时上内边距在原生裁剪区固定下拉位置。概览和明细均检查静止、1 个物理像素、12pt、24pt、7.5pt、半个物理像素和回位，逐行对照页眉与接缝左中右三处的颜色，并检查 5 小时读数仍能命中。测试结束恢复内边距和滚动位置。
- `--visual-preview-tight` 用月度剩余 10%、匀速参考 38% 检查低额度提醒。`--visual-preview-folded` 收起全部可折叠卡片，`--visual-preview-cache` 展开缓存卡片。
- `--visual-preview-notice-test` 检查底栏入口、详情开合、恢复及再次失败。与 `--visual-preview-zcode-failure`、`--visual-preview-states`、`--visual-preview-partial` 等组合运行。`--visual-preview-failure-details` 可直接预览展开状态。叠加 `--visual-preview-updating` 或 `--visual-preview-updating-install` 验证下载或安装过程中仍可查看读取详情，进度行保持一条。
- `--visual-preview-transient` 和 `--visual-preview-single-error` 使用相同的模拟错误，分别表示首次短暂失败和单项持续失败。`--visual-preview-local-stale` 仅模拟本机统计超过时效。`--visual-preview-update-available` 模拟更新横幅，配合 `--visual-preview-notice-test` 验证横幅、版本号检查更新，检查过程不下载、不联网。两种样式分别运行，月相追加 `--visual-preview-moon`。
- `--visual-preview-empty` 模拟首读，`--visual-preview-login` 模拟明确退出，`--visual-preview-unavailable` 模拟额度读取失败、本机用量仍可用。
- `--visual-preview-key-test --visual-preview-refresh-change` 模拟两个窗口同时变化并验证高亮。追加 `--visual-preview-reduce-motion` 应保留回执并跳过动画。
- `--visual-preview-moon --visual-preview-details --visual-preview-quota-history --visual-preview-test` 额外检查月度比较基准、悬停与键盘跨页、回车和辅助功能操作、额度与历史先后到达、手动成功后的自动更新。加 `--visual-preview-narrow` 验证 300pt 下完整、部分、缺失和大数值的 7 天与 30 天读数和按钮命中。
- `--visual-preview-quota-history --visual-preview-test` 覆盖点选、经过其他柱再移出、分页、同一快照到期与恢复。用 RunLoop 定时器启动测试，保证异步刷新能使用主队列。

视觉预览可附加 `--visual-preview-zcode-failure`（仅 ZCode 不可读，保留已有记录）、`--visual-preview-partial`（单个文件读取失败）、`--visual-preview-low`（不足 1% 与已用尽）、`--visual-preview-models`（展开模型明细）、`--visual-preview-tools`（展开工具明细）、`--visual-preview-dark`、`--visual-preview-narrow`、`--visual-preview-empty`、`--visual-preview-states` 或 `--visual-preview-long`。`--once` 会读取真实登录态并联网，不属于离线测试；等待超时（45s）以非零退出码报告。

月度额度回顾预览使用固定内存快照，不创建真实历史仓库。`--visual-preview-quota-one --visual-preview-month-backup` 模拟顶部由会员接口更新，回顾只显示上次 Code 记录。`--visual-preview-quota-history` 为 13 轮交互夹具，另有 `--visual-preview-quota-one`、`--visual-preview-quota-six`、`--visual-preview-quota-long`、`--visual-preview-quota-short`、`--visual-preview-quota-empty`、`--visual-preview-quota-pending`（换窗待确认）、`--visual-preview-quota-correction`（同窗口用量下调待确认）、`--visual-preview-quota-save-failed`、`--visual-preview-quota-load-failed`、`--visual-preview-quota-cross-year`。交互守门覆盖经典画布 tooltip 的完整文案、月相画布及状态行无提示、两版的悬停与固定联动、无图内浮层子视图、无整幅焦点外框、移出恢复固定选择；几何守门覆盖 经典 12pt 连续槽、月相 17pt 分段槽、96pt 图布、逐轮日期/百分比标签、底部栏移除及 1/4/6 轮右对齐。交互与几何回归：

```bash
./KimiUsage.app/Contents/MacOS/KimiUsage --visual-preview --visual-preview-quota-history --visual-preview-test
./KimiUsage.app/Contents/MacOS/KimiUsage --visual-preview --visual-preview-quota-geometry
./KimiUsage.app/Contents/MacOS/KimiUsage --visual-preview-narrow --visual-preview-quota-geometry
./KimiUsage.app/Contents/MacOS/KimiUsage --visual-preview --visual-preview-moon --visual-preview-details --visual-preview-narrow --visual-preview-quota-geometry
```

匀速参考预览均使用固定内存假数据。`--visual-preview-quota-pace` 展示 5 小时高于参考、月度低于参考。`--visual-preview-quota-pace-endpoints` 检查 5 小时参考线的 0% 端点与月度剩余 `<1%` 的原始差值。`--visual-preview-quota-pace-degraded` 模拟 5 小时缺重置时间、月度过期和读取错误，两行均不画参考线且隐藏图例。叠加 `--visual-preview-quota-pace-geometry` 后自动检查真实 Popover 的两行结构、进度条与卡片内容区左右对齐、轨道/竖线几何、端点、全部标题/余量/长 reset/图例文本截断、reset 与图例 tooltip、VoiceOver 和鼠标命中；可叠加 `--visual-preview-narrow`（300pt）与 `--visual-preview-dark`。独立纯计算与原生回归：

```bash
python3 -m unittest tests.quota_pace_test -v
./KimiUsage.app/Contents/MacOS/KimiUsage --visual-preview --visual-preview-quota-pace --visual-preview-quota-pace-geometry
./KimiUsage.app/Contents/MacOS/KimiUsage --visual-preview --visual-preview-dark --visual-preview-narrow --visual-preview-quota-pace-endpoints --visual-preview-quota-pace-geometry
./KimiUsage.app/Contents/MacOS/KimiUsage --visual-preview --visual-preview-quota-pace-degraded --visual-preview-quota-pace-geometry
```

`--self-test` 还直接检查各窗口圆点数量/位置、跨界 overlay、0%/100%/原始 `<1%`、参考线碰撞、明暗与灰态、各窗口 allowance/Double 差值、300pt 原位说明、hover+focus 组合恢复、最后一小时/到期 reset，以及菜单栏到期后的两行像素；菜单栏六档速度差配色另查边界、sRGB 色值、`lastOK` 对齐与漂移对照组、`quietRetry`/过期保留档位、31 天真实订阅时长与 30 天估算的档位差异，并在显式 `NSBitmapImageRep` 上按像素对照档位色（`tiffRepresentation` 的 `colorAt` 会把位图当通用 RGB 再转 sRGB，约有 0.07 色偏，不能用于精确对照）；独立 `quota_pace_test` 覆盖相同纯计算的固定时区边界。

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

另有内部测试旗标（发布与用户路径不依赖）：`--visual-preview-full`、`--visual-preview-popover-test=<目录>`（状态项被收纳至屏幕外时使用临时窗口作为顶边锚点，不等于真实图标定位验收）、`--visual-preview-update-test`、`--visual-preview-update-notes`、`--visual-preview-confirm-test`、`--visual-preview-key-test`、`--visual-preview-updating`、`--visual-preview-updating-install`、`--visual-preview-output=<路径>`、`--visual-preview-scroll-end`、`--visual-preview-hover-test`（悬停开合 13 步合成事件时序回归，含驻留未满取消与面板内合成 mouseDown 走真实 local monitor 的点击 pin 接线；入口经 .common 模式 Timer 调度——didFinishLaunching 的主队列 drain 链会 latch 主队列、dispatch 链会饿死 asyncAfter 的 show/hide 定时）、`--visual-preview-background-menu-test`（经头部真实 ⚙ 按钮弹出统一面板设置菜单，核对分组、禁用组头、退出项和背景样式入口，经子菜单程序化选择液态玻璃或经典毛玻璃，断言选择生效、主 Popover 保持打开、monitor 恢复、真实 UserDefaults 未写）、`--visual-preview-card-settings`（渲染原位卡片设置页）、`--visual-preview-cards-hidden`（渲染全部卡片隐藏空态）、`--visual-preview-card-settings-test`（真实窗口内走显隐复选框/排序/完成/重开保留/全隐藏空态/恢复默认全链路，断言焦点落编辑器、布局应用到内容卡、真实 UserDefaults 未写）。所有 `--visual-preview*` 路径统一禁止写真实 UserDefaults；深色预览外观在 `popover.show` 之后赋给 `popover.appearance`（show 前设置会得到空内容窗口）。入口支持 `--help`；未识别的 `--` 旗标会打印错误并以退出码 2 拒绝启动，不会静默拉起常驻应用。

运行 `--visual-preview --visual-preview-motion-test --visual-preview-narrow` 检查经典版。加 `--visual-preview-moon` 检查月相概览与明细。可叠加 `--visual-preview-dark`、`--visual-preview-reduce-motion` 和 `--visual-preview-increase-contrast`。测试使用离线样例和原生窗口。日志中的 `static` 分别记录点击打开、重开、悬停打开在首帧、挂窗、外观重排和等待后的检查。日图进度始终为 1，额度条、读数和月相直接就位，图层没有自动入场动画。

设置页「完成」按钮触发面板内的内容过渡，范围切换和卡片展开触发柱图生长。日志中的 `settings return`、`press rim inset`、`reverse`、`period` 记录展示层实测值，`orbit` 和 `resting star` 记录月面位图中金色伴星的横坐标（pt）。测试还覆盖按钮墨迹留白、连续操作和动画中途关闭。仅在加 `--visual-preview-motion-output=<目录>` 时保留该测试窗口的 PNG 关键帧。需要图形会话。PNG 使用 AppKit 原生控件离屏绘制，无法复现桌面透色和仅在 Core Animation 合成阶段呈现的过渡帧。图表切换与图文按钮命中使用最终布局，实际统计口径和自动刷新频率不受动画时钟影响。

`--visual-preview-panel-test` 验证非零阅读位置、悬停脱敏、点击恢复、日图比较、刷新复用与重建、焦点、长说明及 Esc 分层；`--visual-preview-card-settings-test` 包含拖动阈值、插入线、Esc、拖出、撤销与显隐；`--visual-preview-key-test` 覆盖刷新防重入、延迟忙碌及回执。`--visual-preview-quota-gap` 搭配 `--visual-preview-output=<路径>` 截取 79% 剩余、94% 参考的橙色差值线，追加 `--visual-preview-quota-gap-surplus` 截取绿色节余线。`--visual-preview-quota-elapsed`（到期）、`--visual-preview-quota-compact`（窄行长差值）可叠加 `--visual-preview-quota-pace-geometry`；`--visual-preview-increase-contrast` 和 `--visual-preview-reduce-motion` 可与明暗或窄面板组合。

## 文件说明

| 文件 | 说明 |
|---|---|
| `KimiUsage.swift` | 凭据、网络、Token 聚合、更新、面板控制器与离线自检 |
| `main.swift` | 唯一 Swift top-level 可执行入口 |
| `Sources/QuotaCycleHistory.swift` | 订阅月额度周期模型、状态机、快照与浏览模型 |
| `Sources/QuotaCycleStore.swift` | 凭据作用域、权限、版本化持久化与保存节奏 |
| `Sources/QuotaCycleCoordinator.swift` | 串行读写、代际隔离与快照交付 |
| `Sources/QuotaCycleHistoryView.swift` | 经典连续槽和月相分段槽、tooltip 联动和交互 |
| `Sources/QuotaPace.swift` | 各窗口匀速参考纯计算、0.001 量化、异常降级与比较说明 |
| `Sources/QuotaOverview.swift` | 窗口结构等分、完整窗口 allowance、Double 差值与 reset 展示纯计算 |
| `Sources/MoonPanel.swift` | 面板样式偏好、月相额度布局、悬停与固定比较 |
| `Sources/MoonDetailSection.swift` | 月相明细的分隔线、对齐与折叠摘要缩略图 |
| `Sources/MoonPhaseView.swift` / `Sources/MoonQuotaMeter.swift` | 月相绘制、连续额度条、匀速参考和差值线 |
| `Sources/MoonPanelPreview.swift` | 月相原生预览回归 |
| `Sources/PanelCustomization.swift` | 布局持久化与拖动编辑器 |
| `Sources/PanelMotion.swift` | 局部图层过渡、短时绘制插值、阅读位置和取消处理 |
| `Sources/PanelHeading.swift` | 整行开合、辅助功能、悬停与局部动画 |
| `Sources/PanelPresentation.swift` | 卡片锚点、每日比较规则与手动刷新状态 |
| `Sources/PanelMaterial.swift` | 中性卡片、系统玻璃层与增强对比度 |
| `Sources/ClientUsage.swift` / `Sources/NowledgeUsage.swift` | 只读客户端统计与 Nowledge 账本快照 |
| `Sources/KimiPanelVisuals.swift` | 面板视觉原语：单槽几何、柱顶圆角路径、涨跌胶囊、约 427ms 数值过渡 |
| `Sources/PanelHover.swift` | 悬停显示状态面板：纯逻辑几何/时序簿记/点击决策与 NSTrackingArea 控制器 |
| `tests/quota_cycle_history_test.py` / `tests/fixtures/quota-cycle-history/` | 独立 Swift 模型与持久化回归 |
| `tests/quota_pace_test.py` / `tests/fixtures/quota-pace/` | 独立匀速参考与概览纯计算回归（5 小时、月度与兼容周窗、量化、结构等分、allowance、Double 差值、reset 边界、异常与 `<1%`） |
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
git ls-files -z -- '*.sh' | xargs -0 -n 1 bash -n
```

发布前由 Agent 对比上一个正式版与目标版本，核对实际改动并整理面向用户的 `release-notes/vX.Y.Z.md`，随代码提交。确认工作区干净且 HEAD 已推送后，再运行 `scripts/release.sh v1.2.3`。脚本核对 origin 的拉取和推送目标、工作树、提交和标签。拒绝缺失、空白或与已有 Release 不同的说明。公开版缺附件时停止，只有草稿且已有附件摘要匹配本次构建时才补传缺失项。

`release.sh` 会执行构建、二进制自检、签名和资产校验，但**不会自动运行 Python 脚本回归，也不代表真实面板更新、回滚或最低系统版本验收已完成**。完整要求见 `docs/project/10-release.md`。

### 应用内更新

检查更新只选择数字版本且 ZIP 和校验文件齐全的正式 Release，版本号与说明取自同一条记录。304 或网络失败时保留上次结果。200 未带 ETag 时清除旧值。用户确认后才启动更新器。

`scripts/update.sh` 检查原名、应用标识、可执行文件、升级方向、其他副本及 LaunchAgent 指向。下载后只校验固定文件 `KimiUsage.zip`。暂存后再核对签名、应用身份、目标版本、当前安装版本及进程和服务状态。停止旧进程后最多轮询 25 次，每次间隔 0.2 秒。更新失败时优先移回备份，必要时先在同一文件系统的临时目录复制，再移入正式位置。恢复失败保留旧包和中断标记。

停旧时只卸载已加载且指向本副本的服务，启动时按 plist 是否指向本副本决定是否加载。回滚只卸载本轮成功加载且仍指向本副本的服务。plist 缺失或指向其他副本时直接启动应用，已加载服务指向其他副本时中止更新。

## 验证证据边界

- 离线自检与 PATH mock 不能替代真实 Kimi 登录态、网络接口、LaunchAgent 或安装目录权限验证。
- macOS 13 部署目标不等同于已在 macOS 13、14、15 或干净用户环境完成实机验收。
- 真实更新验收必须明确记录旧版版本、目标版本、安装路径、是否从面板点击，以及重启和回滚结果。

## License

MIT，详见 [LICENSE](../LICENSE)。
