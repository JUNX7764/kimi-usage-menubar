# 月度额度回顾

> 当前功能口径。最后核对日期为 2026-12-24。实现以 `Sources/QuotaCycle*.swift` 与测试为准。

## 用户可见行为

「月度额度回顾」默认排在第四位，位于每日趋势之后、工具明细之前。未保存过布局时，经典版默认展开，月相明细默认收起。手动开合后，折叠状态随卡片布局保存。

- 每根柱子表示一个**订阅月**。本机「近 7 天」和「近 30 天」的 Token 统计仍按日历计算，独立于订阅周期。
- 每轮的浅色槽表示 100% 上限，蓝色填充表示已用比例。零用量只显示空槽，缺失不补零。
- 每屏最多 6 轮，默认最新页，当前轮在最右。首批可浏览最近 12 轮。到已加载最旧页后可用「更早记录」每次再扩展 12 轮，存储不设 12 轮上限。
- 悬停临时查看，点击固定选择，左右键逐组并跨页。刷新和本进程关闭重开保留选择/页位置。若新轮次将固定选择挤出已加载范围，自动扩展浏览窗口以保留选中轮次，重启恢复最新页，凭据作用域变化立即重置。
- 到达重置时间后，即使历史快照未变也要移除当前标记，显示「等待重置确认」，只把旧数值称为上次观测。
- 详情使用百分比，不显示推算 Token 上限、跨周期浪费总量或平均利用率。

历史从首次成功读取有效月度总额度和未来重置时间后开始，不回填安装前记录。未知周期起点时，日期表示首次观测日，状态行显示「起记录」。不推断套餐变更或用量返还原因。

## 从周额度升级

- 个人套餐取消了周限额，原先从 `usage.limit/remaining` 补出的周额度可能只是占位。保留同一密钥分区下原始 `history-v1.json`，不改写、不改权限、不并入月度历史。即使服务端明确返回企业周额度，本卡片仍只跟踪订阅月。
- 展开月度卡片后，有旧周记录时可打开「旧周额度记录」下拉菜单，按从新到旧的顺序查看观测日期及已结束周的最后读数。未结束的那期仅标注「规则调整，记录不完整」，不显示可疑的占位读数，不计结余。
- 旧文件按 schema 1 仅解码摘要，单独报告读取失败，不阻断月度读写。月度文件使用独立路径和 schema 2，不接受移动到该路径的旧周文件。切换账号时，周归档和月度曲线一并切换。

## 视觉结构

- 收起时显示最新轮次摘要，月相明细在数据和空间允许时附最近最多 6 轮的缩略图。展开后依次显示已用、距上限和当前轮图例、翻页栏、柱图与选中轮次状态。悬停临时覆盖固定选择，移出、进入空白处或视图离窗时恢复最新一次点击选中的轮次，状态行和高亮同步。
- 月相明细点击有效轮次，或在当前高亮列按空格、回车设置比较基准，再次选择基准或按 Esc 取消比较。方向键和辅助功能从当前高亮列逐列移动，支持跨页。柱下保留月日，图下的可比较轮次和基准标出年份。比较使用最后观测的已用比例相减，按百分点显示，保留原始比例直到最后格式化。正常到期轮次和有效的当前轮可比较。缺口、异常换窗、待确认和旧记录保留原详情。翻页不改变基准。额度和历史先后到达时，同一当前轮按 ID 保留基准，暂停比较，读数一致后恢复。切换账号、记录被移除或以缺口、异常换窗结束时清除基准。
- 画布固定 96pt。两种样式均按该轮自身上限归一化，从槽底向上填充，0% 不画填充，100% 填满。经典版用 12×66pt 连续灰槽，圆角 2pt，槽底不透明度 0.25，蓝色填充不透明度 0.72，选中或悬停时为 1.0。
- 月相明细用 17×54pt 的 12 段刻度，按实际已用比例裁切填充。图下状态行在当前轮读数有效时补充剩余比例，正常到期的历史轮显示「已用满」或「到期未用约…」。待确认、观测缺口或窗口变化原因未知时不补充余额。
- 仅新鲜、同周期且余额与有效 Code 读数一致的当前轮日期带圆点。Web 备援、缺重置时间、失败或观测过旧时显示「上次记录」和日期时间，等待重置或变更确认时优先说明等待状态。悬停或固定的轮次高亮，键盘焦点保持在画布内。
- 不足 6 轮时仍按六列计算固定槽宽，实际分组整体靠右，当前轮始终位于最右。不绘制假柱、占位日期或额外空组。只有一页时隐藏无效翻页按钮和页码。
- 月相版的柱图、状态与余量不弹出浮层，图下更新选中轮次的读数。经典版保留画布原生延迟 tooltip，图下状态行仅显示轮次窗口与状态。两种样式均通过 VoiceOver 提供完整详情。

## 观测与结束语义

每条样本只来自本次 `GET /coding/v1/usages` 返回的 `usages.limit_month_total`，比例有限且在 0...1，重置时间晚于观测时刻，无窗口错误。用原始比例乘 100 保存，不按界面整数舍入。请求失败、字段缺失、到期旧值、合并缓存、`limit_month_code` 及 Web 会员接口备援均不入账。这保证写入的读数来自本次请求使用的 Kimi Code 密钥。历史不增加请求，也不等待账号或本地扫描慢轮。

周期由服务端实际重置时间确定。连续观测到自然换月后，本期起点用于匀速参考和折合时长。未确认起点时按 30 天估算，估算不决定历史边界。

- 首轮、缺口后的首轮或未到期就变化的窗口起点未知，`startedAt` 为空，标记不完整。连续观测到自然轮换时，上一期实际重置时刻为新一期的开始时间。
- 用本期首笔有效样本的截止时间判断是否同一周期（±120 秒容差），用最近一次确认的截止时间确定自然轮换边界。旧文件中与上一期观测重叠的起点按未知处理。等值新请求只推进内存最后观测，不增加 evidence。
- 同 reset 已用比例下降至少 1 个百分点时显示「用量下调待确认」，暂时保留上次确认值。下一次独立请求须在首次响应后发起，两次响应间隔 10–180 秒，两次读数相差小于 1 个百分点，且仍比原确认值低至少 1 个百分点，才在原周期内修正。
- 超时或波动达到 1 个百分点时以新读数重新计时，恢复至原值附近时撤销候选。整段下调只记一次初始异常。持续收到同窗口读数时，按最近有效观测判断是否断联，避免把确认等待误记为缺口。
- reset 变晚且观测连续时，先用第一笔新窗口样本创建候选，再由 10–180 秒内另一次独立请求返回的同窗口样本确认。第二笔请求不得早于第一笔响应，同笔重放和过快样本不确认。
- 越过旧截止的确认轮换记「正常到期」，包括 0→0。旧截止前的确认变化只记「窗口变化（原因未知）」，不归因官方或用户操作。
- 窗口变化前连续观测中断超过 15 分钟时，旧段记「观测缺口」，新段开始未知。不补零、不推断漏过几轮。
- reset 回拨、非有限值、越界和乱序请求不进入已确认历史。第三个窗口不能直接确认。原候选超过 180 秒后允许重新建立候选，仍须第二次独立观测确认。

详情始终使用 `lastObservedUsedPercent` 与 `remainingAtLastObservation`。最后观测与实际到期余额可能有差异。正常到期未采到终点时显示「到期未用约」。异常变化显示「窗口变化前剩余约」。缺口不计算确定剩余。只有原始值等于 100 才标「已用满」，非零且不足 1% 显示 `<1%`，达到 99.5% 且未满显示 `>99%`，避免把微量消耗或结余误读成 0。

## 本地存储与隐私

生产目录：

```text
~/Library/Application Support/KimiUsage/quota-history/
├── scope-salt
└── <64 位小写作用域哈希>/
    ├── monthly-history-v2.json    # 月度，schema 2
    └── history-v1.json            # 可选，旧周归档，schema 1，只读
```

- root 下随机生成 32 字节 salt。作用域为 `SHA256("kimi-quota-cycle-v1\\0" + salt + UTF8(apiKey))`。原始 API Key、无盐哈希、salt、昵称、手机号、token、请求头和原始响应不写入历史 JSON。
- root 和分区目录为 0700，salt 和月度文件为 0600。读取时修正已有目录和文件的权限，拒绝通过符号链接或多硬链接文件修改权限。保存复用 `AtomicJSONFile` 原子替换。
- API Key 变化会进入对应分区，旧分区不展示。Web 登录变化后若 Code key 相同，保留尚未落盘的观测及写失败提示。若重新读取时发现文件损坏或与原持久化状态冲突，暂停写入，避免覆盖。没有 Code key 时显示空态。轮换后暂时看不到旧历史是避免跨账号串联的刻意降级。
- 首次、真实内容变化和五分钟心跳保存。等值样本不每 10 秒写盘。候选、确认和回滚立即保存。
- 写入失败时保留最后成功保存的文件，本进程继续记录并提示「历史未保存」，下次成功清除。
- 当前周期不能带有结束记录，已关闭周期必须有结束记录。月度历史与只读周归档均校验这一点。损坏或未来 schema 加载失败后禁止自动覆盖原文件。首次加载失败时显示「历史记录读取失败」，不再停留在「读取历史…」。

`QuotaCycleSnapshot` 只含展示模型和进程内 generation，不含凭据。后台协调器串行执行 load → reduce → persist。UI 主线程再次核对 generation，旧作用域或旧代际回调不得覆盖新账号。

## 模块边界

| 文件 | 职责 |
|---|---|
| `Sources/QuotaCycleHistory.swift` | 观测模型、状态机、快照、浏览器与固定预览数据 |
| `Sources/QuotaCycleStore.swift` | 加盐作用域、权限、版本校验、原子保存与保存节奏 |
| `Sources/QuotaCycleCoordinator.swift` | 串行读写、作用域代际、失败回退与快照交付 |
| `Sources/QuotaCycleHistoryView.swift` | 经典连续槽与月相分段槽、图例行/状态行、经典版画布 tooltip、分页、选择、键盘和 VoiceOver |
| `KimiUsage.swift` / `AppDelegate` | 现有刷新样本 gate、生产协调器和面板状态接入 |
| `main.swift` | 唯一 Swift 顶层可执行入口 |

## 验证

独立模型与持久化测试覆盖不同长度的订阅月、到期旧值、并发请求、跨月确认、周文件只读隔离、账号切换及文件损坏。

```bash
python3 -m unittest discover -s tests -p 'quota_cycle_history_test.py' -v
```

完整离线回归与原生预览可使用以下命令。

```bash
./build.sh
./KimiUsage.app/Contents/MacOS/KimiUsage --self-test
python3 -m unittest discover -s tests -p '*_test.py' -v
./KimiUsage.app/Contents/MacOS/KimiUsage --visual-preview --visual-preview-quota-history --visual-preview-test
./KimiUsage.app/Contents/MacOS/KimiUsage --visual-preview --visual-preview-quota-geometry
./KimiUsage.app/Contents/MacOS/KimiUsage --visual-preview --visual-preview-narrow --visual-preview-quota-one --visual-preview-quota-geometry
./KimiUsage.app/Contents/MacOS/KimiUsage --visual-preview --visual-preview-moon --visual-preview-details --visual-preview-quota-history
./KimiUsage.app/Contents/MacOS/KimiUsage --visual-preview --visual-preview-moon --visual-preview-details --visual-preview-narrow --visual-preview-quota-geometry
```

`--visual-preview-quota-one` 同时提供一笔月度读数及两条模拟旧周归档，可检查新旧数据展示。其他固定形态包括 `--visual-preview-quota-six`、`--visual-preview-quota-long`、`--visual-preview-quota-short`、`--visual-preview-quota-empty`、`--visual-preview-quota-pending`、`--visual-preview-quota-save-failed`、`--visual-preview-quota-load-failed`、`--visual-preview-quota-cross-year`。均可与 `--visual-preview-dark`、`--visual-preview-narrow` 或现有输出/背景旗标组合。所有预览只用内存假数据，不创建真实历史目录。

旧版功能证据见 `docs/verification/2026-11-12-quota-cycle-history.md`，旧版视觉重构见 `docs/verification/2026-11-13-quota-cycle-history-visual-polish.md`。离线测试与假数据原生预览仍需以真实账号长期跨周期观测补充。
