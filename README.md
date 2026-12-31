<div align="center">
  <h1 align="center">KimiUsage</h1>
  <p align="center"><strong>Mac 菜单栏里的 Kimi 额度与用量助手</strong> — 同时看清 5 小时与月度共享额度、结余和本机各工具 Token</p>
  <p align="center">
    <a href="https://github.com/JUNX7764/kimi-usage-menubar/releases/latest"><img src="https://img.shields.io/github/v/release/JUNX7764/kimi-usage-menubar?style=flat-square&label=Release&color=3B6E8C" alt="Release"></a>
    <a href="https://github.com/JUNX7764/kimi-usage-menubar/releases/latest"><img src="https://img.shields.io/badge/macOS-13%2B-555555?style=flat-square" alt="macOS 13+"></a>
    <img src="https://img.shields.io/badge/芯片-Apple%20Silicon-777777?style=flat-square" alt="Apple Silicon">
  </p>
  <p align="center">
    <strong><a href="https://github.com/JUNX7764/kimi-usage-menubar/releases/latest/download/KimiUsage.dmg">下载 KimiUsage.dmg</a></strong> ·
    <a href="https://github.com/JUNX7764/kimi-usage-menubar/releases/latest">版本说明</a> ·
    <a href="https://github.com/JUNX7764/Codexusage">CodexUsage</a> ·
    <a href="https://github.com/JUNX7764/Glmusage">GlmUsage</a>
  </p>
</div>

## 交给 Agent 安装

复制下面整段，直接发给你的 Agent（Claude Code / Codex / Kimi Code 等）即可自动安装：

```text
请帮我在本机 Mac 安装 KimiUsage 最新正式版（只装官方 Release，不要从源码编译）：用 curl 从 https://github.com/JUNX7764/kimi-usage-menubar/releases/latest/download/KimiUsage.dmg 下载到临时目录并挂载 DMG，把 KimiUsage.app 拷入「应用程序」（若本机已装在 ~/Applications/KimiUsage.app 则原位替换已有副本，保持原名 KimiUsage.app 不改名，确保同一位置只有一份）。拷入前如有旧版在跑，只结束该 App 对应路径的进程；完成后卸载 DMG，用 codesign --verify --deep --strict 校验签名并核对 Bundle ID 为 com.local.kimi-usage，再用 open 启动。
此安装包为 ad-hoc 签名、未经 Apple 公证：不要执行关闭 SIP 或全局关闭 Gatekeeper 的命令。若出现 macOS 安全拦截或权限弹窗，请停下交给我本人在「系统设置 → 隐私与安全性」点「仍要打开」或亲自确认，不要替我输密码。启动后确认它是菜单栏常驻工具（Dock 无图标）、进程在运行、菜单栏图标已出现，并告诉我如何切换经典与月相面板、如何刷新。账号额度需要 Kimi 桌面端已登录：请帮我确认本机 Kimi 桌面端登录状态，但不要打印或复制任何 token、API Key 或配置文件内容。
```

> 安装包说明：默认开启匿名装机统计（不含账号与用量），关闭方法见文末「[隐私与统计](#隐私与统计)」。

<p align="center">
  <img src="docs/images/kimi-usage-moon-monthly.png" width="330" alt="月相面板：5 小时与月度余量及趋势">
  <img src="docs/images/kimi-usage-classic-monthly.png" width="330" alt="经典面板：额度卡片布局">
  <br>
  <sub>默认打开「月相 · 探索版」，右上角 <strong>⚙ → 面板样式</strong> 可切换经典版（演示数据）</sub>
</p>

## 手动安装与首次使用

1. **安装**：打开 DMG，把 **KimiUsage** 拖入「应用程序」并启动。**保持 `KimiUsage.app` 原名**——改名后应用内更新会暂停，以免误替换其他副本。图标只在菜单栏出现，Dock 无图标。
2. **连接账号**：查账号额度需先安装并登录 **Kimi 桌面端**（应用读取其本地登录信息）。若显示读不到，确认桌面端已登录且订阅可用，再按 `⌘R` 刷新。只看本机 Token 统计则无需登录。
3. **看两行额度的意义**：`5H` 是滚动 5 小时额度，`1M` 是本订阅月共享额度（Kimi Work 等功能也会消耗月度额度）。即使 5H 充足，月度用尽也会影响 Kimi Code（[Kimi 会员规则](https://www.kimi.com/help/membership/membership-update-rules)）。

## 菜单栏怎么看：颜色看快慢，⚠ 看新旧

`5H` 与 `1M` 显示整数剩余百分比，按「比匀速参考慢还是快」分六档配色（`d = 实际剩余% − 匀速应有剩余%`，整数百分点）：

<p align="center">
  <img src="docs/images/menubar-color-scale.png" width="980" alt="菜单栏六档速度配色">
</p>

| 菜单栏细节 | 规则 |
| --- | --- |
| 差值 `d` 的口径 | 按本次读数成功时刻（`lastOK`）计算匀速参考，`1M` 优先用已确认的真实订阅周期（无法确认起点时按 30 天估算），两次刷新之间不随时间漂移。 |
| 去抖（首次断网不闪） | 自动查询偶尔超时且上次余额有效时，**先等一轮不加 `⚠`**，颜色仍按采样时速度显示。 |
| 连续失败 / 过期 | 连续失败、过期或认证异常时显示 `⚠`，数字**仍保留采样时的速度色**。已到重置时间显示 `⚠` 与 `--`。 |
| 回退配色 | 缺少重置时间或算不出匀速参考时，回退按剩余比例取色（≥80% 绿、40～79% 默认、20～39% 橙、<20% 红）。 |
| 面板里的竖线与圆点 | 面板竖线是匀速参考（5H 5 段、月度 4 段圆点）。悬停或点按额度条可看差值与折合时长；最后一小时显示倒计时。 |

- **低额与特殊读数**：余额不足 20%、低于匀速参考且距重置超过 1 小时时，面板会提醒。面板区分 `<1%` 与 `0%`，菜单栏只显示取整后的整数百分比。
- **刷新时机**：额度约每 10 秒查询一次，账号、套餐与本机用量约每 5 分钟刷新；点刷新按钮或按 `⌘R` 立即刷新。

## 核心功能速查

| 想做什么 | 怎么做 |
| --- | --- |
| 看每期用了多少 | 「月度额度回顾」每根柱代表一个订阅月的**已用比例**；点击一期固定，再悬停其他期比较差值。 |
| 查历史旧记录 | 曾使用周限额的账号可在「旧周额度记录」查阅旧记录（未结束的一期标为不完整，不折算成月度）。 |
| 比较两天或两月 | 点历史日或按空格固定基准，再悬停或方向键选另一天看差值，Esc 取消；今天和记录不完整的日子不参与比较。 |
| 看模型与工具占比 | 「本机用量」展开周期行看各模型输入/输出；「工具明细」按近 7 天排序看各工具占比。 |
| 为什么还有「近 7 天」 | 本机「近 7 天」是按这台 Mac 日历统计的 Token（含今天和前 6 天），与套餐是否取消周限额无关（[说明](https://www.kimi.com/code/docs/kimi-code/membership.html)）。 |
| 月相快速查看 | 月相概览固定显示额度、今日用量与趋势；点左下「查看明细」展开更多卡片，点标题展开/收起。 |

<details>
<summary>本机用量统计的 9 个来源与口径说明</summary>

支持 **Kimi Work、Kimi CLI、Proma、Claude Code、ZCode、Hermes、Godwit、Power Tools、Nowledge Mem**（API 客户端只计入可识别为 Kimi / Moonshot 的用量）。本机统计覆盖这台 Mac 上能读取的记录，可能跨多个账号，**不代表订阅账单或所有设备总量**。

- **Hermes** 按最近活跃时间把累计用量增量归到对应日期，单日为近似值。
- **Godwit** 按运行记录只取模型、时间与 Token；**Power Tools** 只计直连 API 的外部代理任务。
- **Nowledge Mem** 只计内置任务（排除导入会话），缺模型/用量只记缺报次数，不参与缓存命中率。
- **去重与容错**：同一日志被多个目录指向只计一次；异常计数记录跳过并标「部分记录」；读取失败保留上次成功数据。所选时段用量为 0 的工具不显示。
- 缓存命中率 = 缓存读取 ÷ 含缓存输入总量；无缓存记录时显示「—」。

</details>

## 设置与更新

| 项目 | 入口与说明 |
| --- | --- |
| 面板 / 背景样式 | 右上角 **⚙ → 外观与布局**：面板样式切经典/月相；背景样式切纯色 / 经典毛玻璃 / 液态玻璃（液态玻璃需 macOS 26+，系统「降低透明度」时暂用纯色）。 |
| 卡片显示与排序 | **⚙ → 卡片显示与排序…** 勾选、拖动或按箭头排序，自动保存；「恢复默认」可在本次设置中撤销。 |
| 悬停隐私与自启 | 「悬停自动展开」「开机自启」默认开启。悬停时昵称与手机号默认显示为「当前账号」，点击固定后恢复显示。 |
| 检查更新 | 点版本号（经典左下、月相右上）或 **⚙ → 检查更新…**。看说明确认后才下载安装，关闭面板不中断，完成后自动重启。 |
| 项目主页 | **⚙ → GitHub 仓库** 可在浏览器打开本仓库。 |

## 常见问题

- **提示「无法验证开发者」？** 安装包为 ad-hoc 签名、未经 Apple 公证。请核对文件来自[官方发布页](https://github.com/JUNX7764/kimi-usage-menubar/releases/latest)，再按 [Apple 官方说明](https://support.apple.com/zh-cn/102445) 在「系统设置 → 隐私与安全性」选择「仍要打开」。
- **换号后旧账号数据还在吗？** 检测到换号或退出登录会清空上一账号的额度、套餐与账号信息；配置暂时不可读时保留上次结果并自动重试。手机号或昵称若被接口完整返回，界面只保留打码尾号。
- **周期历史存在哪？** 保存在 `~/Library/Application Support/KimiUsage/quota-history/`，按 Kimi Code API Key 的加盐哈希分区，不含原始密钥；更换 Key 后重新记录。

## 隐私与统计

- **本地处理**：会话与 Token 统计在 Mac 本地完成，不上传开发者服务器。查询额度与续期连接 Kimi 服务（读取桌面端配置，过期可能续期写回）；检查更新连接 GitHub。
- **匿名装机统计**：默认开启。按 UTC 日期每天最多尝试一次启动上报，确认「下载并安装」时另报一次确认事件（不上报安装结果）。字段仅有随机安装 ID、应用标识、事件名和版本号（[统计源码](Sources/AnonymousStats.swift)）。
- **关闭匿名统计**：先退出 KimiUsage，在终端执行以下命令后重新启动（恢复改为 `true`）：

```sh
defaults write com.local.kimi-usage anonStatsEnabled -bool false
```

---

[更新日志](CHANGELOG.md) · [开发与维护](docs/DEVELOPMENT.md) · [MIT License](LICENSE) · 同系列工具：[CodexUsage](https://github.com/JUNX7764/Codexusage) · [GlmUsage](https://github.com/JUNX7764/Glmusage)
