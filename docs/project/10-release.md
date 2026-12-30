# KimiUsage 发布与回滚说明

> 状态：当前发布清单。额度与周期检查项核对于 2026-12-24。
> 本文区分脚本自动检查与仍需人工完成的验收。

## 1. 发布资产

每个正式版本必须包含：

- `KimiUsage.dmg`：人工下载与安装；
- `KimiUsage.zip`：应用内自动更新；
- `KimiUsage.zip.sha256`：ZIP 完整性校验。

仓库、Bundle、LaunchAgent、更新器与发布目标必须保持既有身份，不得与其他 Usage 应用混用。

## 2. 发布前本地门禁

```bash
git status --short
./build.sh
./KimiUsage.app/Contents/MacOS/KimiUsage --self-test
python3 -m unittest discover -s tests -p '*_test.py'
git ls-files -z -- '*.sh' | xargs -0 -n 1 bash -n
```

发布前由 Agent 对比上一正式版与目标版本，核实实际改动并编写、提交 `release-notes/vX.Y.Z.md`。脚本拒绝缺失或空白说明；已有 Release 正文与文件不一致时停止，不自动覆盖。

发布前用离线自检验证换号时旧回调被丢弃、配置恢复立即补查和设备统计保留。检查个人套餐缺少周窗、带旧 `usage`、额外有效周窗、Code 与 Web 回调顺序相反、备援及到期。验证已到期的 Code 不压过新 Web 余额，读取失败保留原始诊断，首次短暂网络异常与连续失败按规则分别标记，缺套餐的成功响应清空旧名称。检查 28 至 31 天模拟周期与未知起点估算。菜单栏固定 `5H`、`1M`，底栏时间对应 5 小时。月度历史专项回归应覆盖同周期下调、持续波动后换期、重启确认，以及不改写旧周历史。用 `--visual-preview-quota-one --visual-preview-month-backup --visual-preview-narrow` 检查上次记录时间、选中恢复及辅助功能。检查有周历史时能查阅「旧周额度记录」，未结束的旧周标记不完整。核对 README 的下载链接和版本提示与发布状态一致。面板验收需覆盖 `--visual-preview-tight --visual-preview-narrow --visual-preview-quota-pace-geometry`、`--visual-preview-quota-history --visual-preview-test` 和 `--visual-preview --visual-preview-moon-test`。原生预览可组合 `--visual-preview-quota-correction --visual-preview-partial` 检查两类提示。

用 `--visual-preview --visual-preview-notice-test --visual-preview-zcode-failure --visual-preview-narrow` 检查读取详情和恢复。分别换用 `--visual-preview-partial`、`--visual-preview-states`、`--visual-preview-transient`、`--visual-preview-single-error`、`--visual-preview-local-stale` 和 `--visual-preview-login`。在明细分别验证 `--visual-preview-quota-save-failed` 和 `--visual-preview-quota-load-failed`。追加 `--visual-preview-update-available` 检查原有横幅和版本按钮，在下载和安装阶段确认进度替换横幅。经典与月相各跑一次。

用 `--visual-preview --visual-preview-moon --visual-preview-moon-sample --visual-preview-details` 检查月相连续分区，再加 `--visual-preview-narrow --visual-preview-tools --visual-preview-cache`，滚动到末尾核对窄面板底部的文字和比例条。在月相概览和明细中核对 5 小时主读数和下方通栏月度读数，检查连续横条、分段圆点和香槟金参考线。悬停额度读数及说明行，确认只在面板内显示差值。核对月海深蓝背景止于额度区，概览和明细中版本号均可见，默认顺序切换时日图不跳动。检查月相周期图、日期对比、缓存名称与底栏时间不会重复弹出同文。预览中切回经典，检查原有提示、独立卡片和本次预览调整的布局。

用 `--visual-preview --visual-preview-moon-test` 检查顶部下拉接缝、点击命中与更换首卡。再用 `--visual-preview --visual-preview-moon --visual-preview-confirm-test` 确认更新说明页及取消返回时底色正确。

用 `--visual-preview --visual-preview-narrow --visual-preview-motion-test` 分别跑经典、加 `--visual-preview-moon` 的月相，再叠加深色与减少动态效果。核对点击打开、重开、悬停打开的首帧和后续采样均静止。再核对设置返回、按钮墨迹、图表切换、反向衔接和关闭时中断。叠加 `--visual-preview-increase-contrast` 确认省略装饰性光带和边框。可加 `--visual-preview-motion-output=<目录>` 保留原生窗口关键帧。

月相回归加跑 `--visual-preview --visual-preview-moon-test --visual-preview-reduce-motion` 和 `--visual-preview --visual-preview-moon --visual-preview-details --visual-preview-quota-history --visual-preview-test --visual-preview-narrow`，核对跨页比较、双向到达的月度观测、窄窗天数与回执撤销。用 `--visual-preview-moon --visual-preview-details --visual-preview-card-settings-test` 检查拖动后复选框命中。

原生设置菜单交互分别用 `--visual-preview --visual-preview-background-menu-test` 和 `--visual-preview --visual-preview-hover-test` 核对样式选择及悬停隐私联动。分别检查经典和月相菜单中的「GitHub 仓库」指向 KimiUsage 项目主页。

用 `--visual-preview --visual-preview-moon-test` 回放旧布局、实际折叠和全部隐藏后的返回操作。用 `--visual-preview --visual-preview-moon --visual-preview-folded` 核对概览日图，用 `--visual-preview --visual-preview-moon --visual-preview-empty` 核对首次统计占位。普通预览固定从经典版开始，启动默认值由离线自检单独验证。

确认工作区干净、HEAD 已推送且版本号符合变更类型后，执行 `scripts/release.sh vX.Y.Z`。

脚本在拉取前及推送前分别核对工作区、origin 拉取地址和所有推送地址。只接受目标仓库的单一推送地址。先确认 HEAD 与 origin/main 一致，再创建或核对标签，构建、自检、验证 ad-hoc 签名，打包 DMG 和 ZIP 并生成 SHA256。推送前再次核对 HEAD 和标签指向构建提交，只推送该标签。推送前中断时，仅清理本次创建且目标未变的本地标签。

公开版缺少附件时停止，不自动覆盖或补传。草稿缺附件且已有附件摘要与本次产物一致时才补传缺失项。已齐全的正式版或草稿均保持原样。

**脚本不会自动执行 Python 回归、真实面板更新、崩溃回滚或最低系统版本验收。**

`build.sh` 会校验构建环境为 macOS 26+ SDK（编译部署目标仍是 macOS 13；卡片级 `NSGlassEffectView` 受运行时可用性保护），旧 SDK 直接报错退出。背景样式离线证据：`--self-test` 覆盖解析回退、持久化、菜单结构、旧系统降级、reduce 强制与切换不重建；`--visual-preview-background-test=<目录>`（需 GUI 会话）产出 3 样式 × 明暗 + reduce 强制共 9 张屏幕合成截图。真实验收仍需覆盖：macOS 13–25 上液态玻璃菜单项禁用与降级渲染、系统「降低透明度」实时切换、菜单选择不关闭主面板。

## 3. 更新链路验收

更新器或更新控制器变化后，至少在真实安装副本上验收：

1. 安装上一个正式 Release；
2. 核对经典版底栏、月相版页眉版本号及齿轮菜单的检查更新入口，从面板确认更新后观察下载、安装和重启。
3. 核对新版版本、额度加载、Token 明细和自启状态；
4. 注入启动失败，确认旧包恢复并能重新运行；
5. 覆盖 LaunchAgent 正常、关闭自启和路径含空格等状态；
6. 记录版本、路径、日期和结果，不把 mock 通过写成真实验收。

## 4. 发布后检查

- 重新下载 ZIP，核对 SHA256、压缩包完整性和 `CUBuildVersion`；
- 核对 Bundle Identifier、签名状态，并从发布包运行离线自检；
- 确认 Release 非 draft、非 prerelease 且三个资产完整；
- 确认更新列表跳过资产不完整、带后缀或不符合 `update.sh` 目标格式的版本。可用 `--visual-preview-update-test` 离线检查并发请求、失败重试、304 与 ETag 失效。

## 5. 回滚与事故处理

更新脚本在联网前核对应用原名 `KimiUsage.app`、Bundle ID、可执行文件、升级方向、多副本冲突与已加载服务指向。要求 `KimiUsage.zip.sha256` 与在下载目录执行 `shasum -a 256 KimiUsage.zip` 生成的单行内容完全一致。暂存后再次核对签名、包身份、目标版本、当前安装版本和服务指向。停旧时最多轮询 25 次，每次间隔 0.2 秒，确认退出后再切换。

回滚只卸载本轮加载且仍指向本副本的 LaunchAgent。优先移回旧包，失败时先向同一文件系统的临时目录复制，再移到安装位置。无法恢复时保留原备份和中断标记。下次运行脚本时只从安装目录旁符合命名规则的暂存目录恢复。进程存在不足以证明应用健康，发布者仍需保留上一个已知可用的 Release 和安装包。

更新器拒绝降级。出现严重问题时，应撤回或预发布化受影响 Release，并发布版本号更高的修复版，而不是依赖自动降级。

## 6. 当前公开分发限制

- 当前使用 ad-hoc 签名，不是 Developer ID 公证。
- ZIP 与 SHA256 来自同一 Release，尚无独立发布者签名验证。
- CI 在 macOS 26 上运行构建、离线自测、脚本测试与签名检查。尚未覆盖 macOS 13 / 14 / 15 的完整兼容性矩阵。
- 完整面板点击升级与崩溃回滚应成为更新链路变化的固定验收，而非默认假设已完成。

发布说明必须准确描述验证范围，不宣称“全链路可靠”或“所有系统均已验证”。
